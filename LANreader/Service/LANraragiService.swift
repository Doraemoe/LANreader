//
// Created on 9/9/20.
//

import Foundation
import Alamofire
import Logging
import Dependencies
import os

actor LANraragiService {
    private static let logger = Logger(label: "LANraragiService")

    static let shared = LANraragiService(connection: ServerConnection.load(from: .standard))

    private var connection: ServerConnection
    private var connectionGeneration: UInt64 = 0
    private var url: String { connection.url }
    private var authInterceptor: AuthInterceptor
    private var session: Session
    private let snakeCaseEncoder: JSONDecoder
    private let imageService = ImageService.shared

    private var urlSession: URLSession?
    private var urlSessionDelegate: URLSessionDelegateHandler?
    private let backgroundSessionConfiguration: URLSessionConfiguration?
    private var queuingCacheIDs: Set<String> = []

    private(set) var capabilities: ServerCapabilities

    var useNewAPI: Bool { capabilities.useNewAPI }
    var supportsStamps: Bool? { capabilities.supportsStamps }
    var supportsChapterMutations: Bool? { capabilities.supportsChapterMutations }
    var serverVersion: String? { capabilities.serverVersion }

    init(
        connection: ServerConnection = ServerConnection(),
        capabilities: ServerCapabilities = .offlineDefault,
        backgroundSessionConfiguration: URLSessionConfiguration? = nil
    ) {
        self.connection = connection
        self.capabilities = capabilities
        let interceptor = AuthInterceptor(apiKey: connection.apiKey)
        self.authInterceptor = interceptor
        self.backgroundSessionConfiguration = backgroundSessionConfiguration
        self.session = Session(interceptor: interceptor)
        self.snakeCaseEncoder = JSONDecoder()
        self.snakeCaseEncoder.keyDecodingStrategy = .convertFromSnakeCase
    }

    private func getURLSession() -> URLSession {
        if let urlSession = urlSession {
            return urlSession
        }
        let config = backgroundSessionConfiguration
            ?? URLSessionConfiguration.background(withIdentifier: "com.jif.LANreader.download")
        config.isDiscretionary = false
        config.httpMaximumConnectionsPerHost = 5
        let delegate = URLSessionDelegateHandler(imageService: imageService)
        self.urlSessionDelegate = delegate
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        self.urlSession = session
        return session
    }

    private func makeSession(apiKey: String) -> (AuthInterceptor, Session) {
        let interceptor = AuthInterceptor(apiKey: apiKey)
        let session = Session(interceptor: interceptor)
        return (interceptor, session)
    }

    private func fetchServerInfo(connection: ServerConnection) async throws -> VerificationResult {
        let (interceptor, session) = makeSession(apiKey: connection.apiKey)
        let cacher = ResponseCacher(behavior: .doNotCache)
        let task = session.request("\(connection.url)/api/info")
            .cacheResponse(using: cacher)
            .validate(statusCode: 200...200)
            .serializingDecodable(ServerInfo.self, decoder: self.snakeCaseEncoder)
        let serverInfo = try await perform(task)

        return VerificationResult(interceptor: interceptor, session: session, serverInfo: serverInfo)
    }

    func verifyClient(connection: ServerConnection) async throws -> ServerInfo {
        let result = try await fetchServerInfo(connection: connection)

        self.connectionGeneration &+= 1
        self.connection = connection
        self.authInterceptor = result.interceptor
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

    private func resolveArchivePageURL(page: String) -> URL {
        let baseURL = getDomainURL(from: self.url)
        return URL(string: page, relativeTo: baseURL)!.absoluteURL
    }

    func fetchArchivePage(page: String) -> AsyncThrowingStream<PageDownloadEvent, Error> {
        let request = URLRequest(url: resolveArchivePageURL(page: page))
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

    private func getDomainURL(from urlString: String) -> URL? {
        guard let url = URL(string: urlString) else { return nil }

        // Get components: scheme, host, port
        guard let scheme = url.scheme, let host = url.host else { return nil }

        // Reconstruct just domain part with optional port
        let portPart = url.port != nil ? ":\(url.port!)" : ""
        let domainString = "\(scheme)://\(host)\(portPart)"

        return URL(string: domainString)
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

    func backgroupFetchArchivePage(page: String, archiveId: String, pageNumber: Int) {
        var request = URLRequest(url: resolveArchivePageURL(page: page))
        request.setValue("Bearer \(authInterceptor.encodedApiKey())", forHTTPHeaderField: "Authorization")
        request.setValue(archiveId, forHTTPHeaderField: "X-Archive-Id")
        request.setValue("\(pageNumber)", forHTTPHeaderField: "X-Page-Number")
        let task = getURLSession().downloadTask(with: request)
        urlSessionDelegate?.track(task)
        task.resume()
    }

    func activeCacheDownloadIDs() async -> Set<String> {
        let tasks = await getURLSession().allTasks
        let restoredIDs = tasks.compactMap { task in
            task.state == .completed ? nil : task.originalRequest?.value(forHTTPHeaderField: "X-Archive-Id")
        }
        return queuingCacheIDs.union(urlSessionDelegate?.activeArchiveIDs() ?? []).union(restoredIDs)
    }

    func cachePages(archiveId: String, pages: [ReaderExtractedPage]) async throws {
        guard queuingCacheIDs.insert(archiveId).inserted else { return }
        defer { queuingCacheIDs.remove(archiveId) }
        let tasks = await getURLSession().allTasks
        try Task.checkCancellation()
        guard queuingCacheIDs.contains(archiveId) else { return }
        urlSessionDelegate?.resumeDownloads(archiveId: archiveId)
        let activePages = Set(tasks.compactMap { task -> Int? in
            guard task.state != .completed,
                  task.originalRequest?.value(forHTTPHeaderField: "X-Archive-Id") == archiveId else { return nil }
            return task.originalRequest?.value(forHTTPHeaderField: "X-Page-Number").flatMap(Int.init)
        }).union(urlSessionDelegate?.activePageNumbers(archiveId: archiveId) ?? [])
        let folder = PageStorage.cachePath?.appendingPathComponent(archiveId, conformingTo: .folder)
        let storedPages = imageService.validStoredPageNumbers(folderUrl: folder, totalPages: pages.count)
        // shortcut: Retry assumes unchanged source page order; add a mapping if mutable books need support.
        for (index, page) in pages.enumerated() where !storedPages.contains(index + 1)
            && !activePages.contains(index + 1) {
            try Task.checkCancellation()
            backgroupFetchArchivePage(page: page.path, archiveId: archiveId, pageNumber: index + 1)
        }
    }

    func removeCachedPages(archiveId: String) async {
        queuingCacheIDs.remove(archiveId)
        let session = getURLSession()
        urlSessionDelegate?.discardDownloads(archiveId: archiveId)
        for task in await session.allTasks
        where task.originalRequest?.value(forHTTPHeaderField: "X-Archive-Id") == archiveId {
            task.cancel()
        }
        if let folder = PageStorage.cachePath?.appendingPathComponent(archiveId, conformingTo: .folder) {
            try? FileManager.default.removeItem(at: folder)
        }
    }

}

final class AuthInterceptor: RequestInterceptor, Sendable {

    private let apiKey: String

    init(apiKey: String) {
        self.apiKey = apiKey
    }

    func adapt(_ urlRequest: URLRequest,
               for session: Session,
               completion: @escaping (Result<URLRequest, Error>) -> Void) {
        var modifiedURLRequest = urlRequest
        modifiedURLRequest.headers.add(.authorization(bearerToken: apiKey.data(using: .utf8)!.base64EncodedString()))
        completion(.success(modifiedURLRequest))
    }

    func encodedApiKey() -> String {
        apiKey.data(using: .utf8)!.base64EncodedString()
    }
}

// Separate class to handle URLSession delegate callbacks since actors can't conform to @objc protocols
final class URLSessionDelegateHandler: NSObject, URLSessionDelegate, URLSessionDownloadDelegate, Sendable {
    private let imageService: ImageService
    private let activeRequests = OSAllocatedUnfairLock(initialState: [Int: URLRequest]())
    private let discardedArchiveIDs = OSAllocatedUnfairLock(initialState: Set<String>())
    private let logger = Logger(label: "CacheDownload")

    init(imageService: ImageService) {
        self.imageService = imageService
    }

    func track(_ task: URLSessionTask) {
        guard let request = task.originalRequest else { return }
        activeRequests.withLock { $0[task.taskIdentifier] = request }
    }

    func activeArchiveIDs() -> Set<String> {
        activeRequests.withLock { requests in
            Set(requests.values.compactMap { $0.value(forHTTPHeaderField: "X-Archive-Id") })
        }
    }

    func activePageNumbers(archiveId: String) -> Set<Int> {
        activeRequests.withLock { requests in
            Set(requests.values.compactMap { request in
                guard request.value(forHTTPHeaderField: "X-Archive-Id") == archiveId else { return nil }
                return request.value(forHTTPHeaderField: "X-Page-Number").flatMap(Int.init)
            })
        }
    }

    func discardDownloads(archiveId: String) {
        discardedArchiveIDs.withLock { _ = $0.insert(archiveId) }
    }

    func resumeDownloads(archiveId: String) {
        discardedArchiveIDs.withLock { _ = $0.remove(archiveId) }
    }

    func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        activeRequests.withLock { _ = $0.removeValue(forKey: task.taskIdentifier) }
        if let error {
            logger.error("Cache download failed: \(error.localizedDescription)")
        }
    }

    func urlSession(_: URLSession, downloadTask task: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        track(task)
        guard let response = task.response as? HTTPURLResponse, response.statusCode == 200 else {
            logger.error("Cache download returned an unsuccessful response")
            return
        }
        if let archiveId = task.originalRequest?.value(forHTTPHeaderField: "X-Archive-Id"),
           let pageNumber = task.originalRequest?.value(forHTTPHeaderField: "X-Page-Number"),
           !discardedArchiveIDs.withLock({ $0.contains(archiveId) }),
           let cachePath = PageStorage.cachePath {
            let folder = cachePath.appendingPathComponent(archiveId, conformingTo: .folder)
            let stored = imageService.storePageImage(
                imageUrl: location,
                destinationUrl: folder,
                pageNumber: pageNumber
            )
            if stored == nil {
                logger.error("Cache page was invalid or could not be saved. archive=\(archiveId) page=\(pageNumber)")
            }
        }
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
    let interceptor: AuthInterceptor
    let session: Session
    let serverInfo: ServerInfo
}
