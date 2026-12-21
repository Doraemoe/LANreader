import XCTest
import SwiftUI
import ComposableArchitecture
import GRDB
import OHHTTPStubs
import OHHTTPStubsSwift
import os
@testable import LANreader

// swiftlint:disable file_length

final class CacheDownloadTests: LANreaderTestCase {
    private let testConnection = ServerConnection(url: TestServer.url, apiKey: TestServer.apiKey)

    private static func makeService() -> LANraragiService {
        LANraragiService(
            connection: ServerConnection(url: TestServer.url, apiKey: TestServer.apiKey)
        )
    }

    private static func makeCacheService(for service: LANraragiService) -> CacheDownloadService {
        CacheDownloadService(
            connectionProvider: { await service.currentConnection },
            sessionConfiguration: .ephemeral
        )
    }

    private static func makeCacheService(
        connection: ServerConnection = ServerConnection(url: TestServer.url, apiKey: TestServer.apiKey)
    ) -> CacheDownloadService {
        CacheDownloadService(
            connectionProvider: { connection },
            sessionConfiguration: .ephemeral
        )
    }

    @MainActor
    // swiftlint:disable:next function_body_length
    func testCacheRetryAfterOfflineStartupUsesModernAPIWithoutRefreshingServerInfo() async throws {
        let id = "cacheOfflineStartup-" + UUID().uuidString
        let folder = PageStorage.cachePath!.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let good = cacheTestImageData()
        try good.write(to: folder.appendingPathComponent("1.jpg"))
        let offline = OSAllocatedUnfairLock(initialState: true)
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        stub(condition: isHost("localhost")) { @Sendable request in
            let path = request.url!.path
            requests.withLock { $0.append("\(request.httpMethod!) \(path)") }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer YXBpS2V5")
            XCTAssertNil(request.ohhttpStubs_httpBody)
            XCTAssertNil(request.url!.query)
            if offline.withLock({ $0 }) {
                return HTTPStubsResponse(error: URLError(.notConnectedToInternet))
            }
            switch path {
            case "/api/archives/\(id)/files":
                XCTAssertEqual(request.httpMethod, "GET")
                return HTTPStubsResponse(jsonObject: ["pages": ["./cold-retry/1", "./cold-retry/2"]],
                                         statusCode: 200, headers: ["Content-Type": "application/json"])
            case "/cold-retry/2":
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Archive-Id"), id)
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Page-Number"), "2")
                return HTTPStubsResponse(data: good, statusCode: 200, headers: ["Content-Type": "image/jpeg"])
            default:
                return HTTPStubsResponse(data: Data(), statusCode: 404, headers: nil)
            }
        }
        let service = Self.makeService()
        let cacheService = Self.makeCacheService(for: service)
        await service.checkServerVersion(connection: testConnection)
        let database = try AppDatabase(DatabaseQueue())
        var cache = cacheTestRecord(id: id)
        try database.saveCache(&cache)
        let clock = TestClock()
        let store = TestStore(initialState: CacheFeature.State()) { CacheFeature() } withDependencies: {
            $0.appDatabase = database
            $0.lanraragiService = service
            $0.cacheDownloadService = cacheService
            $0.continuousClock = clock
        }
        store.timeout = .seconds(5)
        store.exhaustivity = .off
        await store.send(.load)
        await store.receive(.cacheDownloadFailed(id))
        offline.withLock { $0 = false }
        let task = await store.send(.retryCache(id))
        await store.receive(.retryCacheFinished(id))
        try await waitForCacheDownloads(cacheService, archiveId: id)
        await receiveCompletionAfterDownloads(store, clock: clock, archiveId: id)
        await task.finish()
        XCTAssertEqual(requests.withLock { $0 }, [
            "GET /api/info", "GET /api/archives/\(id)/files", "GET /cold-retry/2"
        ])
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("1.jpg")), good)
        XCTAssertEqual(try database.readCache(id)?.cached, true)
    }

    @MainActor
    func testCacheRetryActionRecoversMissingPageAndCompletesArchive() async throws {
        let id = "cacheFeatureRetry-" + UUID().uuidString
        let folder = PageStorage.cachePath!.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let good = cacheTestImageData()
        try good.write(to: folder.appendingPathComponent("1.jpg"))
        try Data("error".utf8).write(to: folder.appendingPathComponent("2.img"))
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        let allowFiles = DispatchSemaphore(value: 0)
        defer { allowFiles.signal() }
        stub(condition: isHost("localhost") && isPath("/api/archives/\(id)/files") && isMethodGET()) { @Sendable _ in
            _ = allowFiles.wait(timeout: .now() + 5)
            return HTTPStubsResponse(jsonObject: ["pages": ["./cache-feature/1", "./cache-feature/2"]],
                                     statusCode: 200, headers: ["Content-Type": "application/json"])
        }
        stub(condition: isHost("localhost") && pathStartsWith("/cache-feature/")) { @Sendable request in
            requests.withLock { $0.append(request.url!.path) }
            let response = HTTPStubsResponse(data: good, statusCode: 200, headers: ["Content-Type": "image/jpeg"])
            response.requestTime = 0.5
            return response
        }
        let database = try AppDatabase(DatabaseQueue())
        var cache = cacheTestRecord(id: id)
        try database.saveCache(&cache)
        let service = Self.makeService(), cacheService = Self.makeCacheService(for: service), clock = TestClock()
        let store = TestStore(initialState: failedCacheState(id: id)) { CacheFeature() } withDependencies: {
            $0.appDatabase = database
            $0.lanraragiService = service
            $0.cacheDownloadService = cacheService
            $0.continuousClock = clock
        }
        store.timeout = .seconds(5)
        store.exhaustivity = .off
        let task = await store.send(.retryCache(id)) {
            $0.downloads[id]?.phase = .retrying
        }
        await store.send(.retryCache(id))
        allowFiles.signal()
        await store.receive(.retryCacheFinished(id)) { $0.downloads[id]?.phase = .downloading }
        try await waitForCacheDownloads(cacheService, archiveId: id)
        await receiveCompletionAfterDownloads(store, clock: clock, archiveId: id) {
            $0.downloads.removeValue(forKey: id)
        }
        await task.finish()
        XCTAssertEqual(requests.withLock { $0 }, ["/cache-feature/2"])
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("1.jpg")), good)
        XCTAssertEqual(try database.readCache(id)?.cached, true)
        XCTAssertEqual(try database.readCache(id)?.progress, 1)
        XCTAssertEqual(try database.readCache(id)?.toc, cache.toc)
    }

    @MainActor
    func testRetryExtractionFailureKeepsRetryAvailable() async throws {
        let id = "cacheExtractionFailure"
        stub(condition: isHost("localhost") && isPath("/api/archives/\(id)/files")) { @Sendable _ in
            HTTPStubsResponse(error: URLError(.notConnectedToInternet))
        }
        let recorder = NotificationBannerRecorder()
        let store = TestStore(initialState: failedCacheState(id: id)) { CacheFeature() } withDependencies: {
            $0.lanraragiService = Self.makeService()
            $0.notificationBanner = recorder.client
        }
        store.timeout = .seconds(5)
        store.exhaustivity = .off
        await store.send(.retryCache(id))
        await store.receive(\.retryCacheFailed)
        await store.finish()
        XCTAssertEqual(store.state.downloads[id], CacheFeature.DownloadState(current: 1, total: 2, phase: .failed))
        XCTAssertFalse(recorder.errorMessages.isEmpty)
    }

    @MainActor
    func testRelaunchRecognizesIncompleteCacheWithoutActiveDownloads() async throws {
        let id = "cacheRelaunch-" + UUID().uuidString
        let folder = PageStorage.cachePath!.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let good = cacheTestImageData()
        try good.write(to: folder.appendingPathComponent("1.jpg"))
        try Data("error".utf8).write(to: folder.appendingPathComponent("2.jpg"))
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        stub(condition: isHost("localhost") && isPath("/api/archives/\(id)/files") && isMethodGET()) { @Sendable _ in
            HTTPStubsResponse(jsonObject: ["pages": ["./cache-relaunch/1", "./cache-relaunch/2"]],
                              statusCode: 200, headers: ["Content-Type": "application/json"])
        }
        stub(condition: isHost("localhost") && pathStartsWith("/cache-relaunch/")) { @Sendable request in
            requests.withLock { $0.append(request.url!.path) }
            return HTTPStubsResponse(data: good, statusCode: 200, headers: ["Content-Type": "image/jpeg"])
        }
        let database = try AppDatabase(DatabaseQueue())
        var cache = cacheTestRecord(id: id)
        try database.saveCache(&cache)
        let service = Self.makeService(), cacheService = Self.makeCacheService(for: service), clock = TestClock()
        let store = TestStore(initialState: CacheFeature.State()) { CacheFeature() } withDependencies: {
            $0.appDatabase = database; $0.lanraragiService = service
            $0.cacheDownloadService = cacheService; $0.continuousClock = clock
        }
        store.timeout = .seconds(5); store.exhaustivity = .off
        let task = await store.send(.load)
        await store.receive(.updateProgressInDownloading(id, 1))
        await store.receive(.cacheDownloadFailed(id))
        await task.finish()
        XCTAssertEqual(store.state.downloads[id], CacheFeature.DownloadState(current: 1, total: 2, phase: .failed))
        XCTAssertEqual(try database.readCache(id)?.cached, false)

        let retryTask = await store.send(.retryCache(id))
        await store.receive(.retryCacheFinished(id))
        try await waitForCacheDownloads(cacheService, archiveId: id)
        await receiveCompletionAfterDownloads(store, clock: clock, archiveId: id)
        await retryTask.finish()
        XCTAssertEqual(requests.withLock { $0 }, ["/cache-relaunch/2"])
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("1.jpg")), good)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("2.jpg")), good)
        XCTAssertTrue(store.state.downloads.isEmpty)
        XCTAssertEqual(try database.readCache(id)?.cached, true)
    }

    func testTankoubonCachingUsesGlobalPageNumbersForUnderlyingArchives() async throws {
        let id = "TANK_cacheTest-" + UUID().uuidString
        let folder = PageStorage.cachePath!.appendingPathComponent(id)
        defer { try? FileManager.default.removeItem(at: folder) }
        let good = cacheTestImageData()
        stub(condition: isHost("localhost") && pathStartsWith("/cache-tank/")) { @Sendable request in
            let expected = request.url!.lastPathComponent == "a" ? "1" : "2"
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Archive-Id"), id)
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Page-Number"), expected)
            return HTTPStubsResponse(data: good, statusCode: 200, headers: ["Content-Type": "image/jpeg"])
        }
        let cacheService = Self.makeCacheService()
        try await cacheService.cachePages(archiveId: id, pages: [
            ReaderExtractedPage(archiveId: "a", path: "/cache-tank/a", archivePageNumber: 1),
            ReaderExtractedPage(archiveId: "b", path: "/cache-tank/b", archivePageNumber: 1)
        ])
        try await waitForCacheDownloads(cacheService, archiveId: id)
        XCTAssertEqual(ImageService.shared.validStoredPageNumbers(folderUrl: folder, totalPages: 2), [1, 2])
    }

    @MainActor
    func testNormalReaderDownloadKeepsImageAndRendersItInPageCell() async throws {
        UserDefaults.standard.set(false, forKey: SettingsKey.translationEnabled)
        defer { UserDefaults.standard.removeObject(forKey: SettingsKey.translationEnabled) }
        let good = cacheTestImageData()
        stub(condition: isHost("localhost") && isPath("/normal-reader-page")) { @Sendable _ in
            HTTPStubsResponse(data: good, statusCode: 200, headers: ["Content-Type": "image/jpeg"])
        }
        let state = PageFeature.State(archiveId: UUID().uuidString, pageId: "/normal-reader-page", pageNumber: 1)
        let folder = try XCTUnwrap(state.folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = Store(initialState: state) { PageFeature() } withDependencies: {
            $0.lanraragiService = Self.makeService()
        }
        let cell = UIPageCell(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        cell.configure(with: store, fitPageWidth: false, showsStamps: false,
                       onCreateStamp: { _ in }, onEditStamp: { _ in })
        await store.send(.load(true)).finish()
        XCTAssertEqual(store.pageMode, .normal)
        let stored = try XCTUnwrap(ImageService.shared.storedImagePath(folderUrl: folder, pageNumber: "1"))
        guard case let .loaded(loadedURL, false) = store.loadState else {
            return XCTFail("Expected loaded state, got \(store.loadState)")
        }
        XCTAssertEqual(loadedURL?.standardizedFileURL, stored.standardizedFileURL)
        XCTAssertEqual(try Data(contentsOf: stored), good)
        let renderedImage = await waitForRenderedImage(in: cell)
        let expectedImage = try XCTUnwrap(UIImage(data: good)?.cgImage)
        XCTAssertEqual(renderedImage?.isSymbolImage, false)
        XCTAssertEqual(renderedImage?.cgImage?.width, expectedImage.width)
        XCTAssertEqual(renderedImage?.cgImage?.height, expectedImage.height)
    }

    @MainActor
    func testPageFeatureReportsInvalidDownloadedImageAsAnError() async throws {
        UserDefaults.standard.set(false, forKey: SettingsKey.translationEnabled)
        defer { UserDefaults.standard.removeObject(forKey: SettingsKey.translationEnabled) }
        stub(condition: isHost("localhost") && isPath("/cache-invalid-reader-page")) { @Sendable _ in
            HTTPStubsResponse(data: Data("not an image".utf8), statusCode: 200,
                              headers: ["Content-Type": "image/jpeg"])
        }
        let state = PageFeature.State(archiveId: UUID().uuidString,
                                      pageId: "/cache-invalid-reader-page", pageNumber: 1)
        defer { if let folder = state.folder { try? FileManager.default.removeItem(at: folder) } }
        let store = TestStore(initialState: state) { PageFeature() } withDependencies: {
            $0.lanraragiService = Self.makeService()
        }
        store.timeout = .seconds(5)
        store.exhaustivity = .off
        let task = await store.send(.load(true))
        await store.receive(.setError(String(localized: "archive.page.store.failed")))
        await task.finish()
        guard case let .failed(message) = store.state.loadState else {
            return XCTFail("Expected failed state, got \(store.state.loadState)")
        }
        XCTAssertFalse(message.isEmpty)
        XCTAssertEqual(store.state.pageMode, .normal)
        XCTAssertNil(ImageService.shared.storedImagePath(folderUrl: state.folder, pageNumber: "1"))
    }

    @MainActor
    func testCachedCoversSurviveDatabaseClearAndStayOffline() async throws {
        let cover = cacheTestImageData()
        stub(condition: isHost("localhost")) { @Sendable _ in
            XCTFail("Cached covers must not request the server")
            return HTTPStubsResponse(error: URLError(.notConnectedToInternet))
        }
        for id in ["cached-cover", "TANK_cached-cover"] {
            let database = try AppDatabase(DatabaseQueue())
            var cache = ArchiveCache(
                id: id, title: "Archive", tags: "", thumbnail: cover,
                cached: true, totalPages: 1, toc: nil, lastUpdate: Date()
            )
            try database.saveCache(&cache)
            var thumbnail = ArchiveThumbnail(id: id, thumbnail: cover, lastUpdate: Date())
            try database.saveArchiveThumbnail(&thumbnail)
            let state = GridFeature.State(archive: Shared(value: cache.toArchiveItem()), cached: true)
            let service = Self.makeService()
            let gridStore = Store(initialState: state) { GridFeature() } withDependencies: {
                $0.appDatabase = database
                $0.lanraragiService = service
            }
            let renderedCover = try XCTUnwrap(renderCachedCover(gridStore, database: database))
            let emptyDatabase = try AppDatabase(DatabaseQueue())
            let missingCover = try XCTUnwrap(renderCachedCover(gridStore, database: emptyDatabase))
            XCTAssertNotEqual(renderedCover, missingCover)
            try database.clearDatabase()
            XCTAssertNil(try database.readArchiveThumbnail(id))
            XCTAssertEqual(try database.readCache(id)?.thumbnail, cover)
            XCTAssertEqual(renderCachedCover(gridStore, database: database), renderedCover)

            let store = TestStore(initialState: state) { GridFeature() } withDependencies: {
                $0.appDatabase = database
                $0.lanraragiService = service
            }
            store.timeout = .seconds(5)
            for force in [false, true] {
                await store.send(.load(force))
                await store.finish()
            }
        }
    }

    func testUnusedTablesAreClearedOnceByMigrationInsteadOfEveryLaunch() throws {
        let queue = try DatabaseQueue()
        _ = try AppDatabase(queue)
        let unusedTables = ["archive", "archiveImage", "category", "history"]
        try queue.write { database in
            try database.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'clearUnusedTables'")
            for table in unusedTables {
                try database.execute(sql: "INSERT INTO \(table) (id) VALUES ('old')")
            }
        }

        _ = try AppDatabase(queue)
        for table in unusedTables {
            XCTAssertEqual(try queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM \(table)") }, 0)
        }

        try queue.write { try $0.execute(sql: "INSERT INTO archiveImage (id) VALUES ('new')") }
        _ = try AppDatabase(queue)
        XCTAssertEqual(try queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM archiveImage") }, 1)
    }

    @MainActor
    func testReaderCacheActionDownloadsSplitSourcePageOnce() async throws {
        let id = "cacheReader-" + UUID().uuidString
        let folder = PageStorage.cachePath!.appendingPathComponent(id)
        defer { try? FileManager.default.removeItem(at: folder) }
        let good = cacheTestImageData()
        let requests = OSAllocatedUnfairLock(initialState: [Int]())
        stub(condition: isHost("localhost") && pathStartsWith("/cache-reader/")) { @Sendable request in
            requests.withLock { $0.append(Int(request.value(forHTTPHeaderField: "X-Page-Number")!)!) }
            return HTTPStubsResponse(data: good, statusCode: 200, headers: ["Content-Type": "image/jpeg"])
        }
        let archive = ArchiveItem(id: id, name: "Archive", extension: "cbz", tags: "", isNew: false,
                                  progress: 1, pagecount: 2, dateAdded: nil)
        var state = ArchiveReaderFeature.State(currentArchiveId: id, allArchives: [Shared(value: archive)])
        state.pages = [
            PageFeature.State(archiveId: id, pageId: "/cache-reader/1", pageNumber: 1, pageMode: .left),
            PageFeature.State(archiveId: id, pageId: "/cache-reader/1", pageNumber: 1, pageMode: .right),
            PageFeature.State(archiveId: id, pageId: "/cache-reader/2", pageNumber: 2)
        ]
        let database = try AppDatabase(DatabaseQueue())
        var thumbnail = ArchiveThumbnail(id: id, thumbnail: good, lastUpdate: Date())
        try database.saveArchiveThumbnail(&thumbnail)
        let cacheService = Self.makeCacheService()
        let store = TestStore(initialState: state) { ArchiveReaderFeature() } withDependencies: {
            $0.appDatabase = database
            $0.cacheDownloadService = cacheService
        }
        store.timeout = .seconds(5)
        store.exhaustivity = .off
        await store.send(.downloadPages)
        await store.receive(.finishDownloadPages)
        await store.finish()
        try await waitForCacheDownloads(cacheService, archiveId: id)
        XCTAssertEqual(requests.withLock { $0.sorted() }, [1, 2])
        XCTAssertEqual(try database.readCache(id)?.totalPages, 2)
        XCTAssertEqual(try database.readCache(id)?.thumbnail, good)
        try database.clearDatabase()
        XCTAssertEqual(try database.readCache(id)?.thumbnail, good)
        XCTAssertEqual(ImageService.shared.validStoredPageNumbers(folderUrl: folder, totalPages: 2), [1, 2])
    }

    func testBackgroundCacheRejectsErrorResponsesAndInvalidImages() async throws {
        let cacheService = Self.makeCacheService()
        let id = "cacheReject-" + UUID().uuidString
        let folder = PageStorage.cachePath!.appendingPathComponent(id)
        defer { try? FileManager.default.removeItem(at: folder) }
        let responses = [(401, Data("Unauthorized".utf8)), (404, cacheTestImageData()),
                         (200, Data("<html>Error</html>".utf8))]
        for (index, response) in responses.enumerated() {
            stub(condition: isHost("localhost") && isPath("/cache-reject/\(index)")) { @Sendable request in
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer YXBpS2V5")
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Archive-Id"), id)
                return HTTPStubsResponse(data: response.1, statusCode: Int32(response.0), headers: nil)
            }
        }
        try await cacheService.cachePages(archiveId: id, pages: responses.indices.map {
            ReaderExtractedPage(archiveId: id, path: "/cache-reject/\($0)", archivePageNumber: $0 + 1)
        })
        try await waitForCacheDownloads(cacheService, archiveId: id)
        XCTAssertEqual(ImageService.shared.validStoredPageNumbers(folderUrl: folder, totalPages: 3), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testCacheRetryKeepsValidPagesAndDoesNotDuplicateActiveRequests() async throws {
        let cacheService = Self.makeCacheService()
        let id = "cacheRetry-" + UUID().uuidString
        let folder = PageStorage.cachePath!.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let good = cacheTestImageData()
        try good.write(to: folder.appendingPathComponent("1.jpg"))
        try Data("invalid".utf8).write(to: folder.appendingPathComponent("2.img"))
        let requests = OSAllocatedUnfairLock(initialState: [Int]())
        stub(condition: isHost("localhost") && pathStartsWith("/cache-retry/")) { @Sendable request in
            let page = Int(request.url!.lastPathComponent)!
            requests.withLock { $0.append(page) }
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Page-Number"), String(page))
            let response = HTTPStubsResponse(data: good, statusCode: 200, headers: ["Content-Type": "image/jpeg"])
            response.requestTime = 0.5
            return response
        }
        let pages = (1...2).map {
            ReaderExtractedPage(archiveId: id, path: "/cache-retry/\($0)", archivePageNumber: $0)
        }
        async let first: Void = cacheService.cachePages(archiveId: id, pages: pages)
        async let second: Void = cacheService.cachePages(archiveId: id, pages: pages)
        _ = try await (first, second)
        try await cacheService.cachePages(archiveId: id, pages: pages)
        try await waitForCacheDownloads(cacheService, archiveId: id)
        XCTAssertEqual(requests.withLock { $0 }, [2])
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("1.jpg")), good)
        XCTAssertEqual(ImageService.shared.validStoredPageNumbers(folderUrl: folder, totalPages: 2), [1, 2])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("2.img").path))
    }

    func testCachingAgainAfterRemovalStoresPages() async throws {
        let cacheService = Self.makeCacheService()
        let id = "cacheRecache-" + UUID().uuidString
        let folder = PageStorage.cachePath!.appendingPathComponent(id)
        defer { try? FileManager.default.removeItem(at: folder) }
        stubSlowCachePages(pathPrefix: "/cache-recache/")
        let pages = cacheTestPages(id: id, pathPrefix: "/cache-recache/")
        try await cacheService.cachePages(archiveId: id, pages: pages)
        await cacheService.removeCachedPages(archiveId: id)
        try await waitForCacheDownloads(cacheService, archiveId: id)

        try await cacheService.cachePages(archiveId: id, pages: pages)
        try await waitForCacheDownloads(cacheService, archiveId: id)

        XCTAssertEqual(ImageService.shared.validStoredPageNumbers(folderUrl: folder, totalPages: 3), [1, 2, 3])
    }

    @MainActor
    func testRemovingCacheFromListCancelsInFlightDownloads() async throws {
        let id = "cacheFeatureRemove-" + UUID().uuidString
        let folder = PageStorage.cachePath!.appendingPathComponent(id)
        defer { try? FileManager.default.removeItem(at: folder) }
        stubSlowCachePages(pathPrefix: "/cache-feature-remove/", requestTime: 1.5)
        let database = try AppDatabase(DatabaseQueue())
        var cache = cacheTestRecord(id: id)
        try database.saveCache(&cache)
        let cacheService = Self.makeCacheService()
        try await cacheService.cachePages(
            archiveId: id, pages: cacheTestPages(id: id, pathPrefix: "/cache-feature-remove/")
        )
        var initialState = CacheFeature.State()
        initialState.downloads[id] = CacheFeature.DownloadState(current: 0, total: 3)
        let store = TestStore(initialState: initialState) { CacheFeature() } withDependencies: {
            $0.appDatabase = database
            $0.cacheDownloadService = cacheService
            $0.continuousClock = TestClock()
        }
        store.timeout = .seconds(5)
        store.exhaustivity = .off

        await store.send(.removeCache(id))
        await store.receive(.removeCacheSucceeded(id)) { $0.downloads.removeValue(forKey: id) }
        await store.finish()
        try await waitForCacheDownloads(cacheService, archiveId: id)
        try await Task.sleep(for: .milliseconds(500))

        XCTAssertNil(try database.readCache(id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testBackgroundCacheTransportFailureLeavesNoPageOrActiveDownload() async throws {
        let cacheService = Self.makeCacheService()
        let id = "cacheTransport-" + UUID().uuidString
        stub(condition: isHost("localhost") && isPath("/cache-transport")) { @Sendable _ in
            HTTPStubsResponse(error: URLError(.notConnectedToInternet))
        }
        try await cacheService.cachePages(archiveId: id, pages: [
            ReaderExtractedPage(archiveId: id, path: "/cache-transport", archivePageNumber: 1)
        ])
        try await waitForCacheDownloads(cacheService, archiveId: id)
        XCTAssertNil(ImageService.shared.storedImagePath(
            folderUrl: PageStorage.cachePath?.appendingPathComponent(id), pageNumber: "1"
        ))
    }
}

extension CacheDownloadTests {
    func testCacheDownloadReadsUpdatedConnectionFromProvider() async throws {
        let id = "cacheConnection-" + UUID().uuidString
        let folder = PageStorage.cachePath!.appendingPathComponent(id)
        defer { try? FileManager.default.removeItem(at: folder) }
        let connection = OSAllocatedUnfairLock(
            initialState: ServerConnection(url: "https://first.example", apiKey: "oldKey")
        )
        let good = cacheTestImageData()
        stub(condition: isHost("second.example")
                && isPath("/conn-page/1")
                && hasHeaderNamed("Authorization", value: "Bearer bmV3S2V5")) { @Sendable _ in
            HTTPStubsResponse(data: good, statusCode: 200, headers: ["Content-Type": "image/jpeg"])
        }
        let cacheService = CacheDownloadService(
            connectionProvider: { connection.withLock { $0 } },
            sessionConfiguration: .ephemeral
        )
        connection.withLock { $0 = ServerConnection(url: "https://second.example", apiKey: "newKey") }
        try await cacheService.cachePages(archiveId: id, pages: [
            ReaderExtractedPage(archiveId: id, path: "/conn-page/1", archivePageNumber: 1)
        ])
        try await waitForCacheDownloads(cacheService, archiveId: id)
        XCTAssertEqual(ImageService.shared.validStoredPageNumbers(folderUrl: folder, totalPages: 1), [1])
    }

    func testRemovingCacheWhileResolvingConnectionSkipsEnqueuingDownloads() async throws {
        let id = "cacheRemoveRace-" + UUID().uuidString
        let (enteredStream, enteredContinuation) = AsyncStream<Void>.makeStream()
        let providerContinuation = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
        let requests = OSAllocatedUnfairLock(initialState: 0)
        stub(condition: isHost("localhost") && pathStartsWith("/race-page/")) { @Sendable _ in
            requests.withLock { $0 += 1 }
            return HTTPStubsResponse(data: Data(), statusCode: 200, headers: nil)
        }
        let connection = testConnection
        let cacheService = CacheDownloadService(
            connectionProvider: {
                await withCheckedContinuation { continuation in
                    providerContinuation.withLock { $0 = continuation }
                    enteredContinuation.yield()
                }
                return connection
            },
            sessionConfiguration: .ephemeral
        )
        let caching = Task {
            try await cacheService.cachePages(archiveId: id, pages: [
                ReaderExtractedPage(archiveId: id, path: "/race-page/1", archivePageNumber: 1)
            ])
        }
        for await _ in enteredStream { break }
        await cacheService.removeCachedPages(archiveId: id)
        let resumed = providerContinuation.withLock { value in
            let current = value
            value = nil
            return current
        }
        resumed?.resume()
        try await caching.value
        XCTAssertEqual(requests.withLock { $0 }, 0)
        let activeIDs = await cacheService.activeCacheDownloadIDs()
        XCTAssertFalse(activeIDs.contains(id))
    }

    @MainActor
    func testReloadWhileRetryingAndFailedIsolatesPollingRemovalAndReaderEligibility() async throws {
        let readyID = "ready-" + UUID().uuidString, retryingID = "retrying-" + UUID().uuidString
        let failedID = "failed-" + UUID().uuidString
        let fixture = try ReloadFixture(readyID: readyID, retryingID: retryingID, failedID: failedID)
        defer { fixture.cleanUp() }
        let service = Self.makeService(), cacheService = Self.makeCacheService(for: service), clock = TestClock()
        let store = TestStore(initialState: CacheFeature.State()) { CacheFeature() } withDependencies: {
            $0.appDatabase = fixture.database; $0.lanraragiService = service
            $0.cacheDownloadService = cacheService; $0.continuousClock = clock
        }
        store.timeout = .seconds(5); store.exhaustivity = .off

        await store.send(.load).finish()
        await store.skipReceivedActions()
        XCTAssertEqual(store.state.downloads[retryingID], .init(current: 1, total: 2, phase: .failed))
        XCTAssertEqual(store.state.downloads[failedID], .init(current: 1, total: 2, phase: .failed))
        XCTAssertTrue(store.state.pollableDownloads.isEmpty)

        let retryTask = await store.send(.retryCache(retryingID))
        let reloadTask = await store.send(.load)
        XCTAssertEqual(store.state.downloads[retryingID], .init(current: 1, total: 2, phase: .retrying))
        XCTAssertEqual(store.state.downloads[failedID], .init(current: 0, total: 2, phase: .downloading))
        XCTAssertEqual(Array(store.state.pollableDownloads.keys), [failedID])
        await store.receive(.updateProgressInDownloading(failedID, 1))
        await store.receive(.cacheDownloadFailed(failedID))
        await reloadTask.finish()
        XCTAssertEqual(store.state.downloads[failedID], .init(current: 1, total: 2, phase: .failed))

        await store.send(.cacheDownloadFailed(retryingID))
        XCTAssertEqual(store.state.downloads[retryingID]?.phase, .retrying)
        XCTAssertEqual(readerArchiveIDs(from: store.state, openArchiveId: readyID), [readyID])

        await store.send(.removeCache(failedID))
        await store.receive(.removeCacheSucceeded(failedID))
        XCTAssertNil(store.state.archives[id: failedID])
        XCTAssertNil(store.state.downloads[failedID])
        XCTAssertNil(try fixture.database.readCache(failedID))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.folders[1].path))
        XCTAssertEqual(store.state.downloads[retryingID]?.phase, .retrying)

        fixture.allowFiles.signal()
        await store.receive(.retryCacheFinished(retryingID))
        XCTAssertEqual(Array(store.state.pollableDownloads.keys), [retryingID])
        try await waitForCacheDownloads(cacheService, archiveId: retryingID)
        await receiveCompletionAfterDownloads(store, clock: clock, archiveId: retryingID)
        await retryTask.finish()
        XCTAssertTrue(store.state.downloads.isEmpty)
        XCTAssertEqual(try fixture.database.readCache(retryingID)?.cached, true)
        XCTAssertEqual(Set(readerArchiveIDs(from: store.state, openArchiveId: readyID)), [readyID, retryingID])
    }

    @MainActor
    func testReloadCancelsStaleRetryWhenArchiveBecomesCached() async throws {
        let id = "cacheReloadCompleted-" + UUID().uuidString
        let allowFiles = stubRetryExtraction(
            archiveID: id, pathPrefix: "/cache-reload-complete/", imageData: cacheTestImageData()
        )
        defer { allowFiles.signal() }
        let database = try AppDatabase(DatabaseQueue())
        var cache = cacheTestRecord(id: id)
        try database.saveCache(&cache)
        let recorder = NotificationBannerRecorder()
        let service = Self.makeService(), cacheService = Self.makeCacheService(for: service), clock = TestClock()
        let store = TestStore(initialState: failedCacheState(id: id)) { CacheFeature() } withDependencies: {
            $0.appDatabase = database; $0.lanraragiService = service
            $0.cacheDownloadService = cacheService; $0.continuousClock = clock
            $0.notificationBanner = recorder.client
        }
        store.timeout = .seconds(5); store.exhaustivity = .off

        let retryTask = await store.send(.retryCache(id))
        XCTAssertEqual(store.state.downloads[id]?.phase, .retrying)
        _ = try database.updateCached(id)
        await store.send(.load).finish()
        XCTAssertTrue(store.state.downloads.isEmpty)

        allowFiles.signal()
        await retryTask.finish()
        XCTAssertTrue(store.state.downloads.isEmpty)
        XCTAssertTrue(recorder.errorMessages.isEmpty)
        XCTAssertEqual(try database.readCache(id)?.cached, true)
    }

    @MainActor
    func testRetryWithCorruptPageWaitsForActiveDownloadAndStaysFailedOnError() async throws {
        let id = "cacheRetryCorrupt-" + UUID().uuidString
        let folder = PageStorage.cachePath!.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try cacheTestImageData().write(to: folder.appendingPathComponent("1.jpg"))
        try Data("error".utf8).write(to: folder.appendingPathComponent("2.img"))
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        let allowPage2 = DispatchSemaphore(value: 0)
        defer { allowPage2.signal() }
        let (startedStream, startedContinuation) = AsyncStream<Void>.makeStream()
        stub(condition: isHost("localhost") && isPath("/api/archives/\(id)/files") && isMethodGET()) { @Sendable _ in
            HTTPStubsResponse(jsonObject: ["pages": ["./cache-retry-corrupt/1", "./cache-retry-corrupt/2"]],
                              statusCode: 200, headers: ["Content-Type": "application/json"])
        }
        stub(condition: isHost("localhost") && pathStartsWith("/cache-retry-corrupt/")) { @Sendable request in
            requests.withLock { $0.append(request.url!.path) }
            startedContinuation.yield()
            _ = allowPage2.wait(timeout: .now() + 5)
            return HTTPStubsResponse(data: Data(), statusCode: 500, headers: nil)
        }
        let database = try AppDatabase(DatabaseQueue())
        var cache = cacheTestRecord(id: id)
        try database.saveCache(&cache)
        let service = Self.makeService(), cacheService = Self.makeCacheService(for: service), clock = TestClock()
        let store = TestStore(initialState: failedCacheState(id: id)) { CacheFeature() } withDependencies: {
            $0.appDatabase = database; $0.lanraragiService = service
            $0.cacheDownloadService = cacheService; $0.continuousClock = clock
        }
        store.timeout = .seconds(5)
        let retryTask = await store.send(.retryCache(id)) { $0.downloads[id]?.phase = .retrying }
        await store.receive(.retryCacheFinished(id)) { $0.downloads[id]?.phase = .downloading }
        for await _ in startedStream { break }
        try await Task.sleep(for: .milliseconds(50))
        await clock.advance(by: .seconds(2))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(store.state.downloads[id], CacheFeature.DownloadState(current: 1, total: 2, phase: .downloading))
        XCTAssertEqual(try database.readCache(id)?.cached, false)
        allowPage2.signal()
        try await waitForCacheDownloads(cacheService, archiveId: id)
        await receiveActionAfterDownloads(store, clock: clock, action: .cacheDownloadFailed(id)) {
            $0.downloads[id]?.phase = .failed
        }
        await retryTask.finish()
        XCTAssertEqual(requests.withLock { $0 }, ["/cache-retry-corrupt/2"])
        XCTAssertEqual(store.state.downloads[id], CacheFeature.DownloadState(current: 1, total: 2, phase: .failed))
        XCTAssertEqual(try database.readCache(id)?.cached, false)
    }
}

extension CacheDownloadTests {
    @MainActor
    func testCacheFeatureRemoveFailsOnMissingRowPreservingFilesAndDownload() async throws {
        let fixture = try CacheDeletionFixture(prefix: "cacheDelListMissing", saveRecord: false)
        defer { fixture.cleanUp() }
        try await fixture.startBlockedDownload(pathPrefix: "/cache-del-list-missing/")
        let store = makeCacheDeleteStore(fixture: fixture)
        let recorder = NotificationBannerRecorder()
        store.dependencies.notificationBanner = recorder.client

        await store.send(.removeCache(fixture.id))
        await store.receive(.removeCacheFailed(fixture.id))
        await store.finish()

        XCTAssertNotNil(store.state.archives[id: fixture.id])
        XCTAssertEqual(store.state.selected, [fixture.id])
        XCTAssertNotNil(store.state.downloads[fixture.id])
        XCTAssertEqual(recorder.errorMessages, [String(localized: "archive.cache.remove.failed")])
        try await fixture.verifyPreservedAfterFailure()
    }

    @MainActor
    func testCacheFeatureRemoveFailsOnDatabaseErrorPreservingFilesAndDownload() async throws {
        let fixture = try CacheDeletionFixture(prefix: "cacheDelListThrow")
        defer { fixture.cleanUp() }
        try fixture.blockDatabaseDeletion()
        try await fixture.startBlockedDownload(pathPrefix: "/cache-del-list-throw/")
        let store = makeCacheDeleteStore(fixture: fixture)
        let recorder = NotificationBannerRecorder()
        store.dependencies.notificationBanner = recorder.client

        await store.send(.removeCache(fixture.id))
        await store.receive(.removeCacheFailed(fixture.id))
        await store.finish()

        XCTAssertNotNil(store.state.archives[id: fixture.id])
        XCTAssertEqual(store.state.selected, [fixture.id])
        XCTAssertNotNil(store.state.downloads[fixture.id])
        XCTAssertNotNil(try fixture.database.readCache(fixture.id))
        XCTAssertFalse(recorder.errorMessages.isEmpty)
        try await fixture.verifyPreservedAfterFailure()
    }

    @MainActor
    func testCacheFeatureRemoveSuccessCancelsActiveDownloadWithoutRecreation() async throws {
        let fixture = try CacheDeletionFixture(prefix: "cacheDelListOK")
        defer { fixture.cleanUp() }
        try await fixture.startBlockedDownload(pathPrefix: "/cache-del-list-ok/")
        let store = makeCacheDeleteStore(fixture: fixture)

        await store.send(.removeCache(fixture.id))
        await store.receive(.removeCacheSucceeded(fixture.id)) {
            $0.archives.remove(id: fixture.id)
            $0.selected.remove(fixture.id)
            $0.downloads.removeValue(forKey: fixture.id)
        }
        await store.finish()

        try await fixture.verifyRemovedWithoutRecreation()
    }

    @MainActor
    func testReaderRemoveCacheFailsOnMissingRowPreservingFilesAndDownload() async throws {
        let fixture = try CacheDeletionFixture(prefix: "cacheDelReaderMissing", saveRecord: false)
        defer { fixture.cleanUp() }
        try await fixture.startBlockedDownload(pathPrefix: "/cache-del-reader-missing/")
        let recorder = NotificationBannerRecorder()
        let store = makeReaderDeleteStore(fixture: fixture, recorder: recorder)

        await store.send(.removeCache)
        await store.send(.alert(.presented(.confirmDelete)))
        await store.receive(\.toggleControlUi)
        await store.finish()

        XCTAssertEqual(recorder.errorMessages, [String(localized: "archive.cache.remove.failed")])
        try await fixture.verifyPreservedAfterFailure()
    }

    @MainActor
    func testReaderRemoveCacheFailsOnDatabaseErrorPreservingFilesAndDownload() async throws {
        let fixture = try CacheDeletionFixture(prefix: "cacheDelReaderThrow")
        defer { fixture.cleanUp() }
        try fixture.blockDatabaseDeletion()
        try await fixture.startBlockedDownload(pathPrefix: "/cache-del-reader-throw/")
        let recorder = NotificationBannerRecorder()
        let store = makeReaderDeleteStore(fixture: fixture, recorder: recorder)

        await store.send(.removeCache)
        await store.send(.alert(.presented(.confirmDelete)))
        await store.receive(\.toggleControlUi)
        await store.finish()

        XCTAssertNotNil(try fixture.database.readCache(fixture.id))
        XCTAssertFalse(recorder.errorMessages.isEmpty)
        try await fixture.verifyPreservedAfterFailure()
    }

    @MainActor
    func testReaderRemoveCacheSuccessCancelsActiveDownloadWithoutRecreation() async throws {
        let fixture = try CacheDeletionFixture(prefix: "cacheDelReaderOK")
        defer { fixture.cleanUp() }
        try await fixture.startBlockedDownload(pathPrefix: "/cache-del-reader-ok/")
        let recorder = NotificationBannerRecorder()
        let store = makeReaderDeleteStore(fixture: fixture, recorder: recorder)

        await store.send(.removeCache)
        await store.send(.alert(.presented(.confirmDelete)))
        await store.receive(\.removeCacheSuccess)
        await store.finish()

        try await fixture.verifyRemovedWithoutRecreation()
    }

    @MainActor
    func testDetailsRemoveCacheFailsOnMissingRowPreservingFilesAndDownload() async throws {
        let fixture = try CacheDeletionFixture(prefix: "cacheDelDetailsMissing", saveRecord: false)
        defer { fixture.cleanUp() }
        try await fixture.startBlockedDownload(pathPrefix: "/cache-del-details-missing/")
        let recorder = NotificationBannerRecorder()
        let store = makeDetailsDeleteStore(fixture: fixture, recorder: recorder)

        await store.send(.confirmDelete) { $0.loading = true }
        await store.receive(.deleteFailed) { $0.loading = false }
        await store.finish()

        XCTAssertEqual(recorder.errorMessages, [String(localized: "archive.cache.remove.failed")])
        try await fixture.verifyPreservedAfterFailure()
    }

    @MainActor
    func testDetailsRemoveCacheFailsOnDatabaseErrorPreservingFilesAndDownload() async throws {
        let fixture = try CacheDeletionFixture(prefix: "cacheDelDetailsThrow")
        defer { fixture.cleanUp() }
        try fixture.blockDatabaseDeletion()
        try await fixture.startBlockedDownload(pathPrefix: "/cache-del-details-throw/")
        let recorder = NotificationBannerRecorder()
        let store = makeDetailsDeleteStore(fixture: fixture, recorder: recorder)

        await store.send(.confirmDelete) { $0.loading = true }
        await store.receive(.deleteFailed) { $0.loading = false }
        await store.finish()

        XCTAssertNotNil(try fixture.database.readCache(fixture.id))
        XCTAssertFalse(recorder.errorMessages.isEmpty)
        try await fixture.verifyPreservedAfterFailure()
    }

    @MainActor
    func testDetailsRemoveCacheSuccessCancelsActiveDownloadWithoutRecreation() async throws {
        let fixture = try CacheDeletionFixture(prefix: "cacheDelDetailsOK")
        defer { fixture.cleanUp() }
        try await fixture.startBlockedDownload(pathPrefix: "/cache-del-details-ok/")
        let recorder = NotificationBannerRecorder()
        let store = makeDetailsDeleteStore(fixture: fixture, recorder: recorder)

        await store.send(.confirmDelete) { $0.loading = true }
        await store.receive(.deleteSuccess) { $0.loading = false }
        await store.finish()

        try await fixture.verifyRemovedWithoutRecreation()
    }

    @MainActor
    func testRemovingRetryingCacheAfterExistCheckCancelsRetryWithoutRecreatingFiles() async throws {
        let id = "cacheRemoveRetrying-\(UUID().uuidString)"
        let folder = PageStorage.cachePath!.appendingPathComponent(id)
        defer { try? FileManager.default.removeItem(at: folder) }
        let pageRequests = OSAllocatedUnfairLock(initialState: 0)
        stubRetryPageRequests(archiveID: id, pathPrefix: "/cache-remove-retrying/", count: pageRequests)
        let database = try AppDatabase(DatabaseQueue())
        var record = cacheTestRecord(id: id)
        try database.saveCache(&record)
        let gate = ConnectionGate(connection: testConnection)
        defer { gate.resume() }
        let cacheService = CacheDownloadService(
            connectionProvider: { await gate.wait() },
            sessionConfiguration: .ephemeral
        )
        let store = TestStore(initialState: failedCacheState(id: id)) { CacheFeature() } withDependencies: {
            $0.appDatabase = database; $0.lanraragiService = Self.makeService()
            $0.cacheDownloadService = cacheService; $0.continuousClock = TestClock()
        }
        store.timeout = .seconds(5)

        let retryTask = await store.send(.retryCache(id)) { $0.downloads[id]?.phase = .retrying }
        await gate.waitUntilEntered()
        await store.send(.removeCache(id))
        await store.receive(.removeCacheSucceeded(id)) { $0.downloads.removeValue(forKey: id) }
        gate.resume()
        await retryTask.finish()
        await store.finish()

        XCTAssertNil(try database.readCache(id))
        XCTAssertEqual(pageRequests.withLock { $0 }, 0)
        let activeIDs = await cacheService.activeCacheDownloadIDs()
        XCTAssertFalse(activeIDs.contains(id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    @MainActor
    func testFailedRemovalOfRetryingCacheRestoresFailedPhaseAndPreservesFiles() async throws {
        let fixture = try CacheDeletionFixture(prefix: "cacheRemoveRetryFail")
        defer { fixture.cleanUp() }
        try fixture.blockDatabaseDeletion()
        let allowFiles = stubRetryExtraction(
            archiveID: fixture.id, pathPrefix: "/cache-remove-retry-fail/", imageData: fixture.imageData
        )
        defer { allowFiles.signal() }
        let recorder = NotificationBannerRecorder()
        var state = failedCacheState(id: fixture.id)
        state.archives = [GridFeature.State(archive: Shared(value: cacheTestRecord(id: fixture.id).toArchiveItem()),
                                            cached: true)]
        let store = TestStore(initialState: state) { CacheFeature() } withDependencies: {
            $0.appDatabase = fixture.database; $0.lanraragiService = Self.makeService()
            $0.cacheDownloadService = fixture.cacheService; $0.continuousClock = TestClock()
            $0.notificationBanner = recorder.client
        }
        store.timeout = .seconds(5)

        let retryTask = await store.send(.retryCache(fixture.id)) { $0.downloads[fixture.id]?.phase = .retrying }
        await store.send(.removeCache(fixture.id))
        await store.receive(.removeCacheFailed(fixture.id)) { $0.downloads[fixture.id]?.phase = .failed }
        allowFiles.signal()
        await retryTask.finish()
        await store.finish()

        XCTAssertEqual(store.state.downloads[fixture.id]?.phase, .failed)
        XCTAssertNotNil(try fixture.database.readCache(fixture.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.folder.appendingPathComponent("1.jpg").path))
        XCTAssertFalse(recorder.errorMessages.isEmpty)
    }
}

private final class ConnectionGate: @unchecked Sendable {
    private let connection: ServerConnection
    private let enteredStream: AsyncStream<Void>
    private let enteredContinuation: AsyncStream<Void>.Continuation
    private let continuation = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
    private let resumed = OSAllocatedUnfairLock(initialState: false)

    init(connection: ServerConnection) {
        self.connection = connection
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        enteredStream = stream
        enteredContinuation = continuation
    }

    func wait() async -> ServerConnection {
        if resumed.withLock({ $0 }) { return connection }
        await withCheckedContinuation { cont in
            let shouldResume = resumed.withLock { already -> Bool in
                if already { return true }
                continuation.withLock { $0 = cont }
                return false
            }
            if shouldResume {
                cont.resume()
            } else {
                enteredContinuation.yield()
            }
        }
        return connection
    }

    func waitUntilEntered() async {
        for await _ in enteredStream { break }
    }

    func resume() {
        let pending = resumed.withLock { already -> CheckedContinuation<Void, Never>? in
            already = true
            return continuation.withLock { value in
                let current = value
                value = nil
                return current
            }
        }
        pending?.resume()
        enteredContinuation.finish()
    }
}

private func stubRetryPageRequests(archiveID: String, pathPrefix: String, count: OSAllocatedUnfairLock<Int>) {
    let data = cacheTestImageData()
    stub(condition: isHost("localhost") && isPath("/api/archives/\(archiveID)/files") && isMethodGET()) { @Sendable _ in
        HTTPStubsResponse(jsonObject: ["pages": [".\(pathPrefix)1", ".\(pathPrefix)2"]],
                          statusCode: 200, headers: ["Content-Type": "application/json"])
    }
    stub(condition: isHost("localhost") && pathStartsWith(pathPrefix)) { @Sendable _ in
        count.withLock { $0 += 1 }
        return HTTPStubsResponse(data: data, statusCode: 200, headers: ["Content-Type": "image/jpeg"])
    }
}

@MainActor
private func makeCacheDeleteStore(fixture: CacheDeletionFixture) -> TestStoreOf<CacheFeature> {
    let archive = cacheTestRecord(id: fixture.id).toArchiveItem()
    var state = CacheFeature.State()
    state.archives = [GridFeature.State(archive: Shared(value: archive), cached: true)]
    state.selected = [fixture.id]
    state.downloads[fixture.id] = CacheFeature.DownloadState(current: 1, total: 2)
    let store = TestStore(initialState: state) { CacheFeature() } withDependencies: {
        $0.appDatabase = fixture.database
        $0.cacheDownloadService = fixture.cacheService
        $0.continuousClock = TestClock()
    }
    store.timeout = .seconds(5)
    return store
}

@MainActor
private func makeReaderDeleteStore(
    fixture: CacheDeletionFixture,
    recorder: NotificationBannerRecorder
) -> TestStoreOf<ArchiveReaderFeature> {
    let archive = cacheTestRecord(id: fixture.id).toArchiveItem()
    let state = withDependencies {
        $0.appDatabase = fixture.database
    } operation: {
        ArchiveReaderFeature.State(
            currentArchiveId: fixture.id,
            allArchives: [Shared(value: archive)],
            cached: true
        )
    }
    let store = TestStore(initialState: state) { ArchiveReaderFeature() } withDependencies: {
        $0.appDatabase = fixture.database
        $0.cacheDownloadService = fixture.cacheService
        $0.notificationBanner = recorder.client
    }
    store.timeout = .seconds(5)
    store.exhaustivity = .off
    return store
}

@MainActor
private func makeDetailsDeleteStore(
    fixture: CacheDeletionFixture,
    recorder: NotificationBannerRecorder
) -> TestStoreOf<ArchiveDetailsFeature> {
    let archive = cacheTestRecord(id: fixture.id).toArchiveItem()
    let state = ArchiveDetailsFeature.State(archive: Shared(value: archive), target: .cache)
    let store = TestStore(initialState: state) { ArchiveDetailsFeature() } withDependencies: {
        $0.appDatabase = fixture.database
        $0.cacheDownloadService = fixture.cacheService
        $0.notificationBanner = recorder.client
    }
    store.timeout = .seconds(5)
    return store
}

private final class CacheDeletionFixture: @unchecked Sendable {
    let id: String
    let folder: URL
    let dbQueue: DatabaseQueue
    let database: AppDatabase
    let cacheService: CacheDownloadService
    let imageData: Data
    let startedStream: AsyncStream<Void>
    private let allowDownload = DispatchSemaphore(value: 0)
    private let released = OSAllocatedUnfairLock(initialState: false)
    private let startedContinuation: AsyncStream<Void>.Continuation

    init(prefix: String, saveRecord: Bool = true) throws {
        id = "\(prefix)-\(UUID().uuidString)"
        folder = PageStorage.cachePath!.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        imageData = cacheTestImageData()
        try imageData.write(to: folder.appendingPathComponent("1.jpg"))
        dbQueue = try DatabaseQueue()
        database = try AppDatabase(dbQueue)
        if saveRecord {
            var record = cacheTestRecord(id: id)
            try database.saveCache(&record)
        }
        cacheService = CacheDownloadService(
            connectionProvider: { ServerConnection(url: TestServer.url, apiKey: TestServer.apiKey) },
            sessionConfiguration: .ephemeral
        )
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        startedStream = stream
        startedContinuation = continuation
    }

    func startBlockedDownload(pathPrefix: String) async throws {
        let data = imageData
        let semaphore = allowDownload
        let continuation = startedContinuation
        stub(condition: isHost("localhost") && pathStartsWith(pathPrefix)) { @Sendable _ in
            continuation.yield()
            _ = semaphore.wait(timeout: .now() + 5)
            return HTTPStubsResponse(data: data, statusCode: 200, headers: ["Content-Type": "image/jpeg"])
        }
        try await cacheService.cachePages(
            archiveId: id,
            pages: cacheTestPages(id: id, pathPrefix: pathPrefix, count: 2)
        )
        for await _ in startedStream { break }
    }

    func blockDatabaseDeletion() throws {
        try dbQueue.write { database in
            try database.execute(sql: """
                CREATE TRIGGER block_archive_cache_delete
                BEFORE DELETE ON archiveCache
                BEGIN
                    SELECT RAISE(ABORT, 'delete blocked');
                END
                """)
        }
    }

    func releaseDownload() {
        let shouldSignal = released.withLock { already -> Bool in
            guard !already else { return false }
            already = true
            return true
        }
        if shouldSignal {
            allowDownload.signal()
        }
    }

    func verifyPreservedAfterFailure() async throws {
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("1.jpg").path))
        let activeIDs = await cacheService.activeCacheDownloadIDs()
        XCTAssertTrue(activeIDs.contains(id))
        releaseDownload()
        try await waitForCacheDownloads(cacheService, archiveId: id)
        XCTAssertEqual(ImageService.shared.validStoredPageNumbers(folderUrl: folder, totalPages: 2), [1, 2])
    }

    func verifyRemovedWithoutRecreation() async throws {
        XCTAssertNil(try database.readCache(id))
        releaseDownload()
        try await waitForCacheDownloads(cacheService, archiveId: id)
        try await Task.sleep(for: .milliseconds(100))
        let activeIDs = await cacheService.activeCacheDownloadIDs()
        XCTAssertFalse(activeIDs.contains(id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func cleanUp() {
        startedContinuation.finish()
        releaseDownload()
        try? FileManager.default.removeItem(at: folder)
    }
}

@MainActor
private func renderCachedCover(_ store: StoreOf<GridFeature>, database: AppDatabase) -> Data? {
    withDependencies {
        $0.appDatabase = database
    } operation: {
        let size = CGSize(width: 180, height: 270)
        let controller = UIHostingController(rootView: ArchiveGridV2(store: store))
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.rootViewController = controller
        window.isHidden = false
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        return UIGraphicsImageRenderer(size: size).pngData { context in
            controller.view.layer.render(in: context.cgContext)
        }
    }
}

private func cacheTestImageData() -> Data {
    UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { context in
        UIColor.blue.setFill()
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
    }.jpegData(compressionQuality: 0.9)!
}

private func stubSlowCachePages(pathPrefix: String, requestTime: TimeInterval = 0.3) {
    let data = cacheTestImageData()
    stub(condition: isHost("localhost") && pathStartsWith(pathPrefix)) { @Sendable _ in
        let response = HTTPStubsResponse(data: data, statusCode: 200, headers: ["Content-Type": "image/jpeg"])
        response.requestTime = requestTime
        return response
    }
}

@MainActor
private func receiveCompletionAfterDownloads(
    _ store: TestStoreOf<CacheFeature>,
    clock: TestClock<Duration>,
    archiveId: String,
    assert: ((inout CacheFeature.State) -> Void)? = nil
) async {
    await receiveActionAfterDownloads(
        store,
        clock: clock,
        action: .removeItemFromDownloading(archiveId),
        assert: assert
    )
}

@MainActor
private func receiveActionAfterDownloads(
    _ store: TestStoreOf<CacheFeature>,
    clock: TestClock<Duration>,
    action: CacheFeature.Action,
    assert: ((inout CacheFeature.State) -> Void)? = nil
) async {
    let ticker = Task {
        while !Task.isCancelled {
            await clock.advance(by: .seconds(2))
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
    await store.receive(action, assert: assert)
    ticker.cancel()
    await ticker.value
}

@MainActor
private func waitForRenderedImage(in cell: UIPageCell) async -> UIImage? {
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while true {
        if let scrollView = cell.contentView.subviews.first(where: { $0 is UIScrollView }) {
            var views = scrollView.subviews
            while let view = views.popLast() {
                views.append(contentsOf: view.subviews)
                if let imageView = view as? UIImageView, !imageView.isHidden, let image = imageView.image {
                    return image
                }
            }
        }
        guard ContinuousClock.now < deadline else { return nil }
        try? await Task.sleep(for: .milliseconds(10))
    }
}

private func cacheTestPages(id: String, pathPrefix: String, count: Int = 3) -> [ReaderExtractedPage] {
    (1...count).map { ReaderExtractedPage(archiveId: id, path: "\(pathPrefix)\($0)", archivePageNumber: $0) }
}

private func waitForCacheDownloads(_ service: CacheDownloadService, archiveId: String) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while await service.activeCacheDownloadIDs().contains(archiveId) {
        guard ContinuousClock.now < deadline else {
            XCTFail("Cache download did not finish")
            return
        }
        try await Task.sleep(for: .milliseconds(20))
    }
}

private func cacheTestRecord(id: String, cached: Bool = false) -> ArchiveCache {
    ArchiveCache(id: id, title: "Archive", tags: "", thumbnail: nil, cached: cached,
                 totalPages: 2, toc: [ArchiveChapter(name: "Chapter", page: 1)], lastUpdate: Date(), progress: 1)
}

private func failedCacheState(id: String) -> CacheFeature.State {
    var state = CacheFeature.State()
    state.downloads[id] = CacheFeature.DownloadState(current: 1, total: 2, phase: .failed)
    return state
}

private struct ReloadFixture {
    let database: AppDatabase
    let folders: [URL]
    let allowFiles: DispatchSemaphore

    init(readyID: String, retryingID: String, failedID: String) throws {
        let good = cacheTestImageData()
        folders = try [retryingID, failedID].map { id -> URL in
            let folder = PageStorage.cachePath!.appendingPathComponent(id)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try good.write(to: folder.appendingPathComponent("1.jpg"))
            return folder
        }
        database = try AppDatabase(DatabaseQueue())
        for (id, cached) in [(readyID, true), (retryingID, false), (failedID, false)] {
            var record = cacheTestRecord(id: id, cached: cached)
            try database.saveCache(&record)
        }
        allowFiles = stubRetryExtraction(archiveID: retryingID, pathPrefix: "/cache-reload-retry/", imageData: good)
    }

    func cleanUp() {
        allowFiles.signal()
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
    }
}

private func stubRetryExtraction(archiveID: String, pathPrefix: String, imageData: Data) -> DispatchSemaphore {
    let allowFiles = DispatchSemaphore(value: 0)
    stub(condition: isHost("localhost") && isPath("/api/archives/\(archiveID)/files") && isMethodGET()) { @Sendable _ in
        _ = allowFiles.wait(timeout: .now() + 5)
        return HTTPStubsResponse(jsonObject: ["pages": [".\(pathPrefix)1", ".\(pathPrefix)2"]],
                                 statusCode: 200, headers: ["Content-Type": "application/json"])
    }
    stub(condition: isHost("localhost") && pathStartsWith(pathPrefix)) { @Sendable _ in
        HTTPStubsResponse(data: imageData, statusCode: 200, headers: ["Content-Type": "image/jpeg"])
    }
    return allowFiles
}

private func readerArchiveIDs(from cacheState: CacheFeature.State, openArchiveId: String) -> [String] {
    var path = StackState<ArchiveFlowPath.State>([.cache(cacheState)])
    reduceArchiveFlowPath(
        path: &path,
        action: .element(id: path.ids[0], action: .cache(.openReader(archiveId: openArchiveId, fromStart: false)))
    )
    guard let readerID = path.ids.last, case let .reader(readerState) = path[id: readerID] else { return [] }
    return Array(readerState.allArchives.ids)
}

// swiftlint:enable file_length
