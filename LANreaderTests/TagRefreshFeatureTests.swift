import XCTest
import ComposableArchitecture
import GRDB
import OHHTTPStubs
import OHHTTPStubsSwift
@testable import LANreader

final class TagRefreshFeatureTests: LANreaderTestCase {
    override func tearDownWithError() throws {
        HTTPStubs.removeAllStubs()
    }

    @MainActor
    func testRefreshReplacesSuggestionsAndMarksSuccessAfterCommit() async throws {
        try await configureTestServer()
        let database = try makeTagRefreshDatabase()
        let store = makeTagRefreshStore(database: database)
        let lastRefresh = store.state.$lastTagRefresh
        stubTagRefresh {
            XCTAssertEqual(lastRefresh.wrappedValue, 1)
        }
        let startedAt = Date().timeIntervalSince1970

        await store.send(.load)
        await store.receive(.tagsRefreshed)
        await store.finish()

        let tags = try database.popularTag()
        XCTAssertEqual(tags.map(\.tag), ["artbook", "artist:blocked"])
        XCTAssertEqual(tags.map(\.count), [5, 1])
        XCTAssertGreaterThanOrEqual(store.state.lastTagRefresh, startedAt)
    }

    @MainActor
    func testFailedInsertRollsBackSuggestionsAndAllowsNextLoadToRetry() async throws {
        try await configureTestServer()
        stubTagRefresh()
        let writer = try DatabaseQueue()
        let database = try makeTagRefreshDatabase(writer: writer)
        try await writer.write { database in
            try database.execute(sql: """
                CREATE TEMP TRIGGER fail_tag_insert BEFORE INSERT ON tag
                WHEN NEW.tag = 'artist:blocked'
                BEGIN SELECT RAISE(ABORT, 'test insert failure'); END
                """)
        }
        let store = makeTagRefreshStore(database: database)

        await store.send(.load)
        await store.receive(.populateArchives([], 0, false))
        await store.finish()

        let tags = try database.popularTag()
        XCTAssertEqual(tags.map(\.tag), ["artist:original"])
        XCTAssertEqual(tags.map(\.count), [10])
        XCTAssertEqual(store.state.lastTagRefresh, 1)

        try await writer.write { try $0.execute(sql: "DROP TRIGGER fail_tag_insert") }
        await store.send(.load)
        await store.receive(.tagsRefreshed)
        await store.finish()

        XCTAssertEqual(try database.popularTag().map(\.tag), ["artbook", "artist:blocked"])
        XCTAssertGreaterThan(store.state.lastTagRefresh, 1)
    }

    @MainActor
    func testRequestFailureKeepsSuggestionsAndTimestamp() async throws {
        try await configureTestServer()
        stubTagRefresh(statusCode: 500)
        let database = try makeTagRefreshDatabase()
        let store = makeTagRefreshStore(database: database)

        await store.send(.load)
        await store.receive(.populateArchives([], 0, false))
        await store.finish()

        XCTAssertEqual(try database.popularTag().map(\.tag), ["artist:original"])
        XCTAssertEqual(store.state.lastTagRefresh, 1)
    }

    @MainActor
    func testRecentRefreshDoesNotRequestStats() async throws {
        try await configureTestServer()
        stubTagRefresh()
        stub(condition: isPath("/api/database/stats")) { @Sendable _ in
            XCTFail("A recent tag refresh must not request stats")
            return HTTPStubsResponse(error: URLError(.notConnectedToInternet))
        }
        let database = try makeTagRefreshDatabase()
        let timestamp = Date().timeIntervalSince1970
        let store = makeTagRefreshStore(database: database, lastRefresh: timestamp)

        await store.send(.load)
        await store.receive(.populateArchives([], 0, false))
        await store.finish()

        XCTAssertEqual(try database.popularTag().map(\.tag), ["artist:original"])
        XCTAssertEqual(store.state.lastTagRefresh, timestamp)
    }

