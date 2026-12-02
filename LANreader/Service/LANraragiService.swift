//
// Created on 9/9/20.
//

import Foundation
import Alamofire
import Logging
import Dependencies
import os

actor LANraragiService {
    public static let downloadPath = try? FileManager.default.url(
        for: .cachesDirectory,
        in: .userDomainMask,
        appropriateFor: nil,
        create: true
    )
    .appendingPathComponent("current session", conformingTo: .folder)

    public static let cachePath = try? FileManager.default.url(
        for: .documentDirectory,
        in: .userDomainMask,
        appropriateFor: nil,
        create: true
    )
    .appendingPathComponent("cached", conformingTo: .folder)

    private static let logger = Logger(label: "LANraragiService")

    private static let newAPIMinVersion = "0.9.70"
    private static let stampsMinVersion = "0.9.80"

    static let shared = LANraragiService()

    private var url = UserDefaults.standard.string(forKey: SettingsKey.lanraragiUrl) ?? ""
    private var authInterceptor = AuthInterceptor(apiKey: nil)
    private var session: Session
    private let snakeCaseEncoder: JSONDecoder
    private let imageService = ImageService.shared

    private var urlSession: URLSession?
    private var urlSessionDelegate: URLSessionDelegateHandler?
    private let backgroundSessionConfiguration: URLSessionConfiguration?
    private var queuingCacheIDs: Set<String> = []

    // shortcut: Offline startup assumes the new API; revisit if legacy-server recovery is needed.
    private(set) var useNewAPI: Bool = true
    private(set) var supportsStamps: Bool?
    private(set) var supportsChapterMutations: Bool?
    private(set) var serverVersion: String?

    init(backgroundSessionConfiguration: URLSessionConfiguration? = nil) {
        self.backgroundSessionConfiguration = backgroundSessionConfiguration
        self.session = Session(interceptor: authInterceptor)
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

    private func fetchServerInfo(url: String, apiKey: String) async throws -> VerificationResult {
        let (interceptor, session) = makeSession(apiKey: apiKey)
        let cacher = ResponseCacher(behavior: .doNotCache)
        let serverInfo = try await session.request("\(url)/api/info")
            .cacheResponse(using: cacher)
            .validate(statusCode: 200...200)
            .serializingDecodable(ServerInfo.self, decoder: self.snakeCaseEncoder)
            .value

        return VerificationResult(interceptor: interceptor, session: session, serverInfo: serverInfo)
    }

    func verifyClient(url: String, apiKey: String) async throws -> ServerInfo {
        let result = try await fetchServerInfo(url: url, apiKey: apiKey)

        self.url = url
        self.authInterceptor = result.interceptor
        self.session = result.session
        updateServerCapabilities(
            serverVersion: result.serverInfo.version,
            supportsServerProgress: result.serverInfo.supportsServerProgress(apiKey: apiKey)
        )
        return result.serverInfo
    }

    func checkServerVersionAtStartup() async {
        let storedUrl = UserDefaults.standard.string(forKey: SettingsKey.lanraragiUrl) ?? ""
        let storedApiKey = UserDefaults.standard.string(forKey: SettingsKey.lanraragiApiKey) ?? ""

        guard !storedUrl.isEmpty else {
            Self.logger.info("No server URL configured, skipping version check")
            return
        }

        do {
            let result = try await fetchServerInfo(url: storedUrl, apiKey: storedApiKey)
            updateServerCapabilities(
                serverVersion: result.serverInfo.version,
                supportsServerProgress: result.serverInfo.supportsServerProgress(apiKey: storedApiKey)
            )
        } catch {
            Self.logger.warning("Failed to check server version at startup: \(error.localizedDescription)")
        }
    }

    func updateServerCapabilities(serverVersion: String, supportsServerProgress: Bool? = nil) {
        self.serverVersion = serverVersion
        self.useNewAPI = Self.compareVersions(serverVersion, isAtLeast: Self.newAPIMinVersion)
        self.supportsStamps = Self.compareVersions(serverVersion, isAtLeast: Self.stampsMinVersion)
        self.supportsChapterMutations = self.useNewAPI
        if let supportsServerProgress {
            UserDefaults.standard.set(supportsServerProgress, forKey: SettingsKey.serverProgress)
        }
        let supportsStamps = self.supportsStamps == true
        Self.logger.info(
            "Server version: \(serverVersion), using new API: \(self.useNewAPI), supports stamps: \(supportsStamps)"
        )
    }

    private static func compareVersions(_ version: String, isAtLeast minVersion: String) -> Bool {
        let versionComponents = version.split(separator: ".").compactMap { Int($0) }
        let minComponents = minVersion.split(separator: ".").compactMap { Int($0) }

        // Pad arrays to same length with zeros
        let maxLength = max(versionComponents.count, minComponents.count)
        let paddedVersion = versionComponents + Array(repeating: 0, count: maxLength - versionComponents.count)
        let paddedMin = minComponents + Array(repeating: 0, count: maxLength - minComponents.count)

        for (version, minVersion) in zip(paddedVersion, paddedMin) {
            if version > minVersion { return true }
            if version < minVersion { return false }
        }
        return true // versions are equal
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

    /// Whether a request failed because Low Data Mode blocked it.
    static func isBlockedByLowDataMode(_ error: any Error) -> Bool {
        let urlError = (error as? AFError)?.underlyingError as? URLError ?? error as? URLError
        return urlError?.networkUnavailableReason == .constrained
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
            throw response.error ?? URLError(.badServerResponse)
        }

        switch statusCode {
        case 200:
            // A download that was cancelled or cut off keeps its 200 status and the bytes received so
            // far, so the result's error is what tells it apart from a complete image.
            return try response.result.get()
        case 202:
            return nil
        default:
            throw response.error
                ?? AFError.responseValidationFailed(reason: .unacceptableStatusCode(code: statusCode))
        }
    }

    func queuePageThumbnails(id: String) async -> DataTask<PageThumbnailQueueResponse> {
        return session.request("\(url)/api/archives/\(id)/files/thumbnails", method: .post)
            .validate(statusCode: [200, 202])
            .serializingDecodable(PageThumbnailQueueResponse.self)
    }

    func updateArchiveThumbnail(id: String, page: Int) -> DataTask<String> {
        let query = ["page": page]
        return session.request(
            "\(url)/api/archives/\(id)/thumbnail",
            method: .put,
            parameters: query,
            encoding: URLEncoding.queryString
        )
            .validate(statusCode: 200...200)
            .serializingString()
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
            throw response.error ?? URLError(.badServerResponse)
        }

        switch statusCode {
        case 200:
            let data = try response.result.get()
            return try JSONDecoder().decode(ArchiveSearchResponse.self, from: data)
        case 204:
            throw LANraragiError.searchEngineInitializing
        default:
            throw response.error
                ?? AFError.responseValidationFailed(reason: .unacceptableStatusCode(code: statusCode))
        }
    }

    func randomArchives(
        category: String? = nil,
        filter: String? = nil,
        groupByTanks: Bool? = nil
    ) async -> DataTask<ArchiveRandomResponse> {
        var query = [String: String]()
        query["count"] = "100"
        if let category = category {
            query["category"] = category
        }
        if let filter = filter {
            query["filter"] = filter
        }
        if let groupByTanks {
            query["groupby_tanks"] = String(groupByTanks)
        }
        return session.request("\(url)/api/search/random", method: .get, parameters: query)
            .validate(statusCode: 200...200)
            .serializingDecodable(ArchiveRandomResponse.self)
    }

    func retrieveArchiveMetadata(id: String) async -> DataTask<ArchiveIndexResponse> {
        session.request("\(url)/api/archives/\(id)/metadata")
            .validate(statusCode: 200...200)
            .serializingDecodable(ArchiveIndexResponse.self)
    }

    func retrieveFullTankoubon(id: String, page: Int = -1) async -> DataTask<TankoubonFullResponse> {
        session.request("\(url)/api/tankoubons/\(id)/full", parameters: ["page": page])
            .validate(statusCode: 200...200)
            .serializingDecodable(TankoubonFullResponse.self)
    }

    func updateTankoubon(
        id: String,
        archives: [String]? = nil,
        name: String? = nil,
        summary: String? = nil,
        tags: String? = nil,
        appendTags: Bool? = nil
    ) async -> DataTask<GenericSuccessResponse> {
        let metadata: TankoubonMetadataUpdateRequest?
        if name != nil || summary != nil || tags != nil || appendTags != nil {
            metadata = TankoubonMetadataUpdateRequest(
                name: name,
                summary: summary,
                tags: tags,
                appendTags: appendTags
            )
        } else {
            metadata = nil
        }

        let request = TankoubonUpdateRequest(archives: archives, metadata: metadata)
        return session.request(
            "\(url)/api/tankoubons/\(id)",
            method: .put,
            parameters: request,
            encoder: JSONParameterEncoder.default
        )
        .validate(statusCode: 200...200)
        .serializingDecodable(GenericSuccessResponse.self)
    }

    func createTankoubon(name: String) async -> DataTask<TankoubonCreateResponse> {
        session.request(
            "\(url)/api/tankoubons",
            method: .put,
            parameters: ["name": name],
            encoding: URLEncoding(destination: .httpBody)
        )
        .validate(statusCode: 200...200)
        .serializingDecodable(TankoubonCreateResponse.self)
    }

    func deleteTankoubon(id: String) async -> DataTask<GenericSuccessResponse> {
        session.request("\(url)/api/tankoubons/\(id)", method: .delete)
            .validate(statusCode: 200...200)
            .serializingDecodable(GenericSuccessResponse.self)
    }

    func updateTankoubonThumbnail(id: String, page: Int) async -> DataTask<TankoubonThumbnailUpdateResponse> {
        session.request(
            "\(url)/api/tankoubons/\(id)/thumbnail",
            method: .put,
            parameters: ["page": page],
            encoding: URLEncoding(destination: .queryString)
        )
            .validate(statusCode: 200...200)
            .serializingDecodable(TankoubonThumbnailUpdateResponse.self)
    }

    func updateTankoubonReadProgress(id: String, progress: Int) async -> DataTask<TankoubonProgressResponse> {
        session.request("\(url)/api/tankoubons/\(id)/progress/\(progress)", method: .put)
            .validate(statusCode: 200...200)
            .serializingDecodable(TankoubonProgressResponse.self)
    }

    func retrieveCategories() async -> DataTask<[ArchiveCategoriesResponse]> {
        session.request("\(url)/api/categories")
            .validate()
            .serializingDecodable([ArchiveCategoriesResponse].self)
    }

    func addArchiveToCategory(categoryId: String, archiveId: String) async -> DataTask<GenericSuccessResponse> {
        session.request("\(url)/api/categories/\(categoryId)/\(archiveId)", method: .put)
            .validate(statusCode: 200...200)
            .serializingDecodable(GenericSuccessResponse.self)
    }

    func removeArchiveFromCategory(categoryId: String, archiveId: String) async -> DataTask<GenericSuccessResponse> {
        session.request("\(url)/api/categories/\(categoryId)/\(archiveId)", method: .delete)
            .validate(statusCode: 200...200)
            .serializingDecodable(GenericSuccessResponse.self)
    }

    func extractArchive(id: String) async -> DataTask<ArchiveExtractResponse> {
        if useNewAPI {
            return session.request("\(url)/api/archives/\(id)/files", method: .get)
                .validate()
                .serializingDecodable(ArchiveExtractResponse.self)
        } else {
            return session.request("\(url)/api/archives/\(id)/extract", method: .post)
                .validate()
                .serializingDecodable(ArchiveExtractResponse.self)
        }
    }

    func retrieveStamps(id: String, page: Int) async -> DataTask<ArchiveStampsResponse> {
        session.request("\(url)/api/archives/\(id)/stamps/\(page)", method: .get)
            .validate(statusCode: 200...200)
            .serializingDecodable(ArchiveStampsResponse.self)
    }

    func addArchiveChapter(id: String, page: Int, title: String) async -> DataTask<GenericSuccessResponse> {
        session.request(
            "\(url)/api/archives/\(id)/toc",
            method: .put,
            parameters: ["page": page, "title": title],
            encoding: URLEncoding(destination: .queryString)
        )
        .validate(statusCode: 200...200)
        .serializingDecodable(GenericSuccessResponse.self)
    }

    func deleteArchiveChapter(id: String, page: Int) async -> DataTask<GenericSuccessResponse> {
        session.request(
            "\(url)/api/archives/\(id)/toc",
            method: .delete,
            parameters: ["page": page],
            encoding: URLEncoding(destination: .queryString)
        )
        .validate(statusCode: 200...200)
        .serializingDecodable(GenericSuccessResponse.self)
    }

    func addStamp(
        id: String,
        page: Int,
        content: String,
        position: String
    ) async -> DataTask<AddStampResponse> {
        session.request(
            "\(url)/api/archives/\(id)/stamps/\(page)",
            method: .put,
            parameters: [
                "content": content,
                "position": position
            ],
            encoding: URLEncoding(destination: .queryString)
        )
        .validate(statusCode: 200...200)
        .serializingDecodable(AddStampResponse.self)
    }

    func updateStamp(id: String, content: String) async -> DataTask<GenericSuccessResponse> {
        session.request(
            "\(url)/api/stamps/\(id)",
            method: .put,
            parameters: ["content": content],
            encoding: URLEncoding(destination: .queryString)
        )
        .validate(statusCode: 200...200)
        .serializingDecodable(GenericSuccessResponse.self)
    }

    func deleteStamp(id: String) async -> DataTask<GenericSuccessResponse> {
        session.request("\(url)/api/stamps/\(id)", method: .delete)
            .validate(statusCode: 200...200)
            .serializingDecodable(GenericSuccessResponse.self)
    }

    private func resolveArchivePageURL(page: String) -> URL {
        let baseURL = getDomainURL(from: self.url)
        return URL(string: page, relativeTo: baseURL)!.absoluteURL
    }

    func fetchArchivePage(page: String) -> DownloadRequest {
        let request = URLRequest(url: resolveArchivePageURL(page: page))
        return session.download(request).validate()
    }

    func clearNewFlag(id: String) -> DataTask<String> {
        session.request("\(url)/api/archives/\(id)/isnew", method: .delete)
            .validate(statusCode: 200...200)
            .serializingString()
    }

    func updateArchive(archive: ArchiveItem) async -> DataTask<String> {
        var query = [String: String]()
        query["title"] = archive.name
        query["tags"] = archive.tags

        return session.request(
            "\(url)/api/archives/\(archive.id)/metadata",
            method: .put,
            parameters: query,
            encoding: URLEncoding.queryString
        )
        .validate(statusCode: 200...200)
        .serializingString()
    }

    func updateArchiveReadProgress(id: String, progress: Int) async -> DataTask<String> {
        session.request("\(url)/api/archives/\(id)/progress/\(progress)", method: .put)
            .validate(statusCode: 200...200)
            .serializingString()
    }

    func deleteArchive(id: String) async -> DataTask<GenericSuccessResponse> {
        session.request("\(url)/api/archives/\(id)", method: .delete)
            .validate(statusCode: 200...200)
            .serializingDecodable(GenericSuccessResponse.self)

    }

    func queueUrlDownload(downloadUrl: String) async -> DataTask<QueueUrlDownloadResponse> {
        let query = ["url": downloadUrl]
        return session.request("\(url)/api/download_url",
                               method: .post,
                               parameters: query,
                               encoding: URLEncoding.queryString)
            .validate(statusCode: 200...200)
            .serializingDecodable(QueueUrlDownloadResponse.self)
    }

    func checkJobStatus(id: Int) async -> DataTask<JobStatus> {
        session.request("\(url)/api/minion/\(id)/detail", method: .get)
                .validate(statusCode: 200...200)
                .serializingDecodable(JobStatus.self)
    }

    func checkBasicJobStatus(id: Int) async -> DataTask<BasicJobStatus> {
        session.request("\(url)/api/minion/\(id)", method: .get)
            .validate(statusCode: 200...200)
            .serializingDecodable(BasicJobStatus.self)
    }

    func databaseStats() async -> DataTask<[StatsResponse]> {
        let parameters: [String: String] = useNewAPI ? ["hide_excluded_namespaces": "true"] : [:]
        return session.request(
            "\(url)/api/database/stats",
            method: .get,
            parameters: parameters,
            encoding: URLEncoding.queryString
        )
            .validate(statusCode: 200...200)
            .serializingDecodable([StatsResponse].self)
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

extension LANraragiService {
    func retrieveStampedPages(id: String) async -> DataTask<ArchiveStampedPagesResponse> {
        session.request("\(url)/api/archives/\(id)/stamps", method: .get)
            .validate(statusCode: 200...200)
            .serializingDecodable(ArchiveStampedPagesResponse.self)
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
        let folder = Self.cachePath?.appendingPathComponent(archiveId, conformingTo: .folder)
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
        if let folder = Self.cachePath?.appendingPathComponent(archiveId, conformingTo: .folder) {
            try? FileManager.default.removeItem(at: folder)
        }
    }

}

final class AuthInterceptor: RequestInterceptor, Sendable {

    private let apiKey: String

    init(apiKey: String?) {
        self.apiKey = apiKey ?? UserDefaults.standard.string(forKey: SettingsKey.lanraragiApiKey) ?? ""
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
           let cachePath = LANraragiService.cachePath {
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
