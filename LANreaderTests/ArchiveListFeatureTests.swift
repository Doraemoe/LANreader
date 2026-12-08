import XCTest
import ComposableArchitecture
import GRDB
import OHHTTPStubs
import OHHTTPStubsSwift
@testable import LANreader

final class ArchiveListFeatureTests: LANreaderTestCase {

    @MainActor
    func testBatchDeleteRoutesTankoubonAndKeepsFailedSelection() async throws {
        try await configureTestServer()
        for (path, success) in [("/api/archives/archive-0", 1), ("/api/tankoubons/TANK_1", 0)] {
            stubArchiveListBatchDelete(path: path, success: success)
        }
        var state = ArchiveListFeature.State(
            filter: SearchFilter(category: nil, filter: nil), loadOnAppear: false, currentTab: .library
        )
        state.$paginateArchiveList.withLock { $0 = false }
        state.selectMode = .active
        state.selected = ["archive-0", "TANK_1"]
        state.archives = IdentifiedArray(uniqueElements: ["archive-0", "TANK_1", "unselected"].map {
            GridFeature.State(archive: Shared(value: makeArchive(id: $0, fileExtension: "zip")))
        })
        state.archivesToDisplay = state.archives
        let recorder = NotificationBannerRecorder()
        let store = TestStore(initialState: state) {
            ArchiveListFeature()
        } withDependencies: {
            $0.notificationBanner = recorder.client
        }
        store.timeout = .seconds(5)
        await store.send(.confirmDelete) {
            $0.loading = true
            $0.batchActionInProgress = true
        }
        await store.receive(.deleteFinished(["archive-0"], true)) {
            $0.batchActionInProgress = false
            $0.selected = ["TANK_1"]
            $0.archives.remove(id: "archive-0")
            $0.archivesToDisplay.remove(id: "archive-0")
            $0.$archiveItems.withLock { _ = $0.remove(id: "archive-0") }
            $0.loading = false
        }
        await store.finish()
        XCTAssertEqual(recorder.errorMessages, [String(localized: "archive.selected.delete.error")])
        XCTAssertNotNil(store.state.archives[id: "unselected"])
    }

    override func tearDownWithError() throws {
        HTTPStubs.removeAllStubs()
    }

    @MainActor
    func testSearchTabDoesNotLoadWithoutSearchFilter() async {
        let archive = ArchiveItem(
            id: "existing",
            name: "Existing",
            extension: "zip",
            tags: "",
            isNew: false,
            progress: 0,
            pagecount: 10,
            dateAdded: nil
        )
        var initialState = ArchiveListFeature.State(
            filter: SearchFilter(category: nil, filter: nil),
            loadOnAppear: false,
            currentTab: .search
        )
        initialState.archives = [GridFeature.State(archive: Shared(value: archive))]
        initialState.archivesToDisplay = initialState.archives
        initialState.total = 1

        let store = TestStore(initialState: initialState) {
            ArchiveListFeature()
        }

        await store.send(.load) {
            $0.archives = []
            $0.archivesToDisplay = []
            $0.total = 0
        }
    }

