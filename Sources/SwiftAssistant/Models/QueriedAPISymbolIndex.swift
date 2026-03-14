import Fluent
import Foundation
import struct Foundation.UUID

final class QueriedAPISymbolIndex: Model, @unchecked Sendable {
    static let schema = "queried_api_symbols"

    @ID(key: .id)
    var id: UUID?

    @Field(key: "package_name")
    var packageName: String

    @Field(key: "symbol_name")
    var symbolName: String

    @OptionalField(key: "symbol_kind")
    var symbolKind: String?

    @Field(key: "documentation_path")
    var documentationPath: String

    @Field(key: "matched_keywords_csv")
    var matchedKeywordsCSV: String

    @Field(key: "query_count")
    var queryCount: Int

    @Field(key: "lookup_source")
    var lookupSource: String

    @Timestamp(key: "first_seen_at", on: .create)
    var firstSeenAt: Date?

    @Timestamp(key: "last_seen_at", on: .update)
    var lastSeenAt: Date?

    init() {}

    init(
        id: UUID? = nil,
        packageName: String,
        symbolName: String,
        symbolKind: String?,
        documentationPath: String,
        matchedKeywordsCSV: String,
        queryCount: Int,
        lookupSource: String
    ) {
        self.id = id
        self.packageName = packageName
        self.symbolName = symbolName
        self.symbolKind = symbolKind
        self.documentationPath = documentationPath
        self.matchedKeywordsCSV = matchedKeywordsCSV
        self.queryCount = queryCount
        self.lookupSource = lookupSource
    }
}
