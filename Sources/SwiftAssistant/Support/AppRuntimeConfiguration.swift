import Foundation
import FluentPostgresDriver
import Vapor

struct AppRuntimeConfiguration: Sendable {
    enum DatabaseSelection: Sendable {
        case postgres(SQLPostgresConfiguration)
        case sqliteMemory
    }

    let database: DatabaseSelection
    let lmStudioChatCompletionsURL: URL
    let lmStudioModel: String
    let appleDeveloperBaseURL: URL
    let appleDeveloperSearchURL: URL
    let appleDeveloperDataBaseURL: URL
    let outboundRequestTimeout: TimeInterval
    let maximumKeywordCountPerPackage: Int
    let maximumDefinitionsToFetch: Int

    init(environment: Environment) {
        let hostname = Environment.get("DATABASE_HOST") ?? "localhost"
        let port = Environment.get("DATABASE_PORT").flatMap(Int.init(_:)) ?? SQLPostgresConfiguration.ianaPortNumber
        let username = Environment.get("DATABASE_USERNAME") ?? "vapor_username"
        let password = Environment.get("DATABASE_PASSWORD") ?? "vapor_password"
        let databaseName = Environment.get("DATABASE_NAME") ?? "vapor_database"

        if environment == .testing {
            database = .sqliteMemory
        } else {
            database = .postgres(
                .init(
                    hostname: hostname,
                    port: port,
                    username: username,
                    password: password,
                    database: databaseName,
                    tls: .disable
                )
            )
        }

        lmStudioChatCompletionsURL = URL(
            string: Environment.get("LM_STUDIO_CHAT_COMPLETIONS_URL") ?? "http://localhost:1234/v1/chat/completions"
        )!
        lmStudioModel = Environment.get("LM_STUDIO_MODEL") ?? "local-model"
        appleDeveloperBaseURL = URL(string: "https://developer.apple.com")!
        appleDeveloperSearchURL = appleDeveloperBaseURL.appending(path: "search/index.php")
        appleDeveloperDataBaseURL = appleDeveloperBaseURL.appending(path: "tutorials/data")
        outboundRequestTimeout = Environment.get("OUTBOUND_REQUEST_TIMEOUT").flatMap(TimeInterval.init(_:)) ?? 15
        maximumKeywordCountPerPackage = Environment.get("MAX_KEYWORDS_PER_PACKAGE").flatMap(Int.init(_:)) ?? 3
        maximumDefinitionsToFetch = Environment.get("MAX_DEFINITIONS_TO_FETCH").flatMap(Int.init(_:)) ?? 6
    }
}
