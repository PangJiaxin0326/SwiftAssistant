import Fluent
import Vapor

struct APIQueryController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        let assistant = routes.grouped("assistant")
        assistant.post("query", use: query)
        assistant.get("index", use: index)
    }

    @Sendable
    func query(req: Request) async throws -> AssistantQueryResponse {
        let payload = try req.content.decode(AssistantQueryRequest.self)
        let trimmedNeed = payload.need.trimmingCharacters(in: .whitespacesAndNewlines)

        guard trimmedNeed.isEmpty == false else {
            throw Abort(.badRequest, reason: "`need` must not be empty.")
        }

        req.logger.info(
            "Received assistant query HTTP request.",
            metadata: [
                "need": .string(trimmedNeed),
                "preferredPackages": .string(payload.preferredPackages.joined(separator: ", ")),
            ]
        )

        let response = try await req.application.queryAssistantService.handle(
            payload.withTrimmedNeed(trimmedNeed),
            database: req.db
        )

        req.logger.info(
            "Returning assistant query HTTP response.",
            metadata: [
                "fallbackUsed": .stringConvertible(response.fallbackUsed),
                "definitionCount": .stringConvertible(response.fetchedDefinitions.count),
                "candidateCount": .stringConvertible(response.candidates.count),
            ]
        )

        return response
    }

    @Sendable
    func index(req: Request) async throws -> [QueriedAPISymbolIndexResponse] {
        try await QueriedAPISymbolIndex.query(on: req.db)
            .sort("last_seen_at", .descending)
            .all()
            .map(QueriedAPISymbolIndexResponse.init(model:))
    }
}
