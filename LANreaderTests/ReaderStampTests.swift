import XCTest
import ComposableArchitecture
import OHHTTPStubs
import OHHTTPStubsSwift
import os
@testable import LANreader

final class ReaderStampPositioningTests: LANreaderTestCase {
    func testStampPositionParsesNormalizedCoordinates() throws {
        let position = try XCTUnwrap(ArchiveStampPosition(rawValue: " 12.5,100 "))
        XCTAssertEqual(position.horizontalPercentage, 12.5)
        XCTAssertEqual(position.verticalPercentage, 100)
        XCTAssertNotNil(ArchiveStampPosition(rawValue: "0,0"))
        XCTAssertNil(ArchiveStampPosition(rawValue: "-1,50"))
        XCTAssertNil(ArchiveStampPosition(rawValue: "50,101"))
        XCTAssertNil(ArchiveStampPosition(rawValue: "not-a-position"))
    }

    func testStampPositioningMapsStampsOntoSplitPageHalves() {
        let leftPosition = ArchiveStampPosition(rawValue: "25,30")!
        let rightPosition = ArchiveStampPosition(rawValue: "75,30")!

        XCTAssertEqual(
            StampOverlayPositioning.displayedPosition(leftPosition, pageMode: .left),
            ArchiveStampPosition(rawValue: "50,30")
        )
        XCTAssertNil(StampOverlayPositioning.displayedPosition(rightPosition, pageMode: .left))
        XCTAssertEqual(
            StampOverlayPositioning.displayedPosition(rightPosition, pageMode: .right),
            ArchiveStampPosition(rawValue: "50,30")
        )
        XCTAssertNil(StampOverlayPositioning.displayedPosition(leftPosition, pageMode: .right))
    }

    func testStampPositioningMapsLongPressToSourceCoordinates() {
        let imageSize = CGSize(width: 1_000, height: 500)
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 400)
        let point = CGPoint(x: 100, y: 150)

        XCTAssertEqual(
            StampOverlayPositioning.sourcePosition(
                at: point,
                pageMode: .normal,
                imageSize: imageSize,
                in: bounds
            ),
            ArchiveStampPosition(rawValue: "25,25")
        )
        XCTAssertNil(
            StampOverlayPositioning.sourcePosition(
                at: CGPoint(x: 100, y: 50),
                pageMode: .normal,
                imageSize: imageSize,
                in: bounds
            )
        )
    }

    func testStampPositioningMapsSplitLongPressToSourceCoordinates() {
        let imageSize = CGSize(width: 1_000, height: 500)
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 400)
        let point = CGPoint(x: 100, y: 150)

        XCTAssertEqual(
            StampOverlayPositioning.sourcePosition(
                at: point,
                pageMode: .left,
                imageSize: imageSize,
                in: bounds
            ),
            ArchiveStampPosition(rawValue: "12.5,25")
        )
        XCTAssertEqual(
            StampOverlayPositioning.sourcePosition(
                at: point,
                pageMode: .right,
                imageSize: imageSize,
                in: bounds
            ),
            ArchiveStampPosition(rawValue: "62.5,25")
        )
    }
}

