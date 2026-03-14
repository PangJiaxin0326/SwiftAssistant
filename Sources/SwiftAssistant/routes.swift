import Vapor

func routes(_ app: Application) throws {
    app.get { req async in
        APIAssistantStatusResponse(
            service: "swift-api-query-assistant",
            status: "ok",
            documentationHost: app.runtimeConfiguration.appleDeveloperBaseURL.absoluteString,
            llmEndpoint: app.runtimeConfiguration.lmStudioChatCompletionsURL.absoluteString
        )
    }

    try app.register(collection: APIQueryController())
}
