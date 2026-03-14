import Fluent
import Foundation
import Logging

protocol QueryAssistantServicing: Sendable {
    func handle(_ request: AssistantQueryRequest, database: any Database) async throws -> AssistantQueryResponse
}

protocol KeywordExtracting: Sendable {
    func extractPlan(from request: AssistantQueryRequest) async throws -> AssistantSearchPlan
}

protocol AnswerSynthesizing: Sendable {
    func synthesizeCandidates(
        need: String,
        plan: AssistantSearchPlan,
        definitions: [DocumentationDefinition],
        limit: Int
    ) async throws -> [AssistantCandidate]
}

protocol DocumentationSearching: Sendable {
    func fetchDefinitions(for plan: AssistantSearchPlan) async -> DocumentationLookupResult
}

struct QueryAssistantService: QueryAssistantServicing, Sendable {
    let keywordExtractor: any KeywordExtracting
    let answerSynthesizer: any AnswerSynthesizing
    let documentationClient: any DocumentationSearching
    let indexStore: QueriedAPISymbolIndexer
    let logger: Logger

    func handle(_ request: AssistantQueryRequest, database: any Database) async throws -> AssistantQueryResponse {
        logger.info(
            "Handling assistant query request.",
            metadata: [
                "need": .string(request.need),
                "preferredPackages": .string(request.preferredPackages.joined(separator: ", ")),
                "maxCandidates": .stringConvertible(request.effectiveMaxCandidates),
            ]
        )

        let plan = await resolvedPlan(for: request)
        logger.info(
            "Resolved assistant search plan.",
            metadata: [
                "normalizedNeed": .string(plan.normalizedNeed),
                "packages": .string(plan.packages.map(\.name).joined(separator: ", ")),
                "keywords": .string(plan.keywords.map(\.term).joined(separator: ", ")),
            ]
        )

        let lookupResult = await documentationClient.fetchDefinitions(for: plan)
        if lookupResult.diagnostics.isEmpty == false {
            logger.warning(
                "Apple documentation lookup completed with diagnostics.",
                metadata: [
                    "fallbackUsed": .stringConvertible(lookupResult.fallbackUsed),
                    "diagnostics": .string(lookupResult.diagnostics.joined(separator: " | ")),
                ]
            )
        }

        try await indexStore.persistLiveDefinitions(lookupResult.definitions, on: database)

        let candidates = await resolvedCandidates(
            request: request,
            plan: plan,
            definitions: lookupResult.definitions
        )

        let response = AssistantQueryResponse(
            normalizedNeed: plan.normalizedNeed,
            searchPlan: plan,
            fetchedDefinitions: lookupResult.definitions.map(FetchedDefinitionResponse.init(definition:)),
            candidates: Array(candidates.prefix(request.effectiveMaxCandidates)),
            fallbackUsed: lookupResult.fallbackUsed
        )

        logger.info(
            "Assistant query request completed.",
            metadata: [
                "fallbackUsed": .stringConvertible(response.fallbackUsed),
                "definitionCount": .stringConvertible(response.fetchedDefinitions.count),
                "candidateCount": .stringConvertible(response.candidates.count),
            ]
        )

        return response
    }

    private func resolvedPlan(for request: AssistantQueryRequest) async -> AssistantSearchPlan {
        do {
            return try await keywordExtractor.extractPlan(from: request)
        } catch {
            return .heuristic(from: request)
        }
    }

    private func resolvedCandidates(
        request: AssistantQueryRequest,
        plan: AssistantSearchPlan,
        definitions: [DocumentationDefinition]
    ) async -> [AssistantCandidate] {
        do {
            let synthesized = try await answerSynthesizer.synthesizeCandidates(
                need: request.need,
                plan: plan,
                definitions: definitions,
                limit: request.effectiveMaxCandidates
            )

            if synthesized.isEmpty == false {
                return synthesized
            }
        } catch {
            // Fall through to heuristics.
        }

        return DocumentationDefinitionHeuristics.rank(
            need: request.need,
            definitions: definitions,
            limit: request.effectiveMaxCandidates
        )
    }
}

struct DocumentationLookupResult: Sendable {
    let definitions: [DocumentationDefinition]
    let fallbackUsed: Bool
    let diagnostics: [String]

    static func fallback(plan: AssistantSearchPlan, reason: String, diagnostics: [String] = []) -> DocumentationLookupResult {
        let combinedDiagnostics = Array(([reason] + diagnostics).reduce(into: [String]()) { partialResult, diagnostic in
            guard partialResult.contains(diagnostic) == false else { return }
            partialResult.append(diagnostic)
        })

        return DocumentationLookupResult(
            definitions: DocumentationDefinitionHeuristics.makeFallbackDefinitions(for: plan),
            fallbackUsed: true,
            diagnostics: combinedDiagnostics
        )
    }
}

struct DocumentationDefinition: Sendable {
    let title: String
    let packageName: String
    let symbolKind: String
    let declaration: String?
    let abstract: String
    let overviewExcerpt: String
    let sourceURL: String
    let source: LookupSource
    let matchedKeywords: [String]
}

struct QueriedAPISymbolIndexer: Sendable {
    func persistLiveDefinitions(_ definitions: [DocumentationDefinition], on database: any Database) async throws {
        for definition in definitions where definition.source == .liveDocumentation {
            if let existing = try await QueriedAPISymbolIndex.query(on: database)
                .filter(\.$documentationPath == definition.sourceURL)
                .first()
            {
                existing.queryCount += 1
                existing.matchedKeywordsCSV = definition.matchedKeywords.joined(separator: ", ")
                existing.symbolKind = definition.symbolKind
                existing.packageName = definition.packageName
                existing.symbolName = definition.title
                try await existing.save(on: database)
            } else {
                let model = QueriedAPISymbolIndex(
                    packageName: definition.packageName,
                    symbolName: definition.title,
                    symbolKind: definition.symbolKind,
                    documentationPath: definition.sourceURL,
                    matchedKeywordsCSV: definition.matchedKeywords.joined(separator: ", "),
                    queryCount: 1,
                    lookupSource: definition.source.rawValue
                )
                try await model.save(on: database)
            }
        }
    }
}

