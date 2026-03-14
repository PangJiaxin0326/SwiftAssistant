import Foundation
import Logging

struct AppleDeveloperDocumentationClient: DocumentationSearching, Sendable {
    private let configuration: AppRuntimeConfiguration
    private let transport: any HTTPTransporting
    private let logger: Logger

    init(configuration: AppRuntimeConfiguration, transport: any HTTPTransporting, logger: Logger) {
        self.configuration = configuration
        self.transport = transport
        self.logger = logger
    }

    func fetchDefinitions(for plan: AssistantSearchPlan) async -> DocumentationLookupResult {
        logger.info(
            "Starting Apple documentation lookup.",
            metadata: [
                "packages": .string(plan.packages.map(\.name).joined(separator: ", ")),
                "keywords": .string(plan.keywords.map(\.term).joined(separator: ", ")),
            ]
        )

        let searchSummary = await searchHits(for: plan)
        let searchHits = searchSummary.hits

        guard searchHits.isEmpty == false else {
            logger.warning(
                "Apple documentation lookup found no usable search results.",
                metadata: [
                    "diagnostics": .string(searchSummary.diagnostics.joined(separator: " | ")),
                ]
            )
            return .fallback(
                plan: plan,
                reason: "No documentation search results matched the requested packages and keywords.",
                diagnostics: searchSummary.diagnostics
            )
        }

        let topHits = Array(searchHits.prefix(configuration.maximumDefinitionsToFetch))
        let definitionSummary = await fetchDefinitions(from: topHits)
        let definitions = definitionSummary.definitions
        let diagnostics = searchSummary.diagnostics + definitionSummary.diagnostics

        if definitions.isEmpty {
            logger.error(
                "Apple documentation lookup found search hits, but no definitions could be parsed.",
                metadata: [
                    "hitCount": .stringConvertible(topHits.count),
                    "diagnostics": .string(diagnostics.joined(separator: " | ")),
                ]
            )
            return .fallback(
                plan: plan,
                reason: "Documentation pages were found, but their detail payloads could not be parsed.",
                diagnostics: diagnostics
            )
        }

        logger.info(
            "Apple documentation lookup succeeded.",
            metadata: [
                "searchHitCount": .stringConvertible(searchHits.count),
                "definitionCount": .stringConvertible(definitions.count),
                "diagnosticCount": .stringConvertible(diagnostics.count),
            ]
        )
        return DocumentationLookupResult(
            definitions: definitions,
            fallbackUsed: false,
            diagnostics: diagnostics
        )
    }

    private func searchHits(for plan: AssistantSearchPlan) async -> SearchSummary {
        let keywords = Array(plan.keywords.prefix(configuration.maximumKeywordCountPerPackage))
        let packages = plan.packages.isEmpty ? [AssistantSearchPlan.PackageHint(name: "Foundation", confidence: 0.25, reason: "Heuristic fallback package")] : plan.packages

        let workItems = packages.flatMap { package in
            keywords.map { keyword in
                DocumentationSearchWorkItem(
                    package: package,
                    keyword: keyword,
                    query: "\(package.name) \(keyword.term)"
                )
            }
        }

        let summaries = await withTaskGroup(of: SearchSummary.self) { group in
            for workItem in workItems {
                group.addTask {
                    await search(workItem: workItem)
                }
            }

            var results = [SearchSummary]()
            for await summary in group {
                results.append(summary)
            }
            return results
        }

        let collectedHits = summaries.flatMap(\.hits)
        let diagnostics = summaries.flatMap(\.diagnostics)

        let deduplicated = Dictionary(grouping: collectedHits, by: \.path)
            .compactMap { _, hits in hits.max(by: { $0.score < $1.score }) }
            .sorted(by: { $0.score > $1.score })

        logger.debug(
            "Apple documentation lookup aggregated search hits.",
            metadata: [
                "workItemCount": .stringConvertible(workItems.count),
                "rawHitCount": .stringConvertible(collectedHits.count),
                "deduplicatedHitCount": .stringConvertible(deduplicated.count),
            ]
        )

        return SearchSummary(hits: deduplicated, diagnostics: diagnostics)
    }

