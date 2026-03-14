import Foundation

struct LMStudioClient: KeywordExtracting, AnswerSynthesizing, Sendable {
    private let configuration: AppRuntimeConfiguration
    private let transport: any HTTPTransporting
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    init(configuration: AppRuntimeConfiguration, transport: any HTTPTransporting) {
        self.configuration = configuration
        self.transport = transport
    }

    func extractPlan(from request: AssistantQueryRequest) async throws -> AssistantSearchPlan {
        let preferredPackagesInstruction: String
        if request.preferredPackages.isEmpty {
            preferredPackagesInstruction = "No package hints were supplied by the user."
        } else {
            preferredPackagesInstruction = "The user suggested these packages: \(request.preferredPackages.joined(separator: ", "))."
        }

        let systemPrompt = """
        You generate Apple API search plans. Reply with a JSON object only.
        Return:
        - normalizedNeed: a concise rewrite of the user's need.
        - keywords: 3 to 6 likely API naming keywords for func/struct/class/protocol/actor names.
        - packages: 1 to 4 likely Apple documentation package names.
        - strategyNote: one short sentence explaining the lookup focus.
        Each keyword item must include term, confidence (0...1), and reason.
        Each package item must include name, confidence (0...1), and reason.
        Focus on Apple SDK naming, not broad prose.
        """

        let userPrompt = """
        User need: \(request.need)
        \(preferredPackagesInstruction)
        Apple docs host: \(configuration.appleDeveloperBaseURL.absoluteString)
        """

        let completion = try await completeChat(
            systemPrompt: systemPrompt,
            userPrompt: userPrompt,
            purpose: "LM Studio keyword extraction"
        )

        let decoded: AssistantSearchPlan = try decodeModel(from: completion)
        return normalized(plan: decoded, request: request)
    }

    func synthesizeCandidates(
        need: String,
        plan: AssistantSearchPlan,
        definitions: [DocumentationDefinition],
        limit: Int
    ) async throws -> [AssistantCandidate] {
        let responseSchemaDescription = """
        Reply with a JSON object only:
        {
          "candidates": [
            {
              "apiName": "...",
              "packageName": "...",
              "confidence": 0.0,
              "explanation": "...",
              "codeSnippet": "...",
              "sourceURL": "..."
            }
          ]
        }
        Choose at most \(limit) candidates, sorted by confidence descending.
        Keep code snippets short and realistic.
        """

        let definitionsPayload = definitions.map {
            LLMDefinitionPayload(
                title: $0.title,
                packageName: $0.packageName,
                symbolKind: $0.symbolKind,
                declaration: $0.declaration,
                abstract: $0.abstract,
                overviewExcerpt: $0.overviewExcerpt,
                sourceURL: $0.sourceURL,
                matchedKeywords: $0.matchedKeywords,
                source: $0.source.rawValue
            )
        }

        let userPayload = LLMRankingPayload(
            need: need,
            normalizedNeed: plan.normalizedNeed,
            strategyNote: plan.strategyNote,
            keywords: plan.keywords.map(\.term),
            packages: plan.packages.map(\.name),
            definitions: definitionsPayload,
            limit: limit
        )

        let userPromptData = try encoder.encode(userPayload)
        let userPrompt = String(decoding: userPromptData, as: UTF8.self)

        let completion = try await completeChat(
            systemPrompt: responseSchemaDescription,
            userPrompt: userPrompt,
            purpose: "LM Studio candidate synthesis"
        )

        let decoded: RankedCandidatesEnvelope = try decodeModel(from: completion)
        return Array(decoded.candidates.prefix(limit))
    }

