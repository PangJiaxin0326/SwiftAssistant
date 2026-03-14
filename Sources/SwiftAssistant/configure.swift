import Fluent
import FluentPostgresDriver
import FluentSQLiteDriver
import Vapor

// configures your application
public func configure(_ app: Application) async throws {
    let runtimeConfiguration = AppRuntimeConfiguration(environment: app.environment)
    app.runtimeConfiguration = runtimeConfiguration
    let autoMigrateOnBoot = switch app.environment {
    case .production:
        Environment.get("AUTO_MIGRATE_ON_BOOT")?.localizedLowercase == "true"
    case .testing:
        true
    default:
        Environment.get("AUTO_MIGRATE_ON_BOOT")?.localizedLowercase != "false"
    }

    switch runtimeConfiguration.database {
    case .postgres(let configuration):
        app.databases.use(
            DatabaseConfigurationFactory.postgres(
                configuration: configuration
            ),
            as: .psql
        )
    case .sqliteMemory:
        app.databases.use(.sqlite(.memory), as: .sqlite)
        app.logger.notice("Using in-memory SQLite for the testing environment.")
    }

    app.migrations.add(CreateQueriedAPISymbolIndex())
    if autoMigrateOnBoot {
        try await app.autoMigrate()
        app.logger.notice("Applied migrations automatically on boot for the current environment.")
    }
    app.installQueryAssistantServices()

    // register routes
    try routes(app)
}
