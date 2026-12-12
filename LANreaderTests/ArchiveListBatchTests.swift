import XCTest
import ComposableArchitecture
import GRDB
import OHHTTPStubs
import OHHTTPStubsSwift
import os
@testable import LANreader

final class ArchiveListBatchTests: LANreaderTestCase {
    @MainActor
    func testCreateTankoubonRejectsSelectedTankoubon() async {
        var state = makePaginatedArchiveListState()
        state.selected = ["archive-0", "TANK_123"]
        let recorder = NotificationBannerRecorder()
        let store = TestStore(initialState: state) {
            ArchiveListFeature()
        } withDependencies: {
            $0.notificationBanner = recorder.client
        }

        await store.send(.createTankoubon("New Tank"))
        await store.finish()

        XCTAssertEqual(
            recorder.errorMessages,
            [String(localized: "archive.selected.tankoubon.nested.error")]
        )
        XCTAssertEqual(store.state.selected, ["archive-0", "TANK_123"])
        XCTAssertFalse(store.state.loading)
    }

    @MainActor
    func testCreateTankoubonAddsTheSelectedArchivesAndReloads() async throws {
        try await configureTestServer()
        stubCreateTankoubon(name: "New Tank", id: "TANK_new")
        stubFillTankoubon(id: "TANK_new", archives: ["archive-0", "archive-1"], success: 1)
        stub(condition: isHost("localhost") && isPath("/api/search") && isMethodGET()) { @Sendable _ in
            HTTPStubsResponse(
                data: Data(#"{"data":[],"recordsFiltered":0,"recordsTotal":0}"#.utf8),
                statusCode: 200, headers: ["Content-Type": "application/json"]
            )
        }
        var state = makePaginatedArchiveListState()
        state.selectMode = .active
        state.selected = ["archive-0", "archive-1"]
        let recorder = NotificationBannerRecorder()
        let store = TestStore(initialState: state) {
            ArchiveListFeature()
        } withDependencies: {
            $0.notificationBanner = recorder.client
        }
        store.timeout = .seconds(5)
        store.exhaustivity = .off(showSkippedAssertions: false)

        await store.send(.createTankoubon("  New Tank ")) {
            $0.loading = true
            $0.batchActionInProgress = true
        }
        await store.receive(\.createTankoubonSucceeded) {
            $0.batchActionInProgress = false
        }
        await store.receive(\.reloadFromFirstPage)
        await store.receive(\.populateArchives)
        await store.finish()
        XCTAssertEqual(
            recorder.successMessages,
            [String(localized: "archive.selected.tankoubon.create.success")]
        )
    }

    /// The Tankoubon exists on the server once it's created, so a failure to fill it must say that
    /// the archives weren't added, and keep them selected to try again.
    @MainActor
    func testCreateTankoubonReportsWhenTheArchivesCannotBeAdded() async throws {
        try await configureTestServer()
        stubCreateTankoubon(name: "New Tank", id: "TANK_new")
        stubFillTankoubon(id: "TANK_new", archives: ["archive-0", "archive-1"], success: 0)
        var state = makePaginatedArchiveListState()
        state.selectMode = .active
        state.selected = ["archive-0", "archive-1"]
        let recorder = NotificationBannerRecorder()
        let store = TestStore(initialState: state) {
            ArchiveListFeature()
        } withDependencies: {
            $0.notificationBanner = recorder.client
        }
        store.timeout = .seconds(5)

        await store.send(.createTankoubon("New Tank")) {
            $0.loading = true
            $0.batchActionInProgress = true
        }
        await store.receive(.createTankoubonFailed(String(localized: "archive.selected.tankoubon.contents.error"))) {
            $0.loading = false
            $0.batchActionInProgress = false
        }
        await store.finish()
        XCTAssertEqual(
            recorder.errorMessages,
            [String(localized: "archive.selected.tankoubon.contents.error")]
        )
        XCTAssertEqual(store.state.selected, ["archive-0", "archive-1"])
    }

    @MainActor
    func testBatchDownloadExtractsOnlySelectedUncachedArchives() async throws {
        try await configureTestServer()
        for id in ["archive-0", "archive-2"] {
            try stubArchiveListExtraction(id: id, pages: ["./api/archives/\(id)/page?path=001.jpg"])
        }
        stubUnexpectedBatchExtraction()
        let database = try makeArchiveListTestDatabase()
        var state = makePaginatedArchiveListState()
        state.archives = expectedArchiveListGridStates(in: &state, count: 3)
        state.archivesToDisplay = state.archives
        state.selectMode = .active
        state.selected = ["archive-0", "archive-2"]
        let services = try await makeStubbedPageDownloadService(for: self, archiveIds: ["archive-0", "archive-2"])
        let recorder = NotificationBannerRecorder()
        let store = TestStore(initialState: state) { ArchiveListFeature() } withDependencies: {
            $0.appDatabase = database
            $0.lanraragiService = services.api
            $0.cacheDownloadService = services.cache
            $0.notificationBanner = recorder.client
        }
        store.timeout = .seconds(5)
        store.exhaustivity = .off
        await store.send(.cacheSelected)
        await store.receive(\.cacheArchiveFinished)
        await store.receive(\.cacheArchiveFinished)
        await store.finish()
        XCTAssertEqual(Set(try database.readAllCached().map(\.id)), ["archive-0", "archive-2"])
        XCTAssertEqual(store.state.selectMode, .active)
        XCTAssertEqual(recorder.successMessages, [String(localized: "archive.cache.added")])
    }

    @MainActor
    func testDoneCanExitSelectionWhileLoading() async {
        var state = makePaginatedArchiveListState()
        state.selectMode = .active
        state.selected = ["archive-0"]
        state.loading = true
        let store = TestStore(initialState: state) { ArchiveListFeature() }
        await store.send(.toggleSelectionMode) {
            $0.selectMode = .inactive
            $0.selected = []
        }
    }

    @MainActor
    func testAutomaticAppendDoesNotInterruptSelection() async {
        var state = makePaginatedArchiveListState()
        state.selectMode = .active
        state.selected = ["archive-0"]
        let store = TestStore(initialState: state) { ArchiveListFeature() }

        await store.send(.appendArchives("100"))
        XCTAssertEqual(store.state.selected, ["archive-0"])
        XCTAssertTrue(store.state.canStartBatchAction)
    }

    @MainActor
    func testPartialBatchDeletionPreservesFailedSelectionAfterPageReload() async throws {
        try await configureTestServer()
        stubArchiveListBatchDelete(path: "/api/archives/archive-0", success: 1)
        stubArchiveListBatchDelete(path: "/api/archives/archive-1", success: 0)
        stubRemainingBatchArchive()
        var state = makePaginatedArchiveListState()
        state.archives = expectedArchiveListGridStates(in: &state, count: 2)
        state.archivesToDisplay = state.archives
        state.total = 2
        state.serverPageSize = 2
        state.selectMode = .active
        state.selected = ["archive-0", "archive-1"]
        let store = TestStore(initialState: state) { ArchiveListFeature() }
        store.timeout = .seconds(5)
        store.exhaustivity = .off
        await store.send(.confirmDelete)
        await store.receive(.deleteFinished(["archive-0"], true))
        await store.receive(.load)
        XCTAssertEqual(store.state.selected, ["archive-1"])
        await store.receive(\.populateArchives)
        await store.finish()
        XCTAssertEqual(store.state.selected, ["archive-1"])
        XCTAssertEqual(store.state.selectMode, .active)
    }

    @MainActor
    func testDoneCannotExitDuringBatchAction() async {
        var state = makePaginatedArchiveListState()
        state.selectMode = .active
        state.loading = true
        state.batchActionInProgress = true
        let store = TestStore(initialState: state) { ArchiveListFeature() }
        await store.send(.toggleSelectionMode)
    }

    @MainActor
    func testBatchActionsCannotStartWhileSelectedArchiveIsCaching() async {
        var state = makePaginatedArchiveListState()
        state.selectMode = .active
        state.selected = ["archive-0"]
        state.cachingArchiveIds = ["archive-0"]
        let store = TestStore(initialState: state) { ArchiveListFeature() }

        XCTAssertFalse(store.state.canStartBatchAction)
        await store.send(.confirmDelete)
    }

    @MainActor
    func testBatchAddToCategoryAcceptsExistingMembershipAndKeepsFailuresSelected() async throws {
        try await configureTestServer()
        stubCategoryAdd(categoryId: "category", archiveId: "archive-0", success: 1)
        stubCategoryAdd(categoryId: "category", archiveId: "archive-1", success: 1)
        stubCategoryAdd(categoryId: "category", archiveId: "archive-2", success: 0)
        var state = makePaginatedArchiveListState()
        state.selectMode = .active
        state.selected = ["archive-0", "archive-1", "archive-2"]
        state.$categoryItems.withLock {
            $0 = [CategoryItem(
                id: "category", name: "Category", archives: ["archive-0"], search: "", pinned: "0"
            )]
        }
        defer { state.$categoryItems.withLock { $0 = [] } }
        let recorder = NotificationBannerRecorder()
        let store = TestStore(initialState: state) {
            ArchiveListFeature()
        } withDependencies: {
            $0.notificationBanner = recorder.client
        }
        store.timeout = .seconds(5)

        await store.send(.addArchivesToCategory("category")) {
            $0.loading = true
            $0.batchActionInProgress = true
        }
        await store.receive(.addArchivesToCategoryFinished("category", ["archive-0", "archive-1"], true)) {
            $0.$categoryItems.withLock { $0[id: "category"]?.archives.append("archive-1") }
            $0.selected = ["archive-2"]
            $0.loading = false
            $0.batchActionInProgress = false
        }
        await store.finish()
        XCTAssertEqual(store.state.categoryItems[id: "category"]?.archives, ["archive-0", "archive-1"])
        XCTAssertEqual(store.state.selected, ["archive-2"])
        XCTAssertEqual(recorder.errorMessages, [String(localized: "archive.selected.category.add.error")])
        XCTAssertFalse(store.state.loading)
        XCTAssertFalse(store.state.batchActionInProgress)
    }

    @MainActor
    func testBatchRemoveFromStaticCategoryKeepsFailuresSelected() async throws {
        try await configureTestServer()
        stubCategoryRemove(categoryId: "category", archiveId: "archive-0", success: 1)
        stubCategoryRemove(categoryId: "category", archiveId: "archive-1", success: 0)
        var state = ArchiveListFeature.State(
            filter: SearchFilter(category: "category", filter: nil),
            loadOnAppear: false,
            currentTab: .category
        )
        state.$paginateArchiveList.withLock { $0 = false }
        state.selectMode = .active
        state.selected = ["archive-0", "archive-1"]
        state.archives = expectedArchiveListGridStates(in: &state, count: 3)
        state.archivesToDisplay = state.archives
        state.$categoryItems.withLock {
            $0 = [CategoryItem(
                id: "category", name: "Category",
                archives: ["archive-0", "archive-1", "archive-2"], search: "", pinned: "0"
            )]
        }
        defer { state.$categoryItems.withLock { $0 = [] } }
        let recorder = NotificationBannerRecorder()
        let store = TestStore(initialState: state) {
            ArchiveListFeature()
        } withDependencies: {
            $0.notificationBanner = recorder.client
        }
        store.timeout = .seconds(5)

        await store.send(.confirmRemoveFromCategory) {
            $0.loading = true
            $0.batchActionInProgress = true
        }
        await store.receive(.removeFromCategoryFinished("category", ["archive-0"], true)) {
            $0.$categoryItems.withLock { $0[id: "category"]?.archives.removeAll { $0 == "archive-0" } }
            $0.selected = ["archive-1"]
            $0.archives.remove(id: "archive-0")
            $0.archivesToDisplay.remove(id: "archive-0")
            $0.loading = false
            $0.batchActionInProgress = false
        }
        await store.finish()
        XCTAssertEqual(
            recorder.errorMessages,
            [String(localized: "archive.selected.category.remove.error")]
        )
        XCTAssertEqual(store.state.categoryItems[id: "category"]?.archives, ["archive-1", "archive-2"])
        XCTAssertNotNil(store.state.archives[id: "archive-2"])
    }

    @MainActor
    func testDeletingTankoubonReloadsMembersAndKeepsFailedSelection() async throws {
        try await configureTestServer()
        stubArchiveListBatchDelete(path: "/api/tankoubons/TANK_1", success: 1)
        stubArchiveListBatchDelete(path: "/api/archives/archive-failed", success: 0)
        stubTankoubonDeletionReload()
        var state = ArchiveListFeature.State(
            filter: SearchFilter(category: nil, filter: nil), loadOnAppear: false, currentTab: .library
        )
        state.$paginateArchiveList.withLock { $0 = false }
        state.$lastTagRefresh.withLock { $0 = Date().timeIntervalSince1970 }
        state.selectMode = .active
        state.selected = ["TANK_1", "archive-failed"]
        state.archives = IdentifiedArray(uniqueElements: ["TANK_1", "archive-failed"].map {
            GridFeature.State(archive: Shared(value: ArchiveItem(
                id: $0, name: $0, extension: "zip", tags: "", isNew: false,
                progress: 0, pagecount: 10, dateAdded: nil
            )))
        })
        state.archivesToDisplay = state.archives
        state.total = 2
        state.$categoryItems.withLock {
            $0 = [CategoryItem(
                id: "category", name: "Category", archives: ["TANK_1", "archive-failed"],
                search: "", pinned: "0"
            )]
        }
        defer { state.$categoryItems.withLock { $0 = [] } }
        let store = TestStore(initialState: state) { ArchiveListFeature() }
        store.timeout = .seconds(5)
        store.exhaustivity = .off

        await store.send(.confirmDelete)
        await store.receive(\.deleteFinished)
        await store.receive(\.populateArchives)
        await store.finish()

        XCTAssertNil(store.state.archives[id: "TANK_1"])
        XCTAssertNotNil(store.state.archives[id: "archive-member"])
        XCTAssertEqual(store.state.selected, ["archive-failed"])
        XCTAssertEqual(store.state.categoryItems[id: "category"]?.archives, ["archive-failed"])
        XCTAssertFalse(store.state.preserveSelectionOnNextPopulate)
    }

    @MainActor
    func testSubmittingNewSearchClearsSelection() async throws {
        try await configureTestServer()
        stub(condition: isHost("localhost") && isPath("/api/search") && isMethodGET()) { @Sendable _ in
            HTTPStubsResponse(
                data: Data(#"{"data":[],"recordsFiltered":0,"recordsTotal":0}"#.utf8),
                statusCode: 200,
                headers: ["Content-Type": "application/json"]
            )
        }
        let database = try AppDatabase(DatabaseQueue())
        var state = SearchFeature.State()
        state.archiveList.selected = ["archive-0"]
        state.archiveList.preserveSelectionOnNextPopulate = true
        state.archiveList.$lastTagRefresh.withLock { $0 = Date().timeIntervalSince1970 }
        let store = TestStore(initialState: state) {
            SearchFeature()
        } withDependencies: {
            $0.appDatabase = database
            $0.date.now = Date(timeIntervalSince1970: 1)
        }
        store.timeout = .seconds(5)
        store.exhaustivity = .off
        defer { store.state.archiveList.$lastTagRefresh.withLock { $0 = 0 } }

        await store.send(.searchSubmit("new query")) {
            $0.archiveList.filter = SearchFilter(category: nil, filter: "new query")
            $0.archiveList.selected = []
        }
        await store.receive(\.archiveList.reloadFromFirstPage) {
            $0.archiveList.preserveSelectionOnNextPopulate = false
        }
        await store.receive(\.archiveList.populateArchives)
        await store.finish()
    }

    @MainActor
    func testBatchDownloadReportsFailuresOnceAndKeepsFailedSelection() async {
        var state = makePaginatedArchiveListState()
        state.archives = expectedArchiveListGridStates(in: &state, count: 3)
        state.archivesToDisplay = state.archives
        state.selectMode = .active
        state.cachingArchiveIds = ["archive-0", "archive-1", "archive-2"]
        state.batchCacheProgress = ArchiveListFeature.BatchCacheProgress(
            pendingArchiveIds: state.cachingArchiveIds
        )
        state.selected = .init(state.cachingArchiveIds)
        let recorder = NotificationBannerRecorder()
        let store = TestStore(initialState: state) {
            ArchiveListFeature()
        } withDependencies: {
            $0.notificationBanner = recorder.client
        }
        for id in ["archive-0", "archive-1"] {
            await store.send(.cacheArchiveFailed(id, "Failed")) {
                $0.cachingArchiveIds.remove(id)
                $0.batchCacheProgress?.pendingArchiveIds.remove(id)
                $0.batchCacheProgress?.errors = ["Failed"]
            }
            XCTAssertTrue(recorder.errorMessages.isEmpty)
        }
        await store.send(.cacheArchiveFinished("archive-2")) {
            $0.cachingArchiveIds = []
            $0.batchCacheProgress = nil
            $0.selected.remove("archive-2")
        }
        await store.finish()
        XCTAssertEqual(recorder.errorMessages, ["Failed"])
        XCTAssertTrue(recorder.successMessages.isEmpty)
    }
    override func tearDownWithError() throws {
        HTTPStubs.removeAllStubs()
    }

    @MainActor
    func testBatchDownloadReportsSuccessOnlyAfterLastArchive() async {
        var state = makePaginatedArchiveListState()
        state.cachingArchiveIds = ["a", "b"]
        state.batchCacheProgress = ArchiveListFeature.BatchCacheProgress(
            pendingArchiveIds: state.cachingArchiveIds
        )
        let recorder = NotificationBannerRecorder()
        let store = TestStore(initialState: state) {
            ArchiveListFeature()
        } withDependencies: {
            $0.notificationBanner = recorder.client
        }
        await store.send(.cacheArchiveFinished("a")) {
            $0.cachingArchiveIds = ["b"]
            $0.batchCacheProgress = ArchiveListFeature.BatchCacheProgress(
                pendingArchiveIds: ["b"],
                hadSuccess: true
            )
        }
        XCTAssertTrue(recorder.successMessages.isEmpty)
        await store.send(.cacheArchiveFinished("b")) {
            $0.cachingArchiveIds = []
            $0.batchCacheProgress = nil
        }
        await store.finish()
        XCTAssertEqual(recorder.successMessages, [String(localized: "archive.cache.added")])
    }

    @MainActor
    func testBatchDownloadSkipsAlreadyCachedArchivesWithoutCreatingBatchProgress() async throws {
        let database = try makeArchiveListTestDatabase()
        for id in ["archive-0", "archive-1"] {
            var cache = ArchiveCache(
                id: id, title: id, tags: "", thumbnail: nil, cached: true,
                totalPages: 1, toc: nil, lastUpdate: Date(timeIntervalSince1970: 1)
            )
            try database.saveCache(&cache)
        }
        var state = makePaginatedArchiveListState()
        state.archives = expectedArchiveListGridStates(in: &state, count: 2)
        state.archivesToDisplay = state.archives
        state.selectMode = .active
        state.selected = ["archive-0", "archive-1"]
        let recorder = NotificationBannerRecorder()
        let store = TestStore(initialState: state) {
            ArchiveListFeature()
        } withDependencies: {
            $0.appDatabase = database
            $0.notificationBanner = recorder.client
        }

        await store.send(.cacheSelected) {
            $0.selected = []
        }
        await store.finish()
        XCTAssertNil(store.state.batchCacheProgress)
        XCTAssertTrue(recorder.successMessages.isEmpty)
        XCTAssertTrue(recorder.errorMessages.isEmpty)
    }

    @MainActor
    func testCancellingInFlightSearchDoesNotEmitErrorBanner() async throws {
        try await configureTestServer()
        let attemptCount = OSAllocatedUnfairLock(initialState: 0)
        let firstRequestStarted = expectation(description: "first search started")
        stub(condition: isHost("localhost") && isPath("/api/search") && isMethodGET()) { @Sendable _ in
            let attempt = attemptCount.withLock { count -> Int in
                count += 1
                return count
            }
            if attempt == 1 {
                firstRequestStarted.fulfill()
                return HTTPStubsResponse(
                    data: Data(#"{"data":[],"recordsFiltered":0,"recordsTotal":0}"#.utf8),
                    statusCode: 200, headers: ["Content-Type": "application/json"]
                ).requestTime(0, responseTime: 5.0)
            }
            return HTTPStubsResponse(
                data: Data("""
                {"data":[{"arcid":"archive-1","extension":"zip","isnew":"false","tags":"",
                "title":"Archive 1","pagecount":10,"progress":0}],"recordsFiltered":1,"recordsTotal":1}
                """.utf8),
                statusCode: 200, headers: ["Content-Type": "application/json"]
            )
        }
        let recorder = NotificationBannerRecorder()
        let store = TestStore(initialState: makePaginatedArchiveListState()) {
            ArchiveListFeature()
        } withDependencies: {
            $0.notificationBanner = recorder.client
        }
        store.timeout = .seconds(5)
        store.exhaustivity = .off(showSkippedAssertions: false)

        await store.send(.load)
        await fulfillment(of: [firstRequestStarted], timeout: 5)
        await store.send(.reloadFromFirstPage)
        await store.receive(\.populateArchives)
        await store.finish()

        XCTAssertEqual(store.state.archives.map(\.id), ["archive-1"])
        XCTAssertTrue(recorder.errorMessages.isEmpty)
    }
}

private func stubUnexpectedBatchExtraction() {
    stub(condition: isPath("/api/archives/archive-1/files")) { _ in
        XCTFail("Unselected archive must not be extracted")
        return HTTPStubsResponse(data: Data(), statusCode: 500, headers: nil)
    }
}

private func stubRemainingBatchArchive() {
    stub(condition: isPath("/api/search") && isMethodGET() && containsQueryParams(["start": "0"])) { _ in
        HTTPStubsResponse(data: Data("""
        {"data":[{"arcid":"archive-1","extension":"zip","isnew":"false","tags":"",
        "title":"Archive 1","pagecount":10,"progress":0}],"recordsFiltered":1,"recordsTotal":1}
        """.utf8), statusCode: 200, headers: ["Content-Type": "application/json"])
    }
}

/// The failed archive is on the second page, so only the preserved selection keeps it selected
/// after the first page reloads.
private func stubTankoubonDeletionReload() {
    stub(condition: isHost("localhost") && isPath("/api/search") && isMethodGET()
            && containsQueryParams(["start": "0"])) { _ in
        HTTPStubsResponse(data: Data("""
        {"data":[
          {"arcid":"archive-member","extension":"zip","isnew":"false","tags":"",
           "title":"Member","pagecount":10,"progress":0}
        ],"recordsFiltered":2,"recordsTotal":2}
        """.utf8), statusCode: 200, headers: ["Content-Type": "application/json"])
    }
    stub(condition: isHost("localhost") && isPath("/api/search") && isMethodGET()
            && containsQueryParams(["start": "1"])) { _ in
        HTTPStubsResponse(data: Data("""
        {"data":[
          {"arcid":"archive-failed","extension":"zip","isnew":"false","tags":"",
           "title":"Failed","pagecount":10,"progress":0}
        ],"recordsFiltered":2,"recordsTotal":2}
        """.utf8), statusCode: 200, headers: ["Content-Type": "application/json"])
    }
}

private func stubCategoryAdd(categoryId: String, archiveId: String, success: Int) {
    stub(condition: isHost("localhost")
            && isPath("/api/categories/\(categoryId)/\(archiveId)")
            && isMethodPUT()
            && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
        HTTPStubsResponse(
            data: Data("{\"success\":\(success)}".utf8),
            statusCode: 200,
            headers: ["Content-Type": "application/json"]
        )
    }
}

private func stubCategoryRemove(categoryId: String, archiveId: String, success: Int) {
    stub(condition: isHost("localhost")
            && isPath("/api/categories/\(categoryId)/\(archiveId)")
            && isMethodDELETE()
            && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { request in
        XCTAssertNil(request.url?.query)
        XCTAssertNil(request.httpBody)
        XCTAssertNil(request.httpBodyStream)
        return HTTPStubsResponse(
            data: Data("{\"success\":\(success)}".utf8),
            statusCode: 200,
            headers: ["Content-Type": "application/json"]
        )
    }
}

private func stubCreateTankoubon(name: String, id: String) {
    let encodedName = name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? name
    stub(condition: isHost("localhost")
            && isPath("/api/tankoubons")
            && isMethodPUT()
            && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")
            && { $0.ohhttpStubs_httpBody.flatMap { String(data: $0, encoding: .utf8) } == "name=\(encodedName)" }
    ) { @Sendable _ in
        HTTPStubsResponse(
            jsonObject: ["operation": "create_tankoubon", "success": 1, "tankoubon_id": id],
            statusCode: 200, headers: ["Content-Type": "application/json"]
        )
    }
}

private func stubFillTankoubon(id: String, archives: [String], success: Int) {
    stub(condition: isHost("localhost")
            && isPath("/api/tankoubons/\(id)")
            && isMethodPUT()
            && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")
            && { request in
                guard let body = request.ohhttpStubs_httpBody,
                      let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return false }
                return json["archives"] as? [String] == archives && json["metadata"] == nil
            }
    ) { @Sendable _ in
        HTTPStubsResponse(
            jsonObject: ["operation": "update_tankoubon", "success": success],
            statusCode: 200, headers: ["Content-Type": "application/json"]
        )
    }
}