    private func search(workItem: DocumentationSearchWorkItem) async -> SearchSummary {
        do {
            let scoped = try await performSearch(
                query: workItem.query,
                workItem: workItem,
                requirePackageMatch: true,
                strategyName: "scoped"
            )

            if scoped.hits.isEmpty == false {
                return scoped
            }

            logger.notice(
                "Scoped Apple documentation search returned no usable hits; retrying with keyword-only search.",
                metadata: [
                    "query": .string(workItem.query),
                    "keyword": .string(workItem.keyword.term),
                    "package": .string(workItem.package.name),
                ]
            )

            let fallback = try await performSearch(
                query: workItem.keyword.term,
                workItem: workItem,
                requirePackageMatch: false,
                strategyName: "keyword-only"
            )
            return SearchSummary(hits: fallback.hits, diagnostics: scoped.diagnostics + fallback.diagnostics)
        } catch {
            let diagnostic = "Apple docs search request failed for '\(workItem.query)': \(error.localizedDescription)"
            logger.error(
                "Apple documentation search request failed.",
                metadata: [
                    "query": .string(workItem.query),
                    "package": .string(workItem.package.name),
                    "keyword": .string(workItem.keyword.term),
                    "error": .string(error.localizedDescription),
                ]
            )
            return SearchSummary(hits: [], diagnostics: [diagnostic])
        }
    }

