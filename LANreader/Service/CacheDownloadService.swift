import Dependencies
import Foundation
import Logging
import os

actor CacheDownloadService {
    static let shared = CacheDownloadService(connectionProvider: {
        await LANraragiService.shared.currentConnection
    })

    private let connectionProvider: @Sendable () async -> ServerConnection
    private let imageService: ImageService
    private let cacheRootURL: URL?
    private let sessionConfiguration: URLSessionConfiguration?

    private var urlSession: URLSession?
    private var urlSessionDelegate: CacheDownloadSessionDelegate?
    private var queuingCacheIDs: Set<String> = []
    private var removingCacheCounts: [String: Int] = [:]

    init(
        connectionProvider: @escaping @Sendable () async -> ServerConnection,
        imageService: ImageService = .shared,
        cacheRootURL: URL? = PageStorage.cachePath,
        sessionConfiguration: URLSessionConfiguration? = nil
    ) {
        self.connectionProvider = connectionProvider
        self.imageService = imageService
        self.cacheRootURL = cacheRootURL
        self.sessionConfiguration = sessionConfiguration
    }

    private func getURLSession() -> URLSession {
        if let urlSession {
            return urlSession
        }
        let config = sessionConfiguration
            ?? URLSessionConfiguration.background(withIdentifier: "com.jif.LANreader.download")
        config.isDiscretionary = false
        config.httpMaximumConnectionsPerHost = 5
        let delegate = CacheDownloadSessionDelegate(imageService: imageService, cacheRootURL: cacheRootURL)
        self.urlSessionDelegate = delegate
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        self.urlSession = session
        return session
    }

    func activeCacheDownloadIDs() async -> Set<String> {
        let tasks = await getURLSession().allTasks
        let restoredIDs = tasks.compactMap { task in
            task.state == .completed ? nil : task.originalRequest?.value(forHTTPHeaderField: "X-Archive-Id")
        }
        return queuingCacheIDs.union(urlSessionDelegate?.activeArchiveIDs() ?? []).union(restoredIDs)
    }

    func cachePages(archiveId: String, pages: [ReaderExtractedPage]) async throws {
        guard removingCacheCounts[archiveId] == nil else { return }
        guard queuingCacheIDs.insert(archiveId).inserted else { return }
        defer { queuingCacheIDs.remove(archiveId) }
        let tasks = await getURLSession().allTasks
        let connection = await connectionProvider()
        try Task.checkCancellation()
        guard removingCacheCounts[archiveId] == nil,
              queuingCacheIDs.contains(archiveId) else { return }
        urlSessionDelegate?.resumeDownloads(archiveId: archiveId)
        let activePages = Set(tasks.compactMap { task -> Int? in
            guard task.state != .completed,
                  task.originalRequest?.value(forHTTPHeaderField: "X-Archive-Id") == archiveId else { return nil }
            return task.originalRequest?.value(forHTTPHeaderField: "X-Page-Number").flatMap(Int.init)
        }).union(urlSessionDelegate?.activePageNumbers(archiveId: archiveId) ?? [])
        let folder = cacheRootURL?.appendingPathComponent(archiveId, conformingTo: .folder)
        let storedPages = imageService.validStoredPageNumbers(folderUrl: folder, totalPages: pages.count)
        // shortcut: Retry assumes unchanged source page order; add a mapping if mutable books need support.
        for (index, page) in pages.enumerated() where !storedPages.contains(index + 1)
            && !activePages.contains(index + 1) {
            try Task.checkCancellation()
            enqueuePageDownload(page: page.path, archiveId: archiveId, pageNumber: index + 1, connection: connection)
        }
    }

    nonisolated func saveAndCacheArchive(
        _ archive: ArchiveItem,
        pages: [ReaderExtractedPage],
        toc: [ArchiveChapter]? = nil,
        database: AppDatabase
    ) async throws {
        var cache = ArchiveCache(
            id: archive.id,
            title: archive.name,
            tags: archive.tags,
            thumbnail: (try? database.readArchiveThumbnail(archive.id))?.thumbnail,
            cached: false,
            totalPages: pages.count,
            toc: toc ?? archive.toc,
            lastUpdate: Date(),
            progress: archive.progress
        )
        try database.saveCache(&cache)
        try await cachePages(archiveId: archive.id, pages: pages)
    }

    nonisolated func removeCachedArchive(
        archiveId: String,
        database: AppDatabase
    ) async throws -> Bool {
        guard try database.deleteCache(archiveId) else {
            return false
        }
        await removeCachedPages(archiveId: archiveId)
        return true
    }

    func removeCachedPages(archiveId: String) async {
        removingCacheCounts[archiveId, default: 0] += 1
        defer {
            let remaining = (removingCacheCounts[archiveId] ?? 1) - 1
            removingCacheCounts[archiveId] = remaining > 0 ? remaining : nil
        }
        queuingCacheIDs.remove(archiveId)
        let session = getURLSession()
        urlSessionDelegate?.discardDownloads(archiveId: archiveId)
        for task in await session.allTasks
        where task.originalRequest?.value(forHTTPHeaderField: "X-Archive-Id") == archiveId {
            task.cancel()
        }
        if let folder = cacheRootURL?.appendingPathComponent(archiveId, conformingTo: .folder) {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func enqueuePageDownload(
        page: String,
        archiveId: String,
        pageNumber: Int,
        connection: ServerConnection
    ) {
        var request = URLRequest(url: connection.resolvePageURL(page))
        request.setValue("Bearer \(connection.encodedApiKey)", forHTTPHeaderField: "Authorization")
        request.setValue(archiveId, forHTTPHeaderField: "X-Archive-Id")
        request.setValue("\(pageNumber)", forHTTPHeaderField: "X-Page-Number")
        let task = getURLSession().downloadTask(with: request)
        urlSessionDelegate?.track(task)
        task.resume()
    }
}

private final class CacheDownloadSessionDelegate: NSObject, URLSessionDelegate, URLSessionDownloadDelegate, Sendable {
    private let imageService: ImageService
    private let cacheRootURL: URL?
    private let activeRequests = OSAllocatedUnfairLock(initialState: [Int: URLRequest]())
    private let discardedArchiveIDs = OSAllocatedUnfairLock(initialState: Set<String>())
    private let logger = Logger(label: "CacheDownload")

    init(imageService: ImageService, cacheRootURL: URL?) {
        self.imageService = imageService
        self.cacheRootURL = cacheRootURL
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
           let cacheRootURL {
            let folder = cacheRootURL.appendingPathComponent(archiveId, conformingTo: .folder)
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

extension CacheDownloadService: DependencyKey {
    static let liveValue = CacheDownloadService.shared
    static let testValue = CacheDownloadService.shared
}

extension DependencyValues {
    var cacheDownloadService: CacheDownloadService {
        get { self[CacheDownloadService.self] }
        set { self[CacheDownloadService.self] = newValue }
    }
}