enum DocumentationDefinitionHeuristics {
    static func makeFallbackDefinitions(for plan: AssistantSearchPlan) -> [DocumentationDefinition] {
        let packages = plan.packages.isEmpty ? ["Foundation"] : plan.packages.map(\.name)
        let keywords = plan.keywords.isEmpty ? ["API"] : plan.keywords.map(\.term)

        return zip(packages, keywords).prefix(3).map { package, keyword in
            DocumentationDefinition(
                title: keyword,
                packageName: package,
                symbolKind: "symbol",
                declaration: nil,
                abstract: "Dummy fallback generated because Apple documentation could not be queried successfully.",
                overviewExcerpt: "Use this as a placeholder candidate and verify the exact Apple API manually on developer.apple.com.",
                sourceURL: "https://developer.apple.com/documentation/\(package.lowercased())",
                source: .dummyFallback,
                matchedKeywords: [keyword]
            )
        }
    }

    static func rank(
        need: String,
        definitions: [DocumentationDefinition],
        limit: Int
    ) -> [AssistantCandidate] {
        let needLower = need.localizedLowercase

        return definitions
            .sorted { lhs, rhs in
                heuristicScore(for: lhs, needLower: needLower) > heuristicScore(for: rhs, needLower: needLower)
            }
            .prefix(limit)
            .enumerated()
            .map { offset, definition in
                AssistantCandidate(
                    apiName: definition.title,
                    packageName: definition.packageName,
                    confidence: max(0.4, 0.9 - (Double(offset) * 0.15)),
                    explanation: definition.abstract,
                    codeSnippet: snippet(for: definition),
                    sourceURL: definition.sourceURL
                )
            }
    }

    private static func heuristicScore(for definition: DocumentationDefinition, needLower: String) -> Int {
        var score = 0
        if definition.source == .liveDocumentation { score += 100 }
        if needLower.contains(definition.title.localizedLowercase) { score += 80 }
        if definition.matchedKeywords.contains(where: { needLower.contains($0.localizedLowercase) }) { score += 40 }
        if definition.overviewExcerpt.localizedLowercase.contains("async") { score += 10 }
        return score
    }

    private static func snippet(for definition: DocumentationDefinition) -> String {
        let symbolName = definition.title
        let kind = definition.symbolKind.localizedLowercase

        if symbolName == "URLSession" {
            return """
            let url = URL(string: "https://example.com/data.json")!
            let (data, _) = try await URLSession.shared.data(from: url)
            """
        }

        if kind.contains("protocol") {
            return """
            struct Example: \(symbolName) {
                // implement the required members
            }
            """
        }

        if let declaration = definition.declaration, declaration.contains("(") {
            return """
            // Start from the documented declaration:
            \(declaration)
            """
        }

        return """
        let value = \(symbolName)()
        // configure and use `value`
        """
    }
}

private extension FetchedDefinitionResponse {
    init(definition: DocumentationDefinition) {
        self.init(
            title: definition.title,
            packageName: definition.packageName,
            symbolKind: definition.symbolKind,
            declaration: definition.declaration,
            abstract: definition.abstract,
            overviewExcerpt: definition.overviewExcerpt,
            sourceURL: definition.sourceURL,
            source: definition.source,
            matchedKeywords: definition.matchedKeywords
        )
    }
}

extension AssistantSearchPlan {
    static func heuristic(from request: AssistantQueryRequest) -> AssistantSearchPlan {
        let normalizedNeed = request.need.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = normalizedNeed
            .split(whereSeparator: { $0.isLetter == false && $0.isNumber == false && $0 != "." })
            .map(String.init)
            .filter { $0.count > 2 }

        let uniqueKeywords = Array(NSOrderedSet(array: tokens).array as? [String] ?? [])
        let keywords = Array(uniqueKeywords.prefix(5)).enumerated().map { index, token in
            AssistantSearchPlan.KeywordHint(
                term: token,
                confidence: max(0.4, 0.85 - (Double(index) * 0.1)),
                reason: "Heuristic keyword extracted from the user's request."
            )
        }

        let packages: [AssistantSearchPlan.PackageHint]
        if request.preferredPackages.isEmpty == false {
            packages = request.preferredPackages.prefix(4).map {
                AssistantSearchPlan.PackageHint(
                    name: $0,
                    confidence: 0.8,
                    reason: "Provided directly by the user."
                )
            }
        } else if normalizedNeed.localizedCaseInsensitiveContains("swiftui") {
            packages = [.init(name: "SwiftUI", confidence: 0.65, reason: "The request mentions SwiftUI explicitly.")]
        } else if normalizedNeed.localizedCaseInsensitiveContains("uikit") {
            packages = [.init(name: "UIKit", confidence: 0.65, reason: "The request mentions UIKit explicitly.")]
        } else {
            packages = [.init(name: "Foundation", confidence: 0.45, reason: "Foundation is the safest default package for general Apple API lookups.")]
        }

        return AssistantSearchPlan(
            normalizedNeed: normalizedNeed,
            keywords: keywords.isEmpty ? [
                .init(term: "API", confidence: 0.35, reason: "Fallback keyword because the request had no strong tokens.")
            ] : keywords,
            packages: packages,
            strategyNote: "Use these packages and symbol-like keywords to search Apple Developer Documentation."
        )
    }
}