    private func completeChat(systemPrompt: String, userPrompt: String, purpose: String) async throws -> String {
        let request = LMStudioChatCompletionRequest(
            model: configuration.lmStudioModel,
            temperature: 0.1,
            messages: [
                .init(role: "system", content: systemPrompt),
                .init(role: "user", content: userPrompt),
            ]
        )

        let requestBody = try encoder.encode(request)
        let response = try await transport.send(
            OutboundRequest(
                purpose: purpose,
                method: .post,
                url: configuration.lmStudioChatCompletionsURL,
                headers: [
                    "Content-Type": "application/json",
                    "Accept": "application/json",
                ],
                body: requestBody,
                timeout: configuration.outboundRequestTimeout,
                acceptedStatusCodes: 200...299
            )
        )

        let decoded = try decoder.decode(LMStudioChatCompletionResponse.self, from: response.body)
        guard let content = decoded.choices.first?.message.content, content.isEmpty == false else {
            throw RemoteServiceError.missingContent(purpose)
        }

        return content
    }

    private func decodeModel<Model: Decodable>(from content: String) throws -> Model {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)

        if let data = trimmed.data(using: .utf8), let decoded = try? decoder.decode(Model.self, from: data) {
            return decoded
        }

        guard let jsonPayload = trimmed.firstJSONObjectSubstring, let data = jsonPayload.data(using: .utf8) else {
            throw RemoteServiceError.decodingFailure("LM Studio JSON output")
        }

        return try decoder.decode(Model.self, from: data)
    }

    private func normalized(plan: AssistantSearchPlan, request: AssistantQueryRequest) -> AssistantSearchPlan {
        let fallbackPlan = AssistantSearchPlan.heuristic(from: request)
        let normalizedKeywords = plan.keywords.filter { $0.term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }
        let normalizedPackages = plan.packages.filter { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }

        return AssistantSearchPlan(
            normalizedNeed: plan.normalizedNeed.isEmpty ? fallbackPlan.normalizedNeed : plan.normalizedNeed,
            keywords: normalizedKeywords.isEmpty ? fallbackPlan.keywords : Array(normalizedKeywords.prefix(6)),
            packages: normalizedPackages.isEmpty ? fallbackPlan.packages : Array(normalizedPackages.prefix(4)),
            strategyNote: plan.strategyNote.isEmpty ? fallbackPlan.strategyNote : plan.strategyNote
        )
    }
}

private struct LMStudioChatCompletionRequest: Encodable, Sendable {
    struct Message: Encodable, Sendable {
        let role: String
        let content: String
    }

    let model: String
    let temperature: Double
    let messages: [Message]
}

private struct LMStudioChatCompletionResponse: Decodable, Sendable {
    struct Choice: Decodable, Sendable {
        struct Message: Decodable, Sendable {
            let role: String?
            let content: String?
        }

        let index: Int?
        let message: Message
    }

    let choices: [Choice]
}

private struct LLMRankingPayload: Encodable, Sendable {
    let need: String
    let normalizedNeed: String
    let strategyNote: String
    let keywords: [String]
    let packages: [String]
    let definitions: [LLMDefinitionPayload]
    let limit: Int
}

private struct LLMDefinitionPayload: Encodable, Sendable {
    let title: String
    let packageName: String
    let symbolKind: String
    let declaration: String?
    let abstract: String
    let overviewExcerpt: String
    let sourceURL: String
    let matchedKeywords: [String]
    let source: String
}

private struct RankedCandidatesEnvelope: Decodable, Sendable {
    let candidates: [AssistantCandidate]
}

private extension String {
    var firstJSONObjectSubstring: String? {
        guard let start = firstIndex(of: "{") else { return nil }

        var depth = 0
        var index = start
        var isEscaped = false
        var isInsideString = false

        while index < endIndex {
            let character = self[index]

            if character == "\\" && isEscaped == false {
                isEscaped = true
                index = self.index(after: index)
                continue
            }

            if character == "\"" && isEscaped == false {
                isInsideString.toggle()
            } else if isInsideString == false {
                if character == "{" {
                    depth += 1
                } else if character == "}" {
                    depth -= 1
                    if depth == 0 {
                        return String(self[start...index])
                    }
                }
            }

            isEscaped = false
            index = self.index(after: index)
        }

        return nil
    }
}
