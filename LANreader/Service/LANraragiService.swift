//
// Created on 9/9/20.
//

import Foundation
import Alamofire
import Logging
import Dependencies

actor LANraragiService {
    private static let logger = Logger(label: "LANraragiService")

    static let shared = LANraragiService(connection: ServerConnection.load(from: .standard))

    private var connection: ServerConnection
    private var connectionGeneration: UInt64 = 0
    private var url: String { connection.url }
    private var session: Session
    private let snakeCaseEncoder: JSONDecoder

    private(set) var capabilities: ServerCapabilities

    var currentConnection: ServerConnection { connection }
    var useNewAPI: Bool { capabilities.useNewAPI }
    var supportsStamps: Bool? { capabilities.supportsStamps }
    var supportsChapterMutations: Bool? { capabilities.supportsChapterMutations }
    var serverVersion: String? { capabilities.serverVersion }

    init(
        connection: ServerConnection = ServerConnection(),
        capabilities: ServerCapabilities = .offlineDefault
    ) {
        self.connection = connection
        self.capabilities = capabilities
        self.session = Session(interceptor: AuthInterceptor(apiKey: connection.apiKey))
        self.snakeCaseEncoder = JSONDecoder()
        self.snakeCaseEncoder.keyDecodingStrategy = .convertFromSnakeCase
    }

    private func makeSession(apiKey: String) -> Session {
        Session(interceptor: AuthInterceptor(apiKey: apiKey))
    }

    private func fetchServerInfo(connection: ServerConnection) async throws -> VerificationResult {
        let session = makeSession(apiKey: connection.apiKey)
        let cacher = ResponseCacher(behavior: .doNotCache)
        let task = session.request("\(connection.url)/api/info")
            .cacheResponse(using: cacher)
            .validate(statusCode: 200...200)
            .serializingDecodable(ServerInfo.self, decoder: self.snakeCaseEncoder)
        let serverInfo = try await perform(task)

        return VerificationResult(session: session, serverInfo: serverInfo)
    }

    func verifyClient(connection: ServerConnection) async throws -> ServerInfo {
        let result = try await fetchServerInfo(connection: connection)

        self.connectionGeneration &+= 1
        self.connection = connection
        self.session = result.session
        updateServerCapabilities(ServerCapabilities(serverInfo: result.serverInfo, apiKey: connection.apiKey))
        return result.serverInfo
    }

    @discardableResult
    func checkServerVersion(connection: ServerConnection) async -> ServerCapabilities? {
        guard connection.isConfigured else {
            Self.logger.info("No server URL configured, skipping version check")
            return nil
        }
        guard !self.connection.isConfigured || self.connection == connection else {
            Self.logger.info("Active connection already differs from startup target, skipping version check")
            return nil
        }

        let generation = self.connectionGeneration
        do {
            let result = try await fetchServerInfo(connection: connection)
            guard self.connectionGeneration == generation,
                  !self.connection.isConfigured || self.connection == connection else {
                Self.logger.info("Active connection changed during startup check, discarding stale result")
                return nil
            }
            let resolved = ServerCapabilities(serverInfo: result.serverInfo, apiKey: connection.apiKey)
            updateServerCapabilities(resolved)
            return resolved
        } catch {
            Self.logger.warning("Failed to check server version at startup: \(error.localizedDescription)")
            return nil
        }
    }

    func updateServerCapabilities(_ capabilities: ServerCapabilities) {
        self.capabilities = capabilities
        let version = capabilities.serverVersion ?? "unknown"
        let supportsStamps = capabilities.supportsStamps == true
        Self.logger.info(
            "Server version: \(version), using new API: \(capabilities.useNewAPI), supports stamps: \(supportsStamps)"
        )
    }

    func retrieveArchiveThumbnail(id: String, page: Int = 0) async throws -> Data? {
        try await fetchArchiveThumbnail(id: id, page: page)
    }

    /// Downloads a page thumbnail the server has generated. A background download runs at low
    /// priority and is not sent in Low Data Mode, where it throws a `.constrained` network error.
    func retrieveGeneratedArchiveThumbnail(
        id: String,
        page: Int,
        cacheBust: Int,
        background: Bool = false
    ) async throws -> Data? {
        try await fetchArchiveThumbnail(
            id: id,
            page: page,
            cacheBust: cacheBust,
            disableResponseCache: true,
            background: background
        )
    }

    private func fetchArchiveThumbnail(
        id: String,
        page: Int,
        cacheBust: Int? = nil,
        disableResponseCache: Bool = false,
        background: Bool = false
    ) async throws -> Data? {
        let query = [
            "no_fallback": "true",
            "page": String(page)
        ]
        .merging(cacheBust.map { ["cachebust": String($0)] } ?? [:]) { _, new in new }

        return try await fetchThumbnail(
            path: "/api/archives/\(id)/thumbnail",
            query: query,
            disableResponseCache: disableResponseCache,
            background: background
        )
    }

    func retrieveTankoubonThumbnail(id: String) async throws -> Data? {
        let query = ["no_fallback": "true"]
        return try await fetchThumbnail(path: "/api/tankoubons/\(id)/thumbnail", query: query)
    }

    private func fetchThumbnail(
        path: String,
        query: [String: String],
        disableResponseCache: Bool = false,
        background: Bool = false
    ) async throws -> Data? {
        var components = URLComponents(string: "\(url)\(path)")!
        components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }

        let request = session.request(components.url!, requestModifier: { urlRequest in
            if background {
                urlRequest.allowsConstrainedNetworkAccess = false
            }
        })
        if background {
            request.onURLSessionTaskCreation(on: .global(qos: .utility)) { $0.priority = URLSessionTask.lowPriority }
        }
        let response: DataResponse<Data, AFError>

        if disableResponseCache {
            let cacher = ResponseCacher(behavior: .doNotCache)
            response = await request.cacheResponse(using: cacher).serializingData().response
        } else {
            response = await request.serializingData().response
        }

        guard let statusCode = response.response?.statusCode else {
            throw Self.mapError(response.error ?? URLError(.badServerResponse))
        }

        switch statusCode {
        case 200:
            // A download that was cancelled or cut off keeps its 200 status and the bytes received so
            // far, so the result's error is what tells it apart from a complete image.
            do {
                return try response.result.get()
            } catch {
                throw Self.mapError(error)
            }
        case 202:
            return nil
        default:
            throw Self.mapError(
                response.error
                    ?? AFError.responseValidationFailed(reason: .unacceptableStatusCode(code: statusCode))
            )
        }
    }

    func queuePageThumbnails(id: String) async throws -> PageThumbnailQueueResponse {
        try await decodable(
            session.request("\(url)/api/archives/\(id)/files/thumbnails", method: .post),
            statusCode: [200, 202]
        )
    }

    @discardableResult
    func updateArchiveThumbnail(id: String, page: Int) async throws -> String {
        try await string(session.request(
            "\(url)/api/archives/\(id)/thumbnail",
            method: .put,
            parameters: ["page": page],
            encoding: URLEncoding.queryString
        ))
    }

    func searchArchive(category: String? = nil,
                       filter: String? = nil,
                       start: String = "-1",
                       sortby: String = "title",
                       order: String = "asc",
                       groupByTanks: Bool? = nil) async throws -> ArchiveSearchResponse {
        var query = [String: String]()
        if category != nil {
            query["category"] = category
        }
        if filter != nil {
            query["filter"] = filter
        }
        query["start"] = start
        query["sortby"] = sortby
        query["order"] = order
        if let groupByTanks {
            query["groupby_tanks"] = String(groupByTanks)
        }

        let response = await session.request("\(url)/api/search", parameters: query)
            .validate(statusCode: [200, 204])
            .serializingData(emptyResponseCodes: [204])
            .response

        guard let statusCode = response.response?.statusCode else {
            throw Self.mapError(response.error ?? URLError(.badServerResponse))
        }

        switch statusCode {
        case 200:
            let data: Data
            do {
                data = try response.result.get()
            } catch {
                throw Self.mapError(error)
            }
            return try JSONDecoder().decode(ArchiveSearchResponse.self, from: data)
        case 204:
            throw LANraragiError.searchEngineInitializing
        default:
            throw Self.mapError(
                response.error
                    ?? AFError.responseValidationFailed(reason: .unacceptableStatusCode(code: statusCode))
            )
        }
    }

    func randomArchives(
        category: String? = nil,
        filter: String? = nil,
        groupByTanks: Bool? = nil
    ) async throws -> ArchiveRandomResponse {
        var query = ["count": "100"]
        if let category { query["category"] = category }
        if let filter { query["filter"] = filter }
        if let groupByTanks { query["groupby_tanks"] = String(groupByTanks) }
        return try await decodable(session.request("\(url)/api/search/random", method: .get, parameters: query))
    }

    func retrieveArchiveMetadata(id: String) async throws -> ArchiveIndexResponse {
        try await decodable(session.request("\(url)/api/archives/\(id)/metadata"))
    }

    func retrieveFullTankoubon(id: String, page: Int = -1) async throws -> TankoubonFullResponse {
        try await decodable(session.request("\(url)/api/tankoubons/\(id)/full", parameters: ["page": page]))
    }

    func updateTankoubon(
        id: String,
        archives: [String]? = nil,
        name: String? = nil,
        summary: String? = nil,
        tags: String? = nil,
        appendTags: Bool? = nil
    ) async throws -> GenericSuccessResponse {
        let metadata: TankoubonMetadataUpdateRequest? =
            (name != nil || summary != nil || tags != nil || appendTags != nil)
            ? TankoubonMetadataUpdateRequest(name: name, summary: summary, tags: tags, appendTags: appendTags)
            : nil
        let request = TankoubonUpdateRequest(archives: archives, metadata: metadata)
        return try await decodable(session.request(
            "\(url)/api/tankoubons/\(id)",
            method: .put,
            parameters: request,
            encoder: JSONParameterEncoder.default
        ))
    }

    func createTankoubon(name: String) async throws -> TankoubonCreateResponse {
        try await decodable(session.request(
            "\(url)/api/tankoubons",
            method: .put,
            parameters: ["name": name],
            encoding: URLEncoding(destination: .httpBody)
        ))
    }

    func deleteTankoubon(id: String) async throws -> GenericSuccessResponse {
        try await decodable(session.request("\(url)/api/tankoubons/\(id)", method: .delete))
    }

    func updateTankoubonThumbnail(id: String, page: Int) async throws -> TankoubonThumbnailUpdateResponse {
        try await decodable(session.request(
            "\(url)/api/tankoubons/\(id)/thumbnail",
            method: .put,
            parameters: ["page": page],
            encoding: URLEncoding(destination: .queryString)
        ))
    }

    func updateTankoubonReadProgress(id: String, progress: Int) async throws -> TankoubonProgressResponse {
        try await decodable(session.request("\(url)/api/tankoubons/\(id)/progress/\(progress)", method: .put))
    }

    func retrieveCategories() async throws -> [ArchiveCategoriesResponse] {
        let task = session.request("\(url)/api/categories")
            .validate()
            .serializingDecodable([ArchiveCategoriesResponse].self)
        return try await perform(task)
    }

    func addArchiveToCategory(categoryId: String, archiveId: String) async throws -> GenericSuccessResponse {
        try await decodable(session.request("\(url)/api/categories/\(categoryId)/\(archiveId)", method: .put))
    }

    func removeArchiveFromCategory(categoryId: String, archiveId: String) async throws -> GenericSuccessResponse {
        try await decodable(session.request("\(url)/api/categories/\(categoryId)/\(archiveId)", method: .delete))
    }

    func extractArchive(id: String) async throws -> ArchiveExtractResponse {
        let request = useNewAPI
            ? session.request("\(url)/api/archives/\(id)/files", method: .get)
            : session.request("\(url)/api/archives/\(id)/extract", method: .post)
        return try await perform(request.validate().serializingDecodable(ArchiveExtractResponse.self))
    }

    func retrieveStamps(id: String, page: Int) async throws -> ArchiveStampsResponse {
        try await decodable(session.request("\(url)/api/archives/\(id)/stamps/\(page)", method: .get))
    }

    func addArchiveChapter(id: String, page: Int, title: String) async throws -> GenericSuccessResponse {
        try await decodable(session.request(
            "\(url)/api/archives/\(id)/toc",
            method: .put,
            parameters: ["page": page, "title": title],
            encoding: URLEncoding(destination: .queryString)
        ))
    }

    func deleteArchiveChapter(id: String, page: Int) async throws -> GenericSuccessResponse {
        try await decodable(session.request(
            "\(url)/api/archives/\(id)/toc",
            method: .delete,
            parameters: ["page": page],
            encoding: URLEncoding(destination: .queryString)
        ))
    }

    func addStamp(
        id: String,
        page: Int,
        content: String,
        position: String
    ) async throws -> AddStampResponse {
        try await decodable(session.request(
            "\(url)/api/archives/\(id)/stamps/\(page)",
            method: .put,
            parameters: ["content": content, "position": position],
            encoding: URLEncoding(destination: .queryString)
        ))
    }

    func updateStamp(id: String, content: String) async throws -> GenericSuccessResponse {
        try await decodable(session.request(
            "\(url)/api/stamps/\(id)",
            method: .put,
            parameters: ["content": content],
            encoding: URLEncoding(destination: .queryString)
        ))
    }

    func deleteStamp(id: String) async throws -> GenericSuccessResponse {
        try await decodable(session.request("\(url)/api/stamps/\(id)", method: .delete))
    }

    func fetchArchivePage(page: String) -> AsyncThrowingStream<PageDownloadEvent, Error> {
        let request = URLRequest(url: connection.resolvePageURL(page))
        let downloadRequest = session.download(request).validate()
        return Self.makeDownloadStream(downloadRequest)
    }

    @discardableResult
    func clearNewFlag(id: String) async throws -> String {
        try await string(session.request("\(url)/api/archives/\(id)/isnew", method: .delete))
    }

    @discardableResult
    func updateArchive(archive: ArchiveItem) async throws -> String {
        try await string(session.request(
            "\(url)/api/archives/\(archive.id)/metadata",
            method: .put,
            parameters: ["title": archive.name, "tags": archive.tags],
            encoding: URLEncoding.queryString
        ))
    }

    @discardableResult
    func updateArchiveReadProgress(id: String, progress: Int) async throws -> String {
        try await string(session.request("\(url)/api/archives/\(id)/progress/\(progress)", method: .put))
    }

    func deleteArchive(id: String) async throws -> GenericSuccessResponse {
        try await decodable(session.request("\(url)/api/archives/\(id)", method: .delete))
    }

    func queueUrlDownload(downloadUrl: String) async throws -> QueueUrlDownloadResponse {
        try await decodable(session.request(
            "\(url)/api/download_url",
            method: .post,
            parameters: ["url": downloadUrl],
            encoding: URLEncoding.queryString
        ))
    }

    func checkJobStatus(id: Int) async throws -> JobStatus {
        try await decodable(session.request("\(url)/api/minion/\(id)/detail", method: .get))
    }

    func checkBasicJobStatus(id: Int) async throws -> BasicJobStatus {
        try await decodable(session.request("\(url)/api/minion/\(id)", method: .get))
    }

    func databaseStats() async throws -> [StatsResponse] {
        let parameters: [String: String] = useNewAPI ? ["hide_excluded_namespaces": "true"] : [:]
        return try await decodable(session.request(
            "\(url)/api/database/stats",
            method: .get,
            parameters: parameters,
            encoding: URLEncoding.queryString
        ))
    }
}

