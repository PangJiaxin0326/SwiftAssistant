import Vapor

private enum RuntimeConfigurationKey: StorageKey {
    typealias Value = AppRuntimeConfiguration
}

private enum HTTPTransportKey: StorageKey {
    typealias Value = any HTTPTransporting
}

private enum QueryAssistantServiceKey: StorageKey {
    typealias Value = any QueryAssistantServicing
}

extension Application {
    var runtimeConfiguration: AppRuntimeConfiguration {
        get {
            guard let configuration = storage[RuntimeConfigurationKey.self] else {
                fatalError("AppRuntimeConfiguration has not been configured.")
            }
            return configuration
        }
        set {
            storage[RuntimeConfigurationKey.self] = newValue
        }
    }

    var outboundHTTPTransport: (any HTTPTransporting)? {
        get { storage[HTTPTransportKey.self] }
        set { storage[HTTPTransportKey.self] = newValue }
    }

    var queryAssistantService: any QueryAssistantServicing {
        get {
            guard let service = storage[QueryAssistantServiceKey.self] else {
                fatalError("Query assistant service has not been configured.")
            }
            return service
        }
        set {
            storage[QueryAssistantServiceKey.self] = newValue
        }
    }

    func installQueryAssistantServices() {
        let configuration = runtimeConfiguration
        let transport = outboundHTTPTransport ?? URLSessionHTTPTransport()
        outboundHTTPTransport = transport

        let lmStudioClient = LMStudioClient(
            configuration: configuration,
            transport: transport
        )
        let documentationClient = AppleDeveloperDocumentationClient(
            configuration: configuration,
            transport: transport,
            logger: logger
        )

        queryAssistantService = QueryAssistantService(
            keywordExtractor: lmStudioClient,
            answerSynthesizer: lmStudioClient,
            documentationClient: documentationClient,
            indexStore: QueriedAPISymbolIndexer(),
            logger: logger
        )
    }
}