    private func performSearch(
        query: String,
        workItem: DocumentationSearchWorkItem,
        requirePackageMatch: Bool,
        strategyName: String
    ) async throws -> SearchSummary {
        var components = URLComponents(url: configuration.appleDeveloperSearchURL, resolvingAgainstBaseURL: false)
        components?.queryItems = [
            .init(name: "q", value: query),
            .init(name: "type", value: "Documentation"),
        ]

        guard let url = components?.url else {
            throw RemoteServiceError.decodingFailure("Apple documentation search URL")
        }

        logger.info(
            "Sending Apple documentation search request.",
            metadata: [
                "strategy": .string(strategyName),
                "query": .string(query),
                "url": .string(url.absoluteString),
            ]
        )

        let response = try await transport.send(
            OutboundRequest(
                purpose: "Apple Developer documentation search",
                method: .get,
                url: url,
                headers: [:],
                body: nil,
                timeout: configuration.outboundRequestTimeout,
                acceptedStatusCodes: 200...299
            )
        )

        let html = String(decoding: response.body, as: UTF8.self)
        let parser = SearchResultsHTMLParser()
        let parsedHits = parser.parseDocumentationResults(from: html)
        let filteredHits = parsedHits
            .filter { hit in
                let packageMatches = requirePackageMatch ? hit.matches(package: workItem.package) : true
                return packageMatches && hit.matches(keyword: workItem.keyword)
            }
            .map { hit in
                var scoredHit = hit
                scoredHit.score = scoredHit.score(for: workItem)
                scoredHit.matchedKeywords = [workItem.keyword.term]
                return scoredHit
            }

        let diagnostics = diagnosticsForFilteredHits(
            parsedHits: parsedHits,
            filteredHits: filteredHits,
            query: query,
            workItem: workItem,
            requirePackageMatch: requirePackageMatch,
            strategyName: strategyName
        )

        logger.info(
            "Parsed Apple documentation search response.",
            metadata: [
                "strategy": .string(strategyName),
                "query": .string(query),
                "parsedHitCount": .stringConvertible(parsedHits.count),
                "filteredHitCount": .stringConvertible(filteredHits.count),
                "samplePaths": .string(filteredHits.prefix(3).map(\.path).joined(separator: ", ")),
            ]
        )

        if parsedHits.isEmpty {
            logger.debug(
                "Apple documentation search body preview after zero parser matches.",
                metadata: [
                    "strategy": .string(strategyName),
                    "query": .string(query),
                    "contentType": .string(response.headers["Content-Type"] ?? ""),
                    "containsSearchResultClass": .stringConvertible(html.contains(#"search-result documentation"#)),
                    "containsURLSession": .stringConvertible(html.localizedCaseInsensitiveContains("URLSession")),
                    "bodyPreview": .string(String(html.prefix(500)).cleanedDocumentationText),
                ]
            )
        }

        return SearchSummary(hits: filteredHits, diagnostics: diagnostics)
    }

    private func diagnosticsForFilteredHits(
        parsedHits: [AppleDocumentationSearchHit],
        filteredHits: [AppleDocumentationSearchHit],
        query: String,
        workItem: DocumentationSearchWorkItem,
        requirePackageMatch: Bool,
        strategyName: String
    ) -> [String] {
        guard filteredHits.isEmpty else { return [] }

        if parsedHits.isEmpty {
            return ["Apple docs \(strategyName) search returned zero documentation results for '\(query)'."]
        }

        let packageMatchedCount = parsedHits.filter { $0.matches(package: workItem.package) }.count
        let keywordMatchedCount = parsedHits.filter { $0.matches(keyword: workItem.keyword) }.count
        let sampleHits = parsedHits.prefix(3).map { hit in
            "\(hit.title) [\(hit.primaryPackage)]"
        }.joined(separator: ", ")

        var reasons = [String]()
        if requirePackageMatch && packageMatchedCount == 0 {
            reasons.append("package '\(workItem.package.name)' did not match any parsed Apple docs results")
        }
        if keywordMatchedCount == 0 {
            reasons.append("keyword '\(workItem.keyword.term)' did not match any parsed Apple docs results")
        }
        if reasons.isEmpty {
            reasons.append("parsed results were filtered out by the scoped matching rules")
        }

        return [
            "Apple docs \(strategyName) search for '\(query)' parsed \(parsedHits.count) result(s), but none were kept because \(reasons.joined(separator: " and ")). Sample hits: \(sampleHits)"
        ]
    }

    private func fetchDefinitions(from hits: [AppleDocumentationSearchHit]) async -> DefinitionFetchSummary {
        let summaries = await withTaskGroup(of: DefinitionFetchSummary.self) { group in
            for hit in hits {
                group.addTask {
                    await fetchDefinitionSummary(for: hit)
                }
            }

            var results = [DefinitionFetchSummary]()
            for await summary in group {
                results.append(summary)
            }
            return results
        }

        let definitions = summaries.flatMap(\.definitions)
        let diagnostics = summaries.flatMap(\.diagnostics)

        return DefinitionFetchSummary(
            definitions: definitions.sorted(by: { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }),
            diagnostics: diagnostics
        )
    }

    private func fetchDefinitionSummary(for hit: AppleDocumentationSearchHit) async -> DefinitionFetchSummary {
        do {
            guard let definition = try await fetchDefinition(for: hit) else {
                let diagnostic = "Apple docs detail payload for '\(hit.path)' could not be parsed into a definition."
                logger.warning(
                    "Apple documentation detail payload could not be parsed into a definition.",
                    metadata: [
                        "path": .string(hit.path),
                        "title": .string(hit.title),
                    ]
                )
                return DefinitionFetchSummary(definitions: [], diagnostics: [diagnostic])
            }

            logger.info(
                "Fetched Apple documentation definition successfully.",
                metadata: [
                    "path": .string(hit.path),
                    "title": .string(definition.title),
                    "package": .string(definition.packageName),
                ]
            )
            return DefinitionFetchSummary(definitions: [definition], diagnostics: [])
        } catch {
            let diagnostic = "Apple docs detail fetch failed for '\(hit.path)': \(error.localizedDescription)"
            logger.error(
                "Apple documentation detail fetch failed.",
                metadata: [
                    "path": .string(hit.path),
                    "title": .string(hit.title),
                    "error": .string(error.localizedDescription),
                ]
            )
            return DefinitionFetchSummary(definitions: [], diagnostics: [diagnostic])
        }
    }

    private func fetchDefinition(for hit: AppleDocumentationSearchHit) async throws -> DocumentationDefinition? {
        let jsonURL = try buildDocumentationDataURL(for: hit.path, fileExtension: "json")
        logger.info(
            "Fetching Apple documentation detail JSON.",
            metadata: [
                "path": .string(hit.path),
                "jsonURL": .string(jsonURL.absoluteString),
            ]
        )

        let response = try await transport.send(
            OutboundRequest(
                purpose: "Apple Developer documentation detail",
                method: .get,
                url: jsonURL,
                headers: [:],
                body: nil,
                timeout: configuration.outboundRequestTimeout,
                acceptedStatusCodes: 200...299
            )
        )

        return try DocumentationJSONParser().parse(
            jsonData: response.body,
            webpageURL: configuration.appleDeveloperBaseURL.appending(path: hit.path),
            matchedKeywords: hit.matchedKeywords,
            fallbackPackageName: hit.primaryPackage
        )
    }

    private func buildDocumentationDataURL(for path: String, fileExtension: String) throws -> URL {
        let trimmedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let segments = trimmedPath.split(separator: "/").map(String.init)
        let encodedSegments = segments.map { segment in
            segment.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? segment
        }

        guard let relativeURL = URL(string: encodedSegments.joined(separator: "/") + ".\(fileExtension)") else {
            throw RemoteServiceError.decodingFailure("Apple documentation detail path")
        }

        return configuration.appleDeveloperDataBaseURL.appending(path: relativeURL.relativeString)
    }
}

private struct DocumentationSearchWorkItem: Sendable {
    let package: AssistantSearchPlan.PackageHint
    let keyword: AssistantSearchPlan.KeywordHint
    let query: String
}

private struct SearchSummary: Sendable {
    let hits: [AppleDocumentationSearchHit]
    let diagnostics: [String]
}

private struct DefinitionFetchSummary: Sendable {
    let definitions: [DocumentationDefinition]
    let diagnostics: [String]
}

private struct SearchResultsHTMLParser: Sendable {
    private let resultRegex = try! NSRegularExpression(
        pattern: #"(?s)<li class="search-result documentation[^"]*">.*?<article>(.*?)</article>\s*</li>"#
    )
    private let anchorRegex = try! NSRegularExpression(
        pattern: #"<a href="([^"]+)" class="inline-block click-analytics-result"[^>]*>\s*(.*?)\s*</a>"#
    )
    private let breadcrumbRegex = try! NSRegularExpression(
        pattern: #"(?s)<li class="breadcrumb-list-item breadcrumb-module">\s*(.*?)\s*</li>"#
    )
    private let descriptionRegex = try! NSRegularExpression(
        pattern: #"(?s)<p class="result-description smaller lighter">(.*?)</p>"#
    )

    func parseDocumentationResults(from html: String) -> [AppleDocumentationSearchHit] {
        let nsHTML = html as NSString

        return resultRegex.matches(in: html, range: NSRange(location: 0, length: nsHTML.length)).compactMap { match in
            guard match.numberOfRanges >= 2 else { return nil }
            let block = nsHTML.substring(with: match.range(at: 1))
            return parseBlock(block)
        }
    }

    private func parseBlock(_ block: String) -> AppleDocumentationSearchHit? {
        let nsBlock = block as NSString

        guard
            let anchorMatch = anchorRegex.firstMatch(in: block, range: NSRange(location: 0, length: nsBlock.length)),
            anchorMatch.numberOfRanges >= 3
        else {
            return nil
        }

        let path = htmlDecoded(nsBlock.substring(with: anchorMatch.range(at: 1))).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let title = stripHTML(from: htmlDecoded(nsBlock.substring(with: anchorMatch.range(at: 2))))
        let description = firstMatch(in: block, using: descriptionRegex).map(htmlDecoded(_:)).map(stripHTML(from:))
        let breadcrumbs = breadcrumbRegex.matches(in: block, range: NSRange(location: 0, length: nsBlock.length)).map {
            stripHTML(from: htmlDecoded(nsBlock.substring(with: $0.range(at: 1))))
        }

        return AppleDocumentationSearchHit(
            title: title,
            path: path,
            description: description ?? "",
            breadcrumbs: breadcrumbs,
            score: 0,
            matchedKeywords: []
        )
    }

    private func firstMatch(in source: String, using regex: NSRegularExpression) -> String? {
        let nsSource = source as NSString
        guard let match = regex.firstMatch(in: source, range: NSRange(location: 0, length: nsSource.length)), match.numberOfRanges >= 2 else {
            return nil
        }
        return nsSource.substring(with: match.range(at: 1))
    }

    private func htmlDecoded(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
    }

    private func stripHTML(from value: String) -> String {
        value.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private struct DocumentationJSONParser: Sendable {
    func parse(
        jsonData: Data,
        webpageURL: URL,
        matchedKeywords: [String],
        fallbackPackageName: String
    ) throws -> DocumentationDefinition? {
        let node = try JSONDecoder().decode(AppleDocumentationRenderNode.self, from: jsonData)
        let title = node.metadata?.title ?? webpageURL.lastPathComponent
        let abstract = node.abstract?
            .compactMap(\.text)
            .joined(separator: " ")
            .cleanedDocumentationText
            ?? "No abstract was available in the fetched documentation."
        let packageName = node.metadata?.modules?.first?.name ?? fallbackPackageName
        let symbolKind = node.metadata?.symbolKind ?? "symbol"

        return DocumentationDefinition(
            title: title,
            packageName: packageName,
            symbolKind: symbolKind,
            declaration: nil,
            abstract: abstract,
            overviewExcerpt: abstract.cleanedDocumentationText,
            sourceURL: webpageURL.absoluteString,
            source: .liveDocumentation,
            matchedKeywords: matchedKeywords
        )
    }
}

private struct AppleDocumentationRenderNode: Decodable, Sendable {
    struct Metadata: Decodable, Sendable {
        struct Module: Decodable, Sendable {
            let name: String
        }

        let title: String?
        let symbolKind: String?
        let modules: [Module]?
    }

    struct AbstractPart: Decodable, Sendable {
        let text: String?
    }

    let metadata: Metadata?
    let abstract: [AbstractPart]?
}

private struct AppleDocumentationSearchHit: Sendable {
    let title: String
    let path: String
    let description: String
    let breadcrumbs: [String]
    var score: Int
    var matchedKeywords: [String]

    var primaryPackage: String {
        breadcrumbs.first ?? "Unknown"
    }

    func matches(package: AssistantSearchPlan.PackageHint) -> Bool {
        let normalizedPackage = package.name.packageLookupKey
        return breadcrumbs.contains(where: { $0.packageLookupKey == normalizedPackage })
            || path.packageLookupKey.contains(normalizedPackage)
    }

    func matches(keyword: AssistantSearchPlan.KeywordHint) -> Bool {
        let keywordValue = keyword.term.localizedLowercase
        return title.localizedLowercase.contains(keywordValue)
            || description.localizedLowercase.contains(keywordValue)
            || path.localizedLowercase.contains(keywordValue)
    }

    func score(for workItem: DocumentationSearchWorkItem) -> Int {
        var total = 0
        let titleLower = title.localizedLowercase
        let descriptionLower = description.localizedLowercase
        let keywordLower = workItem.keyword.term.localizedLowercase
        let packageLower = workItem.package.name.packageLookupKey

        if titleLower == keywordLower { total += 120 }
        if titleLower.contains(keywordLower) { total += 80 }
        if descriptionLower.contains(keywordLower) { total += 35 }
        if breadcrumbs.contains(where: { $0.packageLookupKey == packageLower }) { total += 70 }
        if path.packageLookupKey.contains(packageLower) { total += 50 }
        total += Int(workItem.keyword.confidence * 10)
        total += Int(workItem.package.confidence * 10)
        return total
    }
}

private extension String {
    var packageLookupKey: String {
        String(lowercased().filter { $0.isLetter || $0.isNumber })
    }

    var cleanedDocumentationText: String {
        self
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func cleanedMarkdownExcerpt(limit: Int) -> String {
        let flattened = cleanedDocumentationText
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard flattened.count > limit else { return flattened }
        let endIndex = flattened.index(flattened.startIndex, offsetBy: limit)
        return flattened[..<endIndex].trimmingCharacters(in: .whitespacesAndNewlines) + "..."
    }
}