private extension LANraragiService {
    func decodable<T: Decodable & Sendable>(
        _ request: DataRequest,
        statusCode: [Int] = [200]
    ) async throws -> T {
        try await perform(request.validate(statusCode: statusCode).serializingDecodable(T.self))
    }

    func string(_ request: DataRequest) async throws -> String {
        try await perform(request.validate(statusCode: 200...200).serializingString())
    }

    func perform<T: Sendable>(_ task: DataTask<T>) async throws -> T {
        do {
            return try await task.value
        } catch {
            throw Self.mapError(error)
        }
    }

    nonisolated static func mapError(_ error: any Error) -> any Error {
        if error is CancellationError || error is LANraragiError {
            return error
        }
        if let afError = error.asAFError, afError.isExplicitlyCancelledError {
            return CancellationError()
        }
        let underlying = error.asAFError?.underlyingError ?? error
        let nsError = underlying as NSError
        if nsError.domain == NSURLErrorDomain {
            if nsError.code == NSURLErrorCancelled {
                return CancellationError()
            }
            if nsError.code == NSURLErrorAppTransportSecurityRequiresSecureConnection {
                return LANraragiError.insecureConnection
            }
        }
        if let urlError = underlying as? URLError, urlError.networkUnavailableReason == .constrained {
            return LANraragiError.blockedByLowDataMode
        }
        if let statusCode = error.asAFError?.responseCode {
            return LANraragiError.httpStatus(statusCode, message: error.localizedDescription)
        }
        return LANraragiError.requestFailed(error.localizedDescription)
    }

