import Fluent

struct CreateQueriedAPISymbolIndex: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.schema(QueriedAPISymbolIndex.schema)
            .id()
            .field("package_name", .string, .required)
            .field("symbol_name", .string, .required)
            .field("symbol_kind", .string)
            .field("documentation_path", .string, .required)
            .field("matched_keywords_csv", .string, .required)
            .field("query_count", .int, .required)
            .field("lookup_source", .string, .required)
            .field("first_seen_at", .datetime)
            .field("last_seen_at", .datetime)
            .unique(on: "documentation_path")
            .create()
    }

    func revert(on database: any Database) async throws {
        try await database.schema(QueriedAPISymbolIndex.schema).delete()
    }
}