final class ReaderStampTests: LANreaderTestCase {
    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: SettingsKey.lanraragiUrl)
        UserDefaults.standard.removeObject(forKey: SettingsKey.lanraragiApiKey)
        HTTPStubs.removeAllStubs()
        super.tearDown()
    }

    @MainActor
    func testCreateStampUsesSourcePageAndEmitsCreatedDelegate() async throws {
        try await configureTestServer()
        let position = ArchiveStampPosition(rawValue: "25,30")!
        let stamp = ArchiveStamp(id: "created-stamp", position: position.rawValue, content: "New comment")
        stubAddArchiveStamp(archiveId: "source", page: 4, content: "New comment", position: "25.0,30.0")
        stubArchiveStamps(archiveId: "source", page: 4, stamps: [stamp])

        let target = StampCreationTarget(sourceArchiveId: "source", sourcePageNumber: 4, position: position)
        let store = makeStampTestStore(initialState: ReaderStampFeature.State())

        await store.send(.creationRequested(target: target)) {
            $0.mutation = .creating(target: target, text: "")
        }
        await store.send(.textChanged("  New comment\n")) {
            $0.mutation = .creating(target: target, text: "  New comment\n")
        }
        await store.send(.confirmMutation) {
            $0.mutation = .submitting
        }
        await store.receive(.created(target: target, stamp: stamp, refreshedStamps: [stamp])) {
            $0.mutation = .idle
        }
        await store.receive(.delegate(.created(target: target, stamp: stamp, refreshedStamps: [stamp])))
    }

    @MainActor
    func testCreatedStampEmitsNilRefreshedStampsWhenRefreshFails() async throws {
        try await configureTestServer()
        let position = ArchiveStampPosition(rawValue: "25,30")!
        let stamp = ArchiveStamp(id: "created-stamp", position: position.rawValue, content: "New comment")
        stubAddArchiveStamp(archiveId: "archive", page: 1, content: "New comment", position: "25.0,30.0")
        stubArchiveStampsFailure(archiveId: "archive", page: 1, statusCode: 500)

        let target = StampCreationTarget(sourceArchiveId: "archive", sourcePageNumber: 1, position: position)
        let store = makeStampTestStore(initialState: ReaderStampFeature.State())

        await store.send(.creationRequested(target: target)) {
            $0.mutation = .creating(target: target, text: "")
        }
        await store.send(.textChanged("New comment")) {
            $0.mutation = .creating(target: target, text: "New comment")
        }
        await store.send(.confirmMutation) {
            $0.mutation = .submitting
        }
        await store.receive(.created(target: target, stamp: stamp, refreshedStamps: nil)) {
            $0.mutation = .idle
        }
        await store.receive(.delegate(.created(target: target, stamp: stamp, refreshedStamps: nil)))
    }

    @MainActor
    func testEditStampUpdatesExistingStampAndEmitsUpdatedDelegate() async throws {
        try await configureTestServer()
        let stamp = ArchiveStamp(id: "stamp", position: "25,30", content: "Original text")
        stubUpdateArchiveStamp(stampId: "stamp", content: "Updated text")
        let target = StampEditingTarget(stampId: "stamp", sourceArchiveId: "archive", sourcePageNumber: 1)
        let store = makeStampTestStore(initialState: ReaderStampFeature.State())

        await store.send(.editingRequested(target: target, content: stamp.content)) {
            $0.mutation = .editing(target: target, text: "Original text")
        }
        await store.send(.textChanged("  Updated text\n")) {
            $0.mutation = .editing(target: target, text: "  Updated text\n")
        }
        await store.send(.confirmMutation) {
            $0.mutation = .submitting
        }
        await store.receive(.updated(target: target, content: "Updated text")) {
            $0.mutation = .idle
        }
        await store.receive(.delegate(.updated(target: target, content: "Updated text")))
    }

    @MainActor
    func testDeleteStampRemovesExistingStampAndEmitsDeletedDelegate() async throws {
        try await configureTestServer()
        let stamp = ArchiveStamp(id: "stamp", position: "25,30", content: "Delete me")
        stubDeleteArchiveStamp(stampId: "stamp")
        let target = StampEditingTarget(stampId: "stamp", sourceArchiveId: "archive", sourcePageNumber: 1)
        let store = makeStampTestStore(initialState: ReaderStampFeature.State())

        await store.send(.editingRequested(target: target, content: stamp.content)) {
            $0.mutation = .editing(target: target, text: "Delete me")
        }
        await store.send(.confirmDeletion) {
            $0.mutation = .submitting
        }
        await store.receive(.deleted(target: target)) {
            $0.mutation = .idle
        }
        await store.receive(.delegate(.deleted(target: target)))
    }

    @MainActor
    func testCreateStampFailureRestoresDraft() async throws {
        try await configureTestServer()
        let position = ArchiveStampPosition(rawValue: "25,30")!
        stubAddArchiveStamp(
            archiveId: "archive",
            page: 1,
            content: "Keep this text",
            position: position.rawValue,
            success: 0
        )
        let target = StampCreationTarget(sourceArchiveId: "archive", sourcePageNumber: 1, position: position)
        let store = makeStampTestStore(initialState: ReaderStampFeature.State())

        await store.send(.creationRequested(target: target)) {
            $0.mutation = .creating(target: target, text: "")
        }
        await store.send(.textChanged("  Keep this text\n")) {
            $0.mutation = .creating(target: target, text: "  Keep this text\n")
        }
        await store.send(.confirmMutation) {
            $0.mutation = .submitting
        }
        await store.receive(.creationFailed(target: target, content: "  Keep this text\n")) {
            $0.mutation = .creating(target: target, text: "  Keep this text\n")
        }
        await store.receive(.delegate(.errorOccurred(String(localized: "archive.reader.stamp.add.failed"))))
    }

    @MainActor
    func testEditStampFailureRestoresDraft() async throws {
        try await configureTestServer()
        let stamp = ArchiveStamp(id: "stamp", position: "25,30", content: "Original text")
        stubUpdateArchiveStamp(stampId: "stamp", content: "Keep edit", success: 0)
        let target = StampEditingTarget(stampId: "stamp", sourceArchiveId: "archive", sourcePageNumber: 1)
        let store = makeStampTestStore(initialState: ReaderStampFeature.State())

        await store.send(.editingRequested(target: target, content: stamp.content)) {
            $0.mutation = .editing(target: target, text: "Original text")
        }
        await store.send(.textChanged("  Keep edit\n")) {
            $0.mutation = .editing(target: target, text: "  Keep edit\n")
        }
        await store.send(.confirmMutation) {
            $0.mutation = .submitting
        }
        await store.receive(.updateFailed(target: target, content: "  Keep edit\n")) {
            $0.mutation = .editing(target: target, text: "  Keep edit\n")
        }
        await store.receive(.delegate(.errorOccurred(String(localized: "archive.reader.stamp.update.failed"))))
    }

    @MainActor
    func testDeleteStampFailureRestoresEditor() async throws {
        try await configureTestServer()
        let stamp = ArchiveStamp(id: "stamp", position: "25,30", content: "Keep stamp")
        stubDeleteArchiveStamp(stampId: "stamp", success: 0)
        let target = StampEditingTarget(stampId: "stamp", sourceArchiveId: "archive", sourcePageNumber: 1)
        let store = makeStampTestStore(initialState: ReaderStampFeature.State())

        await store.send(.editingRequested(target: target, content: stamp.content)) {
            $0.mutation = .editing(target: target, text: "Keep stamp")
        }
        await store.send(.confirmDeletion) {
            $0.mutation = .submitting
        }
        await store.receive(.deleteFailed(target: target, content: "Keep stamp")) {
            $0.mutation = .editing(target: target, text: "Keep stamp")
        }
        await store.receive(.delegate(.errorOccurred(String(localized: "archive.reader.stamp.delete.failed"))))
    }

    @MainActor
    func testUnsupportedServerAndConflictingDraftRejectStampMutations() async {
        let createTarget = StampCreationTarget(
            sourceArchiveId: "archive",
            sourcePageNumber: 1,
            position: ArchiveStampPosition(rawValue: "50,50")!
        )
        let editTarget = StampEditingTarget(stampId: "stamp", sourceArchiveId: "archive", sourcePageNumber: 1)

        var unsupportedState = ReaderStampFeature.State()
        unsupportedState.supported = false
        let unsupportedStore = makeStampTestStore(initialState: unsupportedState)
        await unsupportedStore.send(.creationRequested(target: createTarget))
        await unsupportedStore.send(.editingRequested(target: editTarget, content: "Note"))

        var busyState = ReaderStampFeature.State()
        busyState.mutation = .submitting
        let busyStore = makeStampTestStore(initialState: busyState)
        await busyStore.send(.creationRequested(target: createTarget))
        await busyStore.send(.editingRequested(target: editTarget, content: "Note"))
        await busyStore.send(.cancelMutation)
        XCTAssertEqual(busyStore.state.mutation, .submitting)

        let store = makeStampTestStore(initialState: ReaderStampFeature.State())
        await store.send(.creationRequested(target: createTarget)) {
            $0.mutation = .creating(target: createTarget, text: "")
        }
        await store.send(.creationRequested(target: createTarget))
        await store.send(.editingRequested(target: editTarget, content: "Note"))
    }

    @MainActor
    func testUnsupportedServerResetsDraft() async {
        let target = StampCreationTarget(
            sourceArchiveId: "archive",
            sourcePageNumber: 1,
            position: ArchiveStampPosition(rawValue: "50,50")!
        )
        var initialState = ReaderStampFeature.State()
        initialState.mutation = .creating(target: target, text: "draft")
        initialState.loadState = .loading
        let store = makeStampTestStore(initialState: initialState)

        await store.send(.supportResolved(false)) {
            $0.supported = false
            $0.loadState = .idle
            $0.mutation = .idle
        }
    }

    @MainActor
    func testCancellingStampCreationDoesNotEmitFailure() async throws {
        try await configureTestServer()
        let position = ArchiveStampPosition(rawValue: "25,30")!
        stubAddArchiveStamp(
            archiveId: "archive",
            page: 1,
            content: "Comment",
            position: "25.0,30.0",
            requestDelay: 0.5
        )
        let target = StampCreationTarget(sourceArchiveId: "archive", sourcePageNumber: 1, position: position)
        var initialState = ReaderStampFeature.State()
        initialState.mutation = .creating(target: target, text: "Comment")
        let store = makeStampTestStore(initialState: initialState)

        await store.send(.confirmMutation) {
            $0.mutation = .submitting
        }
        await Task.yield()
        await store.send(.supportResolved(false)) {
            $0.supported = false
            $0.mutation = .idle
        }
        await store.finish()
    }

    @MainActor
    func testLoadStampsFetchesOnlyStampedPagesAndMarksLoaded() async throws {
        try await configureTestServer()
        let stamp = ArchiveStamp(id: "stamp", position: "12,34", content: "Comment")
        stubArchiveStampedPages(archiveId: "one", pages: ["2"])
        stubArchiveStampedPages(archiveId: "two", pages: [])
        stubArchiveStamps(archiveId: "one", page: 2, stamps: [stamp])
        let store = makeStampTestStore(initialState: ReaderStampFeature.State())

        await store.send(.loadStamps(["one", "two", "one"])) {
            $0.loadState = .loading
        }
        await store.receive(.pageStampsLoaded(sourceArchiveId: "one", sourcePageNumber: 2, stamps: [stamp]))
        await store.receive(.delegate(.pageStampsLoaded(
            sourceArchiveId: "one", sourcePageNumber: 2, stamps: [stamp]
        )))
        await store.receive(.stampsLoadFinished(succeeded: true)) {
            $0.loadState = .loaded
        }
        await store.send(.loadStamps(["one", "two"]))
    }

    @MainActor
    func testLoadStamps404StopsRemainingAndMarksUnsupported() async throws {
        try await configureTestServer()
        let secondCalled = OSAllocatedUnfairLock(initialState: false)
        stubArchiveStampedPagesFailure(archiveId: "one", statusCode: 404)
        stub(condition: isHost("localhost") && isPath("/api/archives/two/stamps")) { @Sendable _ in
            secondCalled.withLock { $0 = true }
            return HTTPStubsResponse(jsonObject: ["result": []], statusCode: 200, headers: nil)
        }
        let store = makeStampTestStore(initialState: ReaderStampFeature.State())

        await store.send(.loadStamps(["one", "two"])) {
            $0.loadState = .loading
        }
        await store.receive(.supportResolved(false)) {
            $0.supported = false
            $0.loadState = .idle
        }
        XCTAssertFalse(secondCalled.withLock { $0 })
    }

    @MainActor
    func testLoadStampsTransientFailureAllowsRetry() async throws {
        try await configureTestServer()
        let stamp = ArchiveStamp(id: "stamp", position: "12,34", content: "Comment")
        stubArchiveStampedPagesFailure(archiveId: "one", statusCode: 500)
        stubArchiveStampedPages(archiveId: "two", pages: ["3"])
        stubArchiveStamps(archiveId: "two", page: 3, stamps: [stamp])
        let store = makeStampTestStore(initialState: ReaderStampFeature.State())

        await store.send(.loadStamps(["one", "two"])) { $0.loadState = .loading }
        await store.receive(.pageStampsLoaded(sourceArchiveId: "two", sourcePageNumber: 3, stamps: [stamp]))
        await store.receive(.delegate(.pageStampsLoaded(
            sourceArchiveId: "two", sourcePageNumber: 3, stamps: [stamp]
        )))
        await store.receive(.stampsLoadFinished(succeeded: false)) { $0.loadState = .idle }

        stubArchiveStampedPages(archiveId: "one", pages: [])
        await store.send(.loadStamps(["one", "two"])) { $0.loadState = .loading }
        await store.receive(.pageStampsLoaded(sourceArchiveId: "two", sourcePageNumber: 3, stamps: [stamp]))
        await store.receive(.delegate(.pageStampsLoaded(
            sourceArchiveId: "two", sourcePageNumber: 3, stamps: [stamp]
        )))
        await store.receive(.stampsLoadFinished(succeeded: true)) {
            $0.loadState = .loaded
        }
    }
}