    nonisolated static func makeDownloadStream(
        _ downloadRequest: DownloadRequest
    ) -> AsyncThrowingStream<PageDownloadEvent, Error> {
        AsyncThrowingStream { continuation in
            downloadRequest.downloadProgress { progress in
                continuation.yield(.progress(progress.fractionCompleted))
            }

            let downloadTask = Task {
                do {
                    let fileURL = try await downloadRequest.serializingDownloadedFileURL().value
                    continuation.yield(.completed(fileURL))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: mapError(error))
                }
            }

            continuation.onTermination = { termination in
                if case .cancelled = termination {
                    downloadTask.cancel()
                    downloadRequest.cancel()
                }
            }
        }
    }
}

extension LANraragiService {
    func retrieveStampedPages(id: String) async throws -> ArchiveStampedPagesResponse {
        try await decodable(session.request("\(url)/api/archives/\(id)/stamps", method: .get))
    }

    func retrieveItemThumbnail(id: String) async throws -> Data? {
        if id.isTankoubonArchiveId {
            try await retrieveTankoubonThumbnail(id: id)
        } else {
            try await retrieveArchiveThumbnail(id: id)
        }
    }

    func updateItemThumbnail(id: String, page: Int) async throws {
        if id.isTankoubonArchiveId {
            _ = try await updateTankoubonThumbnail(id: id, page: page)
        } else {
            _ = try await updateArchiveThumbnail(id: id, page: page)
        }
    }

