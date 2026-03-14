import Foundation
import Vapor

struct AssistantQueryRequest: Content, Sendable {
    let need: String
    let preferredPackages: [String]
    let maxCandidates: Int?

    init(need: String, preferredPackages: [String] = [], maxCandidates: Int? = nil) {
        self.need = need
        self.preferredPackages = preferredPackages
        self.maxCandidates = maxCandidates
    }

    var effectiveMaxCandidates: Int {
        min(max(maxCandidates ?? 3, 1), 3)
    }

    func withTrimmedNeed(_ trimmedNeed: String) -> Self {
        .init(
            need: trimmedNeed,
            preferredPackages: preferredPackages,
            maxCandidates: maxCandidates
        )
    }
}

struct AssistantQueryResponse: Content, Sendable {
    let normalizedNeed: String
    let searchPlan: AssistantSearchPlan
    let fetchedDefinitions: [FetchedDefinitionResponse]
    let candidates: [AssistantCandidate]
    let fallbackUsed: Bool
}

struct APIAssistantStatusResponse: Content, Sendable {
    let service: String
    let status: String
    let documentationHost: String
    let llmEndpoint: String
}

struct AssistantSearchPlan: Content, Codable, Sendable {
    let normalizedNeed: String
    let keywords: [KeywordHint]
    let packages: [PackageHint]
    let strategyNote: String

    struct KeywordHint: Content, Codable, Sendable {
        let term: String
        let confidence: Double
        let reason: String
    }

    struct PackageHint: Content, Codable, Sendable {
        let name: String
        let confidence: Double
        let reason: String
    }
}

struct FetchedDefinitionResponse: Content, Sendable {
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

struct AssistantCandidate: Content, Codable, Sendable {
    let apiName: String
    let packageName: String
    let confidence: Double
    let explanation: String
    let codeSnippet: String
    let sourceURL: String
}

enum LookupSource: String, Content, Codable, Sendable {
    case liveDocumentation
    case dummyFallback
}

struct QueriedAPISymbolIndexResponse: Content, Sendable {
    let id: UUID?
    let packageName: String
    let symbolName: String
    let symbolKind: String?
    let documentationPath: String
    let matchedKeywords: [String]
    let queryCount: Int
    let lookupSource: LookupSource
    let firstSeenAt: Date?
    let lastSeenAt: Date?

    init(model: QueriedAPISymbolIndex) {
        id = model.id
        packageName = model.packageName
        symbolName = model.symbolName
        symbolKind = model.symbolKind
        documentationPath = model.documentationPath
        matchedKeywords = model.matchedKeywordsCSV
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.isEmpty == false }
        queryCount = model.queryCount
        lookupSource = LookupSource(rawValue: model.lookupSource) ?? .liveDocumentation
        firstSeenAt = model.firstSeenAt
        lastSeenAt = model.lastSeenAt
    }
}