    @MainActor
    func testSearchCancellationIsIsolatedPerArchiveList() async throws {
        // In the app the library and the search tab are two lists under one store. Cancelling one
        // list's search, as clearing a query does, must not cancel the other list's load.
        try await configureTestServer()
        stub(condition: isHost("localhost") && isPath("/api/search") && isMethodGET()) { @Sendable _ in
            let response = HTTPStubsResponse(
                data: Data(#"{"data":[],"recordsFiltered":0,"recordsTotal":0}"#.utf8),
                statusCode: 200, headers: ["Content-Type": "application/json"]
            )
            response.requestTime = 0.3
            return response
        }
        let library = ArchiveListFeature.State(
            filter: SearchFilter(category: nil, filter: nil), loadOnAppear: false, currentTab: .library
        )
        library.$lastTagRefresh.withLock { $0 = Date().timeIntervalSince1970 }
        let search = SearchFeature.State(
            keyword: "artist:test",
            archiveList: ArchiveListFeature.State(
                filter: SearchFilter(category: nil, filter: "artist:test"), loadOnAppear: false, currentTab: .search
            )
        )
        let store = TestStore(initialState: TwoArchiveLists.State(library: library, search: search)) {
            TwoArchiveLists()
        }
        store.timeout = .seconds(5)
        store.exhaustivity = .off(showSkippedAssertions: false)

        await store.send(.library(.load))
        await store.send(.search(.archiveList(.load)))
        await store.send(.search(.searchCleared))

        await store.receive(\.search.archiveList.reloadFromFirstPage)
        await store.receive(\.library.populateArchives)
        await store.finish()
        XCTAssertFalse(store.state.search.archiveList.loading)
        XCTAssertFalse(store.state.library.loading)
    }

    @MainActor
    func testPageZeroResponseDefinesServerPageSize() async {
        let store = TestStore(initialState: makePaginatedArchiveListState()) {
            ArchiveListFeature()
        }

        await store.send(.populateArchives(makeArchives(count: 100), 250, false)) {
            $0.archives = expectedArchiveListGridStates(in: &$0, count: 100)
            $0.archivesToDisplay = $0.archives
            $0.serverPageSize = 100
            $0.total = 250
            $0.loading = false
        }

        XCTAssertEqual(store.state.pageCount, 3)
    }

    @MainActor
    func testShortFinalPageDoesNotShrinkServerPageSize() async {
        var initialState = makePaginatedArchiveListState()
        initialState.serverPageSize = 100
        initialState.total = 250
        initialState.currentPage = 2

        let store = TestStore(initialState: initialState) {
            ArchiveListFeature()
        }

        // The last page returns fewer records; the discovered size must survive it.
        await store.send(.populateArchives(makeArchives(count: 50), 250, false)) {
            $0.archives = expectedArchiveListGridStates(in: &$0, count: 50)
            $0.archivesToDisplay = $0.archives
            $0.loading = false
        }

        XCTAssertEqual(store.state.serverPageSize, 100)
        XCTAssertEqual(store.state.pageCount, 3)
    }

    @MainActor
    func testGoToPageIsIgnoredWhenPaginationIsInactive() async {
        // Pagination is off when the setting is off, and also for random sort, which has no stable pages.
        let disabled = ArchiveListFeature.State(
            filter: SearchFilter(category: nil, filter: nil),
            loadOnAppear: false,
            currentTab: .library
        )
        disabled.$paginateArchiveList = Shared(value: false)
        let randomSort = makePaginatedArchiveListState()
        randomSort.$searchSort = Shared(value: SearchSort.random.rawValue)

        for var initialState in [disabled, randomSort] {
            initialState.serverPageSize = 100
            initialState.total = 250
            let store = TestStore(initialState: initialState) {
                ArchiveListFeature()
            }

            XCTAssertFalse(store.state.paginationActive)
            await store.send(.goToPage(2))
        }
    }

    @MainActor
    func testGoToPageRequestsMatchingServerOffset() async throws {
        try await configureTestServer()
        stubSearchExpectingStart("200", recordsFiltered: 250)

        var initialState = makePaginatedArchiveListState()
        initialState.serverPageSize = 100
        initialState.total = 250

        let store = TestStore(initialState: initialState) {
            ArchiveListFeature()
        }
        store.timeout = .seconds(5)

        await store.send(.goToPage(2)) {
            $0.loading = true
            $0.pendingPage = 2
        }
        // Only a request with start=200 is stubbed, so reaching populateArchives proves the offset.
        await store.receive(.populateArchives([], 250, false)) {
            $0.currentPage = 2
            $0.pendingPage = nil
            $0.total = 250
            $0.loading = false
        }
    }

    @MainActor
    func testFailedPageRequestKeepsCurrentPageAndArchives() async throws {
        try await configureTestServer()
        stubFailedSearchExpectingStart("200")

        var initialState = makePaginatedArchiveListState()
        initialState.serverPageSize = 100
        initialState.total = 250
        initialState.archives = expectedArchiveListGridStates(in: &initialState, count: 1)
        initialState.archivesToDisplay = initialState.archives

        let recorder = NotificationBannerRecorder()
        let store = TestStore(initialState: initialState) {
            ArchiveListFeature()
        } withDependencies: {
            $0.notificationBanner = recorder.client
        }
        store.timeout = .seconds(5)
        store.exhaustivity = .off

        await store.send(.goToPage(2)) {
            $0.loading = true
            $0.pendingPage = 2
        }
        await store.receive(\.loadArchivesFailed)
        await store.finish()

        XCTAssertFalse(recorder.errorMessages.isEmpty)
        XCTAssertEqual(store.state.currentPage, 0)
        XCTAssertNil(store.state.pendingPage)
        XCTAssertEqual(store.state.archives.map(\.id), ["archive-0"])
    }

    @MainActor
    func testNonLoadBannerPreservesPendingLoadState() async {
        var initialState = ArchiveListFeature.State(
            filter: SearchFilter(category: nil, filter: nil),
            loadOnAppear: false,
            currentTab: .library
        )
        initialState.loading = true
        initialState.pendingPage = 2

        let recorder = NotificationBannerRecorder()
        let store = TestStore(initialState: initialState) {
            ArchiveListFeature()
        } withDependencies: {
            $0.notificationBanner = recorder.client
        }

        await store.send(.nestedTankoubonRejected)
        await store.finish()
        XCTAssertTrue(store.state.loading)
        XCTAssertEqual(store.state.pendingPage, 2)
        XCTAssertEqual(
            recorder.errorMessages,
            [String(localized: "archive.selected.tankoubon.nested.error")]
        )
    }

    @MainActor
    func testLoadKeepsCurrentPageInPaginationMode() async throws {
        try await configureTestServer()
        stubSearchExpectingStart("200", recordsFiltered: 250)

        var initialState = makePaginatedArchiveListState()
        initialState.serverPageSize = 100
        initialState.total = 250
        initialState.currentPage = 2

        let store = TestStore(initialState: initialState) {
            ArchiveListFeature()
        }
        store.timeout = .seconds(5)
        store.exhaustivity = .off

        await store.send(.load) {
            $0.loading = true
        }
        // Only start=200 is stubbed, so reaching populateArchives proves the page was kept.
        await store.receive(.populateArchives([], 250, false)) {
            $0.total = 250
            $0.loading = false
        }
        XCTAssertEqual(store.state.currentPage, 2)
    }

    @MainActor
    func testReloadFromFirstPageRestartsWhileAnotherRequestIsLoading() async throws {
        try await configureTestServer()
        stubSearchExpectingStart("0", recordsFiltered: 250)

        var initialState = makePaginatedArchiveListState()
        initialState.serverPageSize = 100
        initialState.total = 250
        initialState.currentPage = 2
        initialState.pendingPage = 2
        initialState.loading = true
        initialState.archives = expectedArchiveListGridStates(in: &initialState, count: 1)
        initialState.archivesToDisplay = initialState.archives

        let store = TestStore(initialState: initialState) {
            ArchiveListFeature()
        }
        store.timeout = .seconds(5)
        store.exhaustivity = .off

        await store.send(.reloadFromFirstPage) {
            $0.archives = []
            $0.archivesToDisplay = []
            $0.currentPage = 0
            $0.pendingPage = nil
        }
        await store.receive(.populateArchives([], 250, false))

        XCTAssertEqual(store.state.currentPage, 0)
        XCTAssertFalse(store.state.loading)
    }

    @MainActor
    func testLoadFallsBackWhenCurrentPageNoLongerExists() async throws {
        try await configureTestServer()
        stubSearchExpectingStart("200", recordsFiltered: 150)
        stubSearchExpectingStart("100", recordsFiltered: 150)

        var initialState = makePaginatedArchiveListState()
        initialState.serverPageSize = 100
        initialState.total = 250
        initialState.currentPage = 2

        let store = TestStore(initialState: initialState) {
            ArchiveListFeature()
        }
        store.timeout = .seconds(5)
        store.exhaustivity = .off

        await store.send(.load)
        // The shrunken total leaves page 2 out of range, so the reducer retries the last page.
        await store.receive(.populateArchives([], 150, false)) {
            $0.currentPage = 1
        }
        await store.receive(.load)
        await store.receive(.populateArchives([], 150, false))
        XCTAssertEqual(store.state.currentPage, 1)
    }

    @MainActor
    func testDeletingLastPageReloadsPreviousPage() async throws {
        try await configureTestServer()
        stubSearchExpectingStart("0", recordsFiltered: 100)

        var initialState = makePaginatedArchiveListState()
        initialState.serverPageSize = 100
        initialState.total = 101
        initialState.currentPage = 1
        initialState.archives = expectedArchiveListGridStates(in: &initialState, count: 1)
        initialState.archivesToDisplay = initialState.archives

        let store = TestStore(initialState: initialState) {
            ArchiveListFeature()
        }
        store.timeout = .seconds(5)
        store.exhaustivity = .off

        await store.send(.deleteFinished(["archive-0"], false)) {
            $0.total = 100
            $0.currentPage = 0
        }
        await store.receive(.load)
        // Only start=0 is stubbed, so the response proves the reducer reloaded the valid page.
        await store.receive(.populateArchives([], 100, false))

        XCTAssertEqual(store.state.currentPage, 0)
        XCTAssertEqual(store.state.total, 100)
    }

    @MainActor
    func testPagerHiddenUntilThereIsMoreThanOnePage() {
        var state = makePaginatedArchiveListState()
        state.serverPageSize = 100

        state.total = 80
        XCTAssertEqual(state.pageCount, 1)
        XCTAssertFalse(state.showsPager)

        state.total = 180
        XCTAssertEqual(state.pageCount, 2)
        XCTAssertTrue(state.showsPager)
    }

    @MainActor
    func testReadFilterEmptyStateRequiresLoadedReadArchives() {
        var state = ArchiveListFeature.State(
            filter: SearchFilter(category: nil, filter: nil),
            loadOnAppear: false,
            currentTab: .library
        )
        state.$hideRead = Shared(value: true)
        let archive = ArchiveItem(
            id: "read-archive",
            name: "Read Archive",
            extension: "zip",
            tags: "",
            isNew: false,
            progress: 10,
            pagecount: 10,
            dateAdded: nil
        )
        state.archives = [GridFeature.State(archive: Shared(value: archive))]

        XCTAssertTrue(state.showsReadFilterEmptyState)

        state.loading = true
        XCTAssertFalse(state.showsReadFilterEmptyState)

        state.loading = false
        state.archives = []
        XCTAssertFalse(state.showsReadFilterEmptyState)
    }

    @MainActor
    func testCacheArchiveFromListSavesDownloadMetadata() async throws {
        try await configureTestServer()

        let archiveId = "archive-to-cache"
        try stubArchiveListExtraction(
            id: archiveId,
            pages: ["./api/archives/\(archiveId)/page?path=001.jpg", "./api/archives/\(archiveId)/page?path=002.jpg"]
        )
        let archive = ArchiveItem(
            id: archiveId, name: "Archive to Cache", extension: "zip",
            tags: "artist:Example", isNew: false, progress: 1, pagecount: 2, dateAdded: nil,
            toc: [ArchiveChapter(name: "Chapter", page: 1)]
        )
        var initialState = ArchiveListFeature.State(
            filter: SearchFilter(category: nil, filter: nil), loadOnAppear: false, currentTab: .library
        )
        initialState.archives = [GridFeature.State(archive: Shared(value: archive))]

        let database = try makeArchiveListTestDatabase()
        let cover = Data([0xFF, 0xD8, 0xFF, 0xDB])
        var thumbnail = ArchiveThumbnail(id: archiveId, thumbnail: cover, lastUpdate: Date())
        try database.saveArchiveThumbnail(&thumbnail)
        let services = try await makeStubbedPageDownloadService(for: self, archiveIds: [archiveId])
        let recorder = NotificationBannerRecorder()
        let store = TestStore(initialState: initialState) { ArchiveListFeature() } withDependencies: {
            $0.appDatabase = database
            $0.lanraragiService = services.api
            $0.cacheDownloadService = services.cache
            $0.notificationBanner = recorder.client
        }
        store.timeout = .seconds(5)

        await store.send(.cacheArchive(archiveId)) { $0.cachingArchiveIds = [archiveId] }
        await store.receive(.cacheArchiveFinished(archiveId)) { $0.cachingArchiveIds = [] }
        await store.finish()
        XCTAssertEqual(recorder.successMessages, [String(localized: "archive.cache.added")])

        let cache = try XCTUnwrap(database.readCache(archiveId))
        XCTAssertEqual(cache.title, archive.name)
        XCTAssertEqual(cache.tags, archive.tags)
        XCTAssertEqual(cache.totalPages, 2)
        XCTAssertEqual(cache.toc, archive.toc)
        XCTAssertEqual(cache.progress, archive.progress)
        XCTAssertEqual(cache.thumbnail, cover)
        XCTAssertFalse(cache.cached)
        try database.clearDatabase()
        XCTAssertEqual(try database.readCache(archiveId)?.thumbnail, cover)
    }

    @MainActor
    func testGridLoadUsesArchiveThumbnailEndpointForNormalArchive() async throws {
        try await configureTestServer()

        let archiveId = "0123456789012345678901234567890123456789"
        let expectedThumbnail = Data([0xFF, 0xD8, 0xFF, 0xDB])
        stubArchiveThumbnail(id: archiveId, data: expectedThumbnail)

        let database = try makeArchiveListTestDatabase()
        let store = makeGridTestStore(
            archive: makeArchive(id: archiveId, fileExtension: "zip"),
            database: database
        )

        await store.send(.load(false))
        await store.receive(.increaseNonce) {
            $0.nonce = 1
        }

        let savedThumbnail = try database.readArchiveThumbnail(archiveId)
        XCTAssertEqual(savedThumbnail?.thumbnail, expectedThumbnail)
    }

    @MainActor
    func testGridLoadUsesTankoubonThumbnailEndpointForTankArchive() async throws {
        try await configureTestServer()

        let tankId = "TANK_1783084742"
        let expectedThumbnail = Data([0x89, 0x50, 0x4E, 0x47])
        stubTankoubonThumbnail(id: tankId, data: expectedThumbnail)

        let database = try makeArchiveListTestDatabase()
        let store = makeGridTestStore(
            archive: makeArchive(id: tankId, fileExtension: ".tank"),
            database: database
        )

        await store.send(.load(false))
        await store.receive(.increaseNonce) {
            $0.nonce = 1
        }

        let savedThumbnail = try database.readArchiveThumbnail(tankId)
        XCTAssertEqual(savedThumbnail?.thumbnail, expectedThumbnail)
    }

    @MainActor
    func testSearch204SurfacesSearchEngineInitializingMessage() async throws {
        try await configureTestServer()
        stub(condition: isHost("localhost")
                && isPath("/api/search")
                && isMethodGET()) { @Sendable _ in
            HTTPStubsResponse(data: Data(), statusCode: 204, headers: nil)
        }
        let database = try makeArchiveListTestDatabase()
        let recorder = NotificationBannerRecorder()
        let store = TestStore(initialState: makePaginatedArchiveListState()) {
            ArchiveListFeature()
        } withDependencies: {
            $0.appDatabase = database
            $0.notificationBanner = recorder.client
        }
        store.timeout = .seconds(5)

        let expectedMessage = LANraragiError.searchEngineInitializing.localizedDescription
        await store.send(.load) {
            $0.loading = true
        }
        await store.receive(.loadArchivesFailed) {
            $0.loading = false
        }
        await store.finish()
        XCTAssertEqual(recorder.errorMessages, [expectedMessage])
    }

}

func stubArchiveListBatchDelete(path: String, success: Int) {
    stub(condition: isHost("localhost") && isPath(path) && isMethodDELETE()
            && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { request in
        XCTAssertNil(request.url?.query)
        XCTAssertNil(request.httpBody)
        XCTAssertNil(request.httpBodyStream)
        return HTTPStubsResponse(
            data: Data("{\"success\":\(success)}".utf8), statusCode: 200,
            headers: ["Content-Type": "application/json"]
        )
    }
}

/// Two archive lists under one store, as the library and search tabs are in the app.
@Reducer
struct TwoArchiveLists {
    @ObservableState
    struct State: Equatable {
        var library: ArchiveListFeature.State
        var search: SearchFeature.State
    }

    enum Action {
        case library(ArchiveListFeature.Action)
        case search(SearchFeature.Action)
    }

    var body: some ReducerOf<Self> {
        Scope(\.library, action: \.library) { ArchiveListFeature() }
        Scope(\.search, action: \.search) { SearchFeature() }
    }
}

/// A service for tests that cache pages. The app's real background session can't be stubbed, so this
/// one downloads through the test's stubs; page requests get a 404 and any downloads still running
/// are cancelled when the test ends. Call after `configureTestServer()`.
@MainActor
func makeStubbedPageDownloadService(
    for test: XCTestCase,
    archiveIds: [String]
) async throws -> (api: LANraragiService, cache: CacheDownloadService) {
    let api = LANraragiService()
    _ = try await api.verifyClient(
        connection: ServerConnection(url: "https://localhost", apiKey: "apiKey")
    )
    let cache = CacheDownloadService(
        connectionProvider: { await api.currentConnection },
        sessionConfiguration: .ephemeral
    )
    for id in archiveIds {
        stub(condition: isHost("localhost") && isPath("/api/archives/\(id)/page") && isMethodGET()) { @Sendable _ in
            HTTPStubsResponse(data: Data(), statusCode: 404, headers: nil)
        }
    }
    test.addTeardownBlock {
        for id in archiveIds {
            await cache.removeCachedPages(archiveId: id)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            let active = await cache.activeCacheDownloadIDs()
            if archiveIds.allSatisfy({ !active.contains($0) }) {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
    return (api, cache)
}

/// Stubs `/api/search` only for the given `start` offset, so a mismatched offset simply
/// fails to match and surfaces as a missing `populateArchives`.
private func stubSearchExpectingStart(_ start: String, recordsFiltered: Int) {
    stub(condition: isHost("localhost")
            && isPath("/api/search")
            && isMethodGET()
            && containsQueryParams(["start": start])) { _ in
        HTTPStubsResponse(
            data: Data("""
            {"data":[],"recordsFiltered":\(recordsFiltered),"recordsTotal":\(recordsFiltered)}
            """.utf8),
            statusCode: 200,
            headers: ["Content-Type": "application/json"]
        )
    }
}

private func stubFailedSearchExpectingStart(_ start: String) {
    stub(condition: isHost("localhost")
            && isPath("/api/search")
            && isMethodGET()
            && containsQueryParams(["start": start])) { _ in
        HTTPStubsResponse(
            data: Data(),
            statusCode: 500,
            headers: ["Content-Type": "application/json"]
        )
    }
}

private func stubArchiveThumbnail(id: String, data: Data) {    stub(condition: isHost("localhost")
            && isPath("/api/archives/\(id)/thumbnail")
            && containsQueryParams(["no_fallback": "true", "page": "0"])
            && isMethodGET()
            && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
        HTTPStubsResponse(data: data, statusCode: 200, headers: ["Content-Type": "image/jpeg"])
    }
}

func stubArchiveListExtraction(id: String, pages: [String]) throws {
    let data = try JSONSerialization.data(withJSONObject: ["pages": pages])
    stub(condition: isHost("localhost")
            && isPath("/api/archives/\(id)/files")
            && isMethodGET()
            && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
        HTTPStubsResponse(data: data, statusCode: 200, headers: ["Content-Type": "application/json"])
    }
}

private func stubTankoubonThumbnail(id: String, data: Data) {
    stub(condition: isHost("localhost")
            && isPath("/api/tankoubons/\(id)/thumbnail")
            && containsQueryParams(["no_fallback": "true"])
            && isMethodGET()
            && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
        HTTPStubsResponse(data: data, statusCode: 200, headers: ["Content-Type": "image/png"])
    }
}

@MainActor
private func makeGridTestStore(
    archive: ArchiveItem,
    database: AppDatabase
) -> TestStoreOf<GridFeature> {
    let store = TestStore(initialState: GridFeature.State(archive: Shared(value: archive))) {
        GridFeature()
    } withDependencies: {
        $0.appDatabase = database
    }
    store.timeout = .seconds(5)
    return store
}

@MainActor
func makePaginatedArchiveListState() -> ArchiveListFeature.State {
    let state = ArchiveListFeature.State(
        filter: SearchFilter(category: nil, filter: nil),
        loadOnAppear: false,
        currentTab: .library
    )
    state.$paginateArchiveList = Shared(value: true)
    state.$searchSort = Shared(value: SearchSort.dateAdded.rawValue)
    state.$searchSortOrder = Shared(value: SearchSortOrder.desc.rawValue)
    state.$hideRead = Shared(value: false)
    // Pagination tests must not start the unrelated tag-refresh effect.
    state.$lastTagRefresh = Shared(value: Date().timeIntervalSince1970)
    return state
}

private func makeArchives(count: Int) -> [ArchiveItem] {
    (0..<count).map { index in
        ArchiveItem(
            id: "archive-\(index)",
            name: "Archive \(index)",
            extension: "zip",
            tags: "",
            isNew: false,
            progress: 0,
            pagecount: 10,
            dateAdded: nil
        )
    }
}

/// Rebuilds the grid states the reducer derives from the shared archive store, so tests
/// assert against the same `Shared` references rather than detached copies.
@MainActor
func expectedArchiveListGridStates(
    in state: inout ArchiveListFeature.State,
    count: Int
) -> IdentifiedArrayOf<GridFeature.State> {
    let items = makeArchives(count: count)
    items.forEach { item in
        state.$archiveItems.withLock { _ = $0.updateOrAppend(item) }
    }
    return IdentifiedArray(
        uniqueElements: items.compactMap { item in
            Shared(state.$archiveItems[id: item.id]).map { GridFeature.State(archive: $0) }
        }
    )
}

private func makeArchive(id: String, fileExtension: String) -> ArchiveItem {    ArchiveItem(
        id: id,
        name: "Archive",
        extension: fileExtension,
        tags: "",
        isNew: false,
        progress: 0,
        pagecount: 10,
        dateAdded: nil
    )
}

func makeArchiveListTestDatabase() throws -> AppDatabase {
    try AppDatabase(DatabaseQueue())
}
