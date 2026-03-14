import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct OutboundRequest: Sendable {
    enum Method: String, Sendable {
        case get = "GET"
        case post = "POST"
    }

    let purpose: String
    let method: Method
    let url: URL
    let headers: [String: String]
    let body: Data?
    let timeout: TimeInterval
    let acceptedStatusCodes: ClosedRange<Int>
}

struct OutboundResponse: Sendable {
    let url: URL
    let statusCode: Int
    let headers: [String: String]
    let body: Data
    let receivedAt: Date
}

protocol HTTPTransporting: Sendable {
    func send(_ request: OutboundRequest) async throws -> OutboundResponse
}

struct URLSessionHTTPTransport: HTTPTransporting {
    func send(_ request: OutboundRequest) async throws -> OutboundResponse {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method.rawValue
        urlRequest.httpBody = request.body
        urlRequest.timeoutInterval = request.timeout

        for (name, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }

        let (body, rawResponse) = try await URLSession.shared.data(for: urlRequest)

        guard let httpResponse = rawResponse as? HTTPURLResponse else {
            throw RemoteServiceError.invalidResponse(request.purpose)
        }

        guard request.acceptedStatusCodes.contains(httpResponse.statusCode) else {
            throw RemoteServiceError.unsuccessfulStatus(
                request.purpose,
                statusCode: httpResponse.statusCode,
                body: String(decoding: body, as: UTF8.self)
            )
        }

        let headers = httpResponse.allHeaderFields.reduce(into: [String: String]()) { partialResult, item in
            partialResult[String(describing: item.key)] = String(describing: item.value)
        }

        return OutboundResponse(
            url: request.url,
            statusCode: httpResponse.statusCode,
            headers: headers,
            body: body,
            receivedAt: .now
        )
    }
}

enum RemoteServiceError: Error, LocalizedError, Sendable {
    case invalidResponse(String)
    case unsuccessfulStatus(String, statusCode: Int, body: String)
    case missingContent(String)
    case decodingFailure(String)

    var errorDescription: String? {
        switch self {
        case .invalidResponse(let purpose):
            "Received a non-HTTP response while handling \(purpose)."
        case .unsuccessfulStatus(let purpose, let statusCode, let body):
            "Remote request for \(purpose) failed with status \(statusCode): \(body)"
        case .missingContent(let purpose):
            "Remote request for \(purpose) returned no usable content."
        case .decodingFailure(let purpose):
            "Unable to decode the response for \(purpose)."
        }
    }
}