    func updateItemReadProgress(id: String, progress: Int) async throws {
        if id.isTankoubonArchiveId {
            _ = try await updateTankoubonReadProgress(id: id, progress: progress)
        } else {
            _ = try await updateArchiveReadProgress(id: id, progress: progress)
        }
    }

    func deleteItem(id: String) async throws -> GenericSuccessResponse {
        if id.isTankoubonArchiveId {
            try await deleteTankoubon(id: id)
        } else {
            try await deleteArchive(id: id)
        }
    }

    func retrieveItemMetadata(id: String) async throws -> ArchiveItem {
        guard id.isTankoubonArchiveId else {
            return try await retrieveArchiveMetadata(id: id).toArchiveItem()
        }
        let tankoubon = try await retrieveFullTankoubon(id: id).result
        return ArchiveItem(
            id: tankoubon.id,
            name: tankoubon.name ?? "",
            extension: "",
            tags: tankoubon.tags ?? "",
            isNew: false,
            progress: tankoubon.progress ?? 0,
            pagecount: tankoubon.fullData?.reduce(0) { $0 + $1.pagecount } ?? 0,
            dateAdded: nil
        )
    }

    func retrieveCategoryItems() async throws -> [CategoryItem] {
        try await retrieveCategories()
            .map { $0.toCategoryItem() }
            .sorted { $0.pinned == "1" && $1.pinned != "1" }
    }
}

final class AuthInterceptor: RequestInterceptor, Sendable {

    private let encodedApiKey: String

    init(apiKey: String) {
        self.encodedApiKey = Data(apiKey.utf8).base64EncodedString()
    }

    func adapt(_ urlRequest: URLRequest,
               for session: Session,
               completion: @escaping (Result<URLRequest, Error>) -> Void) {
        var modifiedURLRequest = urlRequest
        modifiedURLRequest.headers.add(.authorization(bearerToken: encodedApiKey))
        completion(.success(modifiedURLRequest))
    }
}

extension LANraragiService: DependencyKey {
    static let liveValue = LANraragiService.shared
    static let testValue = LANraragiService.shared
}

extension DependencyValues {
  var lanraragiService: LANraragiService {
    get { self[LANraragiService.self] }
    set { self[LANraragiService.self] = newValue }
  }
}

private struct VerificationResult {
    let session: Session
    let serverInfo: ServerInfo
}