    @MainActor
    func testRefreshPreservesServerReturnedTagsOnModernServer() async throws {
        try await configureTestServer(version: TestServer.currentVersion)
        let database = try makeTagRefreshDatabase()
        let store = makeTagRefreshStore(database: database)
        stub(condition: isHost("localhost")
                && isPath("/api/database/stats")
                && containsQueryParams(["hide_excluded_namespaces": "true"])) { @Sendable _ in
            HTTPStubsResponse(
                data: Data("""
                [
                  {"namespace":"","text":"artbook","weight":"5"},
                  {"namespace":"source","text":"example","weight":"2"}
                ]
                """.utf8),
                statusCode: 200, headers: ["Content-Type": "application/json"]
            )
        }
        stub(condition: isHost("localhost") && isPath("/api/search")) { @Sendable _ in
            HTTPStubsResponse(
                data: Data(#"{"data":[],"recordsFiltered":0,"recordsTotal":0}"#.utf8),
                statusCode: 200, headers: ["Content-Type": "application/json"]
            )
        }

        await store.send(.load)
        await store.receive(.tagsRefreshed)
        await store.finish()

        XCTAssertEqual(try database.popularTag().map(\.tag), ["artbook", "source:example"])
    }

    @MainActor
    func testRefreshFiltersLegacyExcludedNamespacesOnLegacyServer() async throws {
        try await configureTestServer(version: TestServer.legacyVersion)
        let database = try makeTagRefreshDatabase()
        let store = makeTagRefreshStore(database: database)
        stubTagRefresh(expectedHideExcludedNamespaces: nil)

        await store.send(.load)
        await store.receive(.tagsRefreshed)
        await store.finish()

        XCTAssertEqual(try database.popularTag().map(\.tag), ["artbook", "artist:blocked"])
    }
}

@MainActor
private func makeTagRefreshStore(database: AppDatabase, lastRefresh: Double = 1) -> TestStoreOf<ArchiveListFeature> {
    let state = makePaginatedArchiveListState()
    state.$lastTagRefresh = Shared(value: lastRefresh)
    let store = TestStore(initialState: state) { ArchiveListFeature() } withDependencies: {
        $0.appDatabase = database
    }
    store.exhaustivity = .off
    store.timeout = .seconds(5)
    return store
}

private func makeTagRefreshDatabase(writer: DatabaseQueue? = nil) throws -> AppDatabase {
    let database = try AppDatabase(writer ?? DatabaseQueue())
    var tag = TagItem(tag: "artist:original", count: 10)
    try database.saveTag(tagItem: &tag)
    return database
}

private func stubTagRefresh(
    statusCode: Int32 = 200,
    expectedHideExcludedNamespaces: String? = "true",
    onRequest: @escaping @Sendable () -> Void = {}
) {
    let tagsPayload = if expectedHideExcludedNamespaces == "true" {
        """
        [
          {"namespace":"","text":"artbook","weight":"5"},
          {"namespace":"artist","text":"blocked","weight":"invalid"}
        ]
        """
    } else {
        """
        [
          {"namespace":"","text":"artbook","weight":"5"},
          {"namespace":"artist","text":"blocked","weight":"invalid"},
          {"namespace":"date_added","text":"123","weight":"1"},
          {"namespace":"source","text":"example","weight":"1"}
        ]
        """
    }
    stub(condition: isHost("localhost") && isPath("/api/database/stats")) { @Sendable request in
        onRequest()
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer YXBpS2V5")
        let queryItems = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
        let actualParam = queryItems?.first { $0.name == "hide_excluded_namespaces" }?.value
        XCTAssertEqual(actualParam, expectedHideExcludedNamespaces)
        return HTTPStubsResponse(
            data: Data(tagsPayload.utf8),
            statusCode: statusCode, headers: ["Content-Type": "application/json"]
        )
    }
    stub(condition: isHost("localhost") && isPath("/api/search")) { @Sendable _ in
        HTTPStubsResponse(
            data: Data(#"{"data":[],"recordsFiltered":0,"recordsTotal":0}"#.utf8),
            statusCode: 200, headers: ["Content-Type": "application/json"]
        )
    }
}

final class DatabaseSettingsFeatureTests: LANreaderTestCase {
    @MainActor
    func testClearDatabaseDeletesTagsResetsLastTagRefreshAndAllowsImmediateTagReload() async throws {
        try await configureTestServer()
        stubTagRefresh()
        let database = try makeTagRefreshDatabase()
        let expectedSize = try formattedDatabaseSize(database)

        let settingsState = DatabaseSettingsFeature.State()
        let recentRefresh = Date().timeIntervalSince1970
        settingsState.$lastTagRefresh.withLock { $0 = recentRefresh }
        defer { settingsState.$lastTagRefresh.withLock { $0 = 0 } }

        let store = TestStore(initialState: settingsState) {
            DatabaseSettingsFeature()
        } withDependencies: {
            $0.appDatabase = database
        }
        store.timeout = .seconds(5)

        await store.send(.clearDatabase) {
            $0.$lastTagRefresh.withLock { $0 = 0 }
        }
        await store.receive(.setDatabaseSize) {
            $0.size = expectedSize
        }

        XCTAssertTrue(try database.popularTag().isEmpty)
        XCTAssertEqual(store.state.lastTagRefresh, 0)

        let archiveState = ArchiveListFeature.State(
            filter: SearchFilter(category: nil, filter: nil),
            loadOnAppear: false,
            currentTab: .library
        )
        archiveState.$paginateArchiveList = Shared(value: true)
        archiveState.$searchSort = Shared(value: SearchSort.dateAdded.rawValue)
        archiveState.$searchSortOrder = Shared(value: SearchSortOrder.desc.rawValue)
        archiveState.$hideRead = Shared(value: false)

        let archiveStore = TestStore(initialState: archiveState) {
            ArchiveListFeature()
        } withDependencies: {
            $0.appDatabase = database
        }
        archiveStore.exhaustivity = .off
        archiveStore.timeout = .seconds(5)

        await archiveStore.send(.load)
        await archiveStore.receive(.tagsRefreshed)
        await archiveStore.finish()

        XCTAssertEqual(try database.popularTag().map(\.tag), ["artbook", "artist:blocked"])
        XCTAssertGreaterThan(archiveStore.state.lastTagRefresh, 0)
    }

    @MainActor
    func testClearDatabaseFailureKeepsTagsAndLastTagRefresh() async throws {
        let writer = try DatabaseQueue()
        let database = try makeTagRefreshDatabase(writer: writer)
        try await writer.write { database in
            try database.execute(sql: """
                CREATE TEMP TRIGGER fail_tag_delete BEFORE DELETE ON tag
                BEGIN SELECT RAISE(ABORT, 'test delete failure'); END
                """)
        }
        let expectedSize = try formattedDatabaseSize(database)

        let settingsState = DatabaseSettingsFeature.State()
        let recentRefresh = Date().timeIntervalSince1970
        settingsState.$lastTagRefresh.withLock { $0 = recentRefresh }
        defer { settingsState.$lastTagRefresh.withLock { $0 = 0 } }

        let store = TestStore(initialState: settingsState) {
            DatabaseSettingsFeature()
        } withDependencies: {
            $0.appDatabase = database
        }
        store.timeout = .seconds(5)

        await store.send(.clearDatabase)
        await store.receive(.setDatabaseSize) {
            $0.size = expectedSize
        }

        XCTAssertEqual(try database.popularTag().map(\.tag), ["artist:original"])
        XCTAssertEqual(store.state.lastTagRefresh, recentRefresh)
    }

    @MainActor
    func testSetDatabaseSizeFormatsSizeAndHandlesDatabaseError() async throws {
        let writer = try DatabaseQueue()
        let database = try makeTagRefreshDatabase(writer: writer)
        let expectedSize = try formattedDatabaseSize(database)

        let store = TestStore(initialState: DatabaseSettingsFeature.State()) {
            DatabaseSettingsFeature()
        } withDependencies: {
            $0.appDatabase = database
        }

        await store.send(.setDatabaseSize) {
            $0.size = expectedSize
        }

        try writer.close()
        await store.send(.setDatabaseSize) {
            $0.size = String(localized: "settings.database.error")
        }
    }

    private func formattedDatabaseSize(_ database: AppDatabase) throws -> String {
        let dbSize = try XCTUnwrap(try database.databaseSize())
        let bcf = ByteCountFormatter()
        bcf.allowedUnits = [.useMB]
        return bcf.string(fromByteCount: Int64(dbSize))
    }
}