@MainActor
private func makeStampTestStore(
    initialState: @autoclosure () -> ReaderStampFeature.State
) -> TestStoreOf<ReaderStampFeature> {
    let store = TestStore(initialState: initialState()) {
        ReaderStampFeature()
    }
    store.timeout = .seconds(5)
    return store
}

private func stubArchiveStampedPages(archiveId: String, pages: [String]) {
    let responseData = (try? JSONSerialization.data(withJSONObject: ["result": pages])) ?? Data()
    stub(condition: isHost("localhost")
            && isPath("/api/archives/\(archiveId)/stamps")
            && isMethodGET()
            && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { @Sendable _ in
        HTTPStubsResponse(data: responseData, statusCode: 200, headers: ["Content-Type": "application/json"])
    }
}

private func stubArchiveStampedPagesFailure(archiveId: String, statusCode: Int32) {
    stub(condition: isHost("localhost")
            && isPath("/api/archives/\(archiveId)/stamps")
            && isMethodGET()
            && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { @Sendable _ in
        HTTPStubsResponse(
            data: Data("{\"error\":\"stamped pages unavailable\"}".utf8),
            statusCode: statusCode,
            headers: ["Content-Type": "application/json"]
        )
    }
}

private func stubArchiveStamps(
    archiveId: String,
    page: Int,
    stamps: [ArchiveStamp] = [
        ArchiveStamp(id: "stamp", position: "12,34", content: "Comment")
    ]
) {
    let response = [
        "result": stamps.map { stamp in
            [
                "id": stamp.id as Any,
                "position": stamp.position,
                "content": stamp.content
            ]
        }
    ]
    let responseData = (try? JSONSerialization.data(withJSONObject: response)) ?? Data()

    stub(condition: isHost("localhost")
            && isPath("/api/archives/\(archiveId)/stamps/\(page)")
            && isMethodGET()
            && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { @Sendable _ in
        HTTPStubsResponse(
            data: responseData,
            statusCode: 200,
            headers: ["Content-Type": "application/json"]
        )
    }
}

private func stubArchiveStampsFailure(archiveId: String, page: Int, statusCode: Int32) {
    stub(condition: isHost("localhost")
            && isPath("/api/archives/\(archiveId)/stamps/\(page)")
            && isMethodGET()
            && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { @Sendable _ in
        HTTPStubsResponse(
            data: Data("{\"error\":\"stamps unavailable\"}".utf8),
            statusCode: statusCode,
            headers: ["Content-Type": "application/json"]
        )
    }
}

private func stubAddArchiveStamp(
    archiveId: String,
    page: Int,
    content: String,
    position: String,
    success: Int = 1,
    requestDelay: TimeInterval = 0
) {
    stub(condition: isHost("localhost")
            && isPath("/api/archives/\(archiveId)/stamps/\(page)")
            && containsQueryParams([
                "content": content,
                "position": position
            ])
            && isMethodPUT()
            && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { @Sendable _ in
        HTTPStubsResponse(
            data: Data("""
            {
              "operation": "add_stamp",
              "stamp_id": "created-stamp",
              "success": \(success)
            }
            """.utf8),
            statusCode: 200,
            headers: ["Content-Type": "application/json"]
        )
        .requestTime(requestDelay, responseTime: 0)
    }
}

private func stubUpdateArchiveStamp(stampId: String, content: String, success: Int = 1) {
    stub(condition: isHost("localhost")
            && isPath("/api/stamps/\(stampId)")
            && containsQueryParams(["content": content])
            && isMethodPUT()
            && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { @Sendable _ in
        HTTPStubsResponse(
            data: Data("""
            {
              "operation": "update_stamp",
              "success": \(success)
            }
            """.utf8),
            statusCode: 200,
            headers: ["Content-Type": "application/json"]
        )
    }
}

private func stubDeleteArchiveStamp(stampId: String, success: Int = 1) {
    stub(condition: isHost("localhost")
            && isPath("/api/stamps/\(stampId)")
            && isMethodDELETE()
            && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { @Sendable _ in
        HTTPStubsResponse(
            data: Data("""
            {
              "operation": "delete_stamp",
              "success": \(success)
            }
            """.utf8),
            statusCode: 200,
            headers: ["Content-Type": "application/json"]
        )
    }
}
