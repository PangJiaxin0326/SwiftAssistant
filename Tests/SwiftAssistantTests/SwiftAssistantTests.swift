@testable import SwiftAssistant
import Fluent
import VaporTesting
import Testing

struct SwiftAssistantTests {
    private func withApp(
        transport: (any HTTPTransporting)? = nil,
        _ test: (Application) async throws -> ()
    ) async throws {
        let app = try await Application.make(.testing)
        do {
            app.outboundHTTPTransport = transport
            try await configure(app)
            try await app.autoMigrate()
            try await test(app)
            try await app.autoRevert()
        } catch {
            try? await app.autoRevert()
            try await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    @Test("Service status endpoint reports configured upstreams")
    func serviceStatus() async throws {
        try await withApp { app in
            try await app.testing().test(.GET, "", afterResponse: { res async throws in
                #expect(res.status == .ok)
                let payload = try res.content.decode(APIAssistantStatusResponse.self)
                #expect(payload.service == "swift-api-query-assistant")
                #expect(payload.status == "ok")
            })
        }
    }

    @Test("Query endpoint returns ranked Apple API candidates and stores a live index row")
    func queryPipeline() async throws {
        let transport = MockHTTPTransport { request in
            switch request.url.absoluteString {
            case "http://localhost:1234/v1/chat/completions":
                return try mockLMStudioResponse(for: request)
            case let value where value.contains("https://developer.apple.com/search/index.php"):
                return OutboundResponse(
                    url: request.url,
                    statusCode: 200,
                    headers: [:],
                    body: Data(Self.searchHTML.utf8),
                    receivedAt: .now
                )
            case let value where value == "https://developer.apple.com/tutorials/data/documentation/foundation/urlsession.json":
                return OutboundResponse(
                    url: request.url,
                    statusCode: 200,
                    headers: [:],
                    body: Data(Self.urlSessionJSON.utf8),
                    receivedAt: .now
                )
            default:
                Issue.record("Unexpected request URL: \(request.url.absoluteString)")
                throw RemoteServiceError.invalidResponse(request.url.absoluteString)
            }
        }

        try await withApp(transport: transport) { app in
            try await app.testing().test(.POST, "assistant/query", beforeRequest: { req in
                try req.content.encode(
                    AssistantQueryRequest(
                        need: "Download JSON data from a URL with async/await",
                        preferredPackages: ["Foundation"],
                        maxCandidates: 3
                    )
                )
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
                let payload = try res.content.decode(AssistantQueryResponse.self)

                #expect(payload.fallbackUsed == false)
                #expect(payload.searchPlan.packages.first?.name == "Foundation")
                #expect(payload.candidates.count == 1)
                #expect(payload.candidates.first?.apiName == "URLSession")
                #expect(payload.fetchedDefinitions.first?.title == "URLSession")

                let indexedRows = try await QueriedAPISymbolIndex.query(on: app.db).all()
                #expect(indexedRows.count == 1)
                #expect(indexedRows.first?.symbolName == "URLSession")
                #expect(indexedRows.first?.packageName == "Foundation")
            })
        }
    }

    @Test("Query endpoint falls back to dummy definitions when Apple docs cannot be fetched")
    func documentationFallback() async throws {
        let transport = MockHTTPTransport { request in
            switch request.url.absoluteString {
            case "http://localhost:1234/v1/chat/completions":
                return OutboundResponse(
                    url: request.url,
                    statusCode: 200,
                    headers: [:],
                    body: Data(Self.keywordExtractionResponse.utf8),
                    receivedAt: .now
                )
            case let value where value.contains("https://developer.apple.com/search/index.php"):
                throw RemoteServiceError.unsuccessfulStatus(
                    "Apple documentation search",
                    statusCode: 503,
                    body: "service unavailable"
                )
            default:
                Issue.record("Unexpected request URL: \(request.url.absoluteString)")
                throw RemoteServiceError.invalidResponse(request.url.absoluteString)
            }
        }

        try await withApp(transport: transport) { app in
            try await app.testing().test(.POST, "assistant/query", beforeRequest: { req in
                try req.content.encode(
                    AssistantQueryRequest(
                        need: "Find the right API for downloading data",
                        preferredPackages: ["Foundation"],
                        maxCandidates: 2
                    )
                )
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
                let payload = try res.content.decode(AssistantQueryResponse.self)

                #expect(payload.fallbackUsed == true)
                #expect(payload.fetchedDefinitions.isEmpty == false)
                #expect(payload.fetchedDefinitions.allSatisfy { $0.source == .dummyFallback })

                let indexedRows = try await QueriedAPISymbolIndex.query(on: app.db).all()
                #expect(indexedRows.isEmpty)
            })
        }
    }

    @Test("Query endpoint retries Apple search with keyword-only lookup when the scoped package query misses")
    func keywordOnlyAppleSearchFallback() async throws {
        let transport = MockHTTPTransport { request in
            switch request.url.absoluteString {
            case "http://localhost:1234/v1/chat/completions":
                return OutboundResponse(
                    url: request.url,
                    statusCode: 200,
                    headers: [:],
                    body: Data(Self.keywordExtractionWrongPackageResponse.utf8),
                    receivedAt: .now
                )
            case let value where value.contains("https://developer.apple.com/search/index.php?q=Networking%20URLSession&type=Documentation"):
                return OutboundResponse(
                    url: request.url,
                    statusCode: 200,
                    headers: [:],
                    body: Data(Self.emptySearchHTML.utf8),
                    receivedAt: .now
                )
            case let value where value.contains("https://developer.apple.com/search/index.php?q=URLSession&type=Documentation"):
                return OutboundResponse(
                    url: request.url,
                    statusCode: 200,
                    headers: [:],
                    body: Data(Self.searchHTML.utf8),
                    receivedAt: .now
                )
            case let value where value == "https://developer.apple.com/tutorials/data/documentation/foundation/urlsession.json":
                return OutboundResponse(
                    url: request.url,
                    statusCode: 200,
                    headers: [:],
                    body: Data(Self.urlSessionJSON.utf8),
                    receivedAt: .now
                )
            default:
                Issue.record("Unexpected request URL: \(request.url.absoluteString)")
                throw RemoteServiceError.invalidResponse(request.url.absoluteString)
            }
        }

        try await withApp(transport: transport) { app in
            try await app.testing().test(.POST, "assistant/query", beforeRequest: { req in
                try req.content.encode(
                    AssistantQueryRequest(
                        need: "Download JSON data from a URL with async/await",
                        preferredPackages: [],
                        maxCandidates: 3
                    )
                )
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
                let payload = try res.content.decode(AssistantQueryResponse.self)

                #expect(payload.fallbackUsed == false)
                #expect(payload.fetchedDefinitions.first?.title == "URLSession")
                #expect(payload.candidates.first?.apiName == "URLSession")

                let indexedRows = try await QueriedAPISymbolIndex.query(on: app.db).all()
                #expect(indexedRows.count == 1)
            })
        }
    }

    @Test("Query endpoint keeps successful Apple definitions when another detail fetch fails")
    func partialAppleDetailFailureDoesNotForceFallback() async throws {
        let transport = MockHTTPTransport { request in
            switch request.url.absoluteString {
            case "http://localhost:1234/v1/chat/completions":
                return try mockLMStudioResponse(for: request)
            case let value where value.contains("https://developer.apple.com/search/index.php"):
                return OutboundResponse(
                    url: request.url,
                    statusCode: 200,
                    headers: [:],
                    body: Data(Self.searchHTMLWithBrokenCompanionHit.utf8),
                    receivedAt: .now
                )
            case let value where value == "https://developer.apple.com/tutorials/data/documentation/foundation/urlsession.json":
                return OutboundResponse(
                    url: request.url,
                    statusCode: 200,
                    headers: [:],
                    body: Data(Self.urlSessionJSON.utf8),
                    receivedAt: .now
                )
            case let value where value == "https://developer.apple.com/tutorials/data/documentation/foundation/urlsession/brokenmember.json":
                throw RemoteServiceError.unsuccessfulStatus(
                    "Apple documentation detail",
                    statusCode: 500,
                    body: "broken detail payload"
                )
            default:
                Issue.record("Unexpected request URL: \(request.url.absoluteString)")
                throw RemoteServiceError.invalidResponse(request.url.absoluteString)
            }
        }

        try await withApp(transport: transport) { app in
            try await app.testing().test(.POST, "assistant/query", beforeRequest: { req in
                try req.content.encode(
                    AssistantQueryRequest(
                        need: "Download JSON data from a URL with async/await",
                        preferredPackages: ["Foundation"],
                        maxCandidates: 3
                    )
                )
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
                let payload = try res.content.decode(AssistantQueryResponse.self)

                #expect(payload.fallbackUsed == false)
                #expect(payload.fetchedDefinitions.contains(where: { $0.title == "URLSession" }))
                #expect(payload.fetchedDefinitions.contains(where: { $0.title == "URLSession.BrokenMember" }) == false)

                let indexedRows = try await QueriedAPISymbolIndex.query(on: app.db).all()
                #expect(indexedRows.count == 1)
                #expect(indexedRows.first?.symbolName == "URLSession")
            })
        }
    }

    private func mockLMStudioResponse(for request: OutboundRequest) throws -> OutboundResponse {
        let bodyString = String(decoding: request.body ?? Data(), as: UTF8.self)
        let responseBody: String

        if bodyString.contains("You generate Apple API search plans") {
            responseBody = Self.keywordExtractionResponse
        } else {
            responseBody = Self.candidateSynthesisResponse
        }

        return OutboundResponse(
            url: request.url,
            statusCode: 200,
            headers: [:],
            body: Data(responseBody.utf8),
            receivedAt: .now
        )
    }

    private static let keywordExtractionResponse = """
    {
      "choices": [
        {
          "message": {
            "content": "{\\"normalizedNeed\\":\\"Download JSON data from a URL with async/await\\",\\"keywords\\":[{\\"term\\":\\"URLSession\\",\\"confidence\\":0.97,\\"reason\\":\\"Primary Foundation networking type\\"}],\\"packages\\":[{\\"name\\":\\"Foundation\\",\\"confidence\\":0.98,\\"reason\\":\\"URLSession lives in Foundation\\"}],\\"strategyNote\\":\\"Search Foundation symbols that directly handle asynchronous network loading.\\"}"
          }
        }
      ]
    }
    """

    private static let candidateSynthesisResponse = """
    {
      "choices": [
        {
          "message": {
            "content": "{\\"candidates\\":[{\\"apiName\\":\\"URLSession\\",\\"packageName\\":\\"Foundation\\",\\"confidence\\":0.98,\\"explanation\\":\\"URLSession is the main Foundation API for async network requests.\\",\\"codeSnippet\\":\\"let url = URL(string: \\\\\\"https://example.com/data.json\\\\\\")!\\\\nlet (data, _) = try await URLSession.shared.data(from: url)\\",\\"sourceURL\\":\\"https://developer.apple.com/documentation/foundation/urlsession\\"}]}"
          }
        }
      ]
    }
    """

    private static let keywordExtractionWrongPackageResponse = """
    {
      "choices": [
        {
          "message": {
            "content": "{\\"normalizedNeed\\":\\"Download JSON data from a URL with async/await\\",\\"keywords\\":[{\\"term\\":\\"URLSession\\",\\"confidence\\":0.97,\\"reason\\":\\"Primary Foundation networking type\\"}],\\"packages\\":[{\\"name\\":\\"Networking\\",\\"confidence\\":0.91,\\"reason\\":\\"An intentionally imprecise package to exercise keyword-only fallback\\"}],\\"strategyNote\\":\\"Search for the core networking type and recover if the package hint is wrong.\\"}"
          }
        }
      ]
    }
    """

    private static let searchHTML = """
    <ul class="search-results">
      <li class="search-result documentation ">
        <!-- search result (other) -->
        <article>
          <section>
            <p class="result-title font-semibold">
              <a href="/documentation/foundation/urlsession/" class="inline-block click-analytics-result" data-result-type="documentation" data-result-order="1">
                URLSession
              </a>
            </p>
            <ul class="breadcrumb-list">
              <li class="breadcrumb-list-item breadcrumb-module">Foundation</li>
              <li class="breadcrumb-list-item breadcrumb-module">URLSession</li>
            </ul>
            <p class="result-description smaller lighter">An object that coordinates a group of related, network data transfer tasks.</p>
          </section>
        </article>
      </li>
    </ul>
    """

    private static let emptySearchHTML = """
    <ul class="search-results"></ul>
    """

    private static let searchHTMLWithBrokenCompanionHit = """
    <ul class="search-results">
      <li class="search-result documentation ">
        <article>
          <section>
            <p class="result-title font-semibold">
              <a href="/documentation/foundation/urlsession" class="inline-block click-analytics-result" data-result-type="documentation" data-result-order="1">
                URLSession
              </a>
            </p>
            <ul class="breadcrumb-list">
              <li class="breadcrumb-list-item breadcrumb-module">Foundation</li>
              <li class="breadcrumb-list-item breadcrumb-module">URLSession</li>
            </ul>
            <p class="result-description smaller lighter">An object that coordinates a group of related, network data transfer tasks.</p>
          </section>
        </article>
      </li>
      <li class="search-result documentation ">
        <article>
          <section>
            <p class="result-title font-semibold">
              <a href="/documentation/foundation/urlsession/brokenmember" class="inline-block click-analytics-result" data-result-type="documentation" data-result-order="2">
                URLSession.BrokenMember
              </a>
            </p>
            <ul class="breadcrumb-list">
              <li class="breadcrumb-list-item breadcrumb-module">Foundation</li>
              <li class="breadcrumb-list-item breadcrumb-module">URLSession</li>
              <li class="breadcrumb-list-item breadcrumb-module">URLSession.BrokenMember</li>
            </ul>
            <p class="result-description smaller lighter">A deliberately broken companion hit for transport error coverage.</p>
          </section>
        </article>
      </li>
    </ul>
    """

    private static let urlSessionJSON = """
    {
      "metadata": {
        "title": "URLSession",
        "symbolKind": "class",
        "modules": [
          {
            "name": "Foundation"
          }
        ]
      },
      "abstract": [
        {
          "text": "An object that coordinates a group of related, network data transfer tasks."
        }
      ]
    }
    """
}

private struct MockHTTPTransport: HTTPTransporting {
    let handler: @Sendable (OutboundRequest) throws -> OutboundResponse

    func send(_ request: OutboundRequest) async throws -> OutboundResponse {
        try handler(request)
    }
}
