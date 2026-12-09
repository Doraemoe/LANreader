import XCTest
import ComposableArchitecture
import GRDB
import OHHTTPStubs
import OHHTTPStubsSwift
import os
import UIKit.UIGestureRecognizerSubclass
@testable import LANreader

// swiftlint:disable type_body_length file_length

final class ArchiveReaderFeatureTests: LANreaderTestCase {
    override func setUp() async throws {
        try await super.setUp()
        try? FileManager.default.removeItem(at: sliderPreviewsDirectory())
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: sliderPreviewsDirectory())
        UserDefaults.standard.removeObject(forKey: SettingsKey.readDirection)
        UserDefaults.standard.removeObject(forKey: SettingsKey.disablePageFlipAnimation)
        UserDefaults.standard.removeObject(forKey: SettingsKey.doublePageLayout)
        UserDefaults.standard.removeObject(forKey: SettingsKey.automaticPageLayout)
        UserDefaults.standard.removeObject(forKey: SettingsKey.fitPageWidth)
        UserDefaults.standard.removeObject(forKey: SettingsKey.showStamps)
        UserDefaults.standard.removeObject(forKey: SettingsKey.autoPageInterval)
        UserDefaults.standard.removeObject(forKey: SettingsKey.splitWideImage)
        UserDefaults.standard.removeObject(forKey: SettingsKey.splitPiorityLeft)
        UserDefaults.standard.removeObject(forKey: SettingsKey.restartFinished)
        UserDefaults.standard.removeObject(forKey: SettingsKey.serverProgress)
        UserDefaults.standard.removeObject(forKey: SettingsKey.lanraragiUrl)
        UserDefaults.standard.removeObject(forKey: SettingsKey.lanraragiApiKey)
        HTTPStubs.removeAllStubs()
        super.tearDown()
    }

    @MainActor
    func testReadSettingsEnablingSplitDisablesDoublePageLayout() async {
        configureReaderDefaults(doublePageLayout: true)
        let store = TestStore(initialState: ReadSettingsFeature.State()) {
            ReadSettingsFeature()
        }

        await store.send(.splitWideImageChanged(true)) {
            $0.$splitWideImage.withLock { $0 = true }
            $0.$doublePageLayout.withLock { $0 = false }
        }
    }

    @MainActor
    func testReadSettingsDisablingSplitKeepsPriority() async {
        configureReaderDefaults(
            splitWideImage: true,
            splitPiorityLeft: true
        )
        let store = TestStore(initialState: ReadSettingsFeature.State()) {
            ReadSettingsFeature()
        }

        await store.send(.splitWideImageChanged(false)) {
            $0.$splitWideImage.withLock { $0 = false }
        }
    }

    @MainActor
    func testReadSettingsPageFlipAnimationToggleUpdatesReader() {
        configureReaderDefaults()
        let settingsStore = Store(initialState: ReadSettingsFeature.State()) {
            ReadSettingsFeature()
        }
        let readerStore = Store(initialState: makeState()) {
            ArchiveReaderFeature()
        }
        defer {
            settingsStore.$disablePageFlipAnimation.withLock { $0 = false }
        }

        // Page flips animate by default in both places that read the setting.
        XCTAssertFalse(settingsStore.disablePageFlipAnimation)
        XCTAssertFalse(readerStore.disablePageFlipAnimation)
        settingsStore.$disablePageFlipAnimation.withLock { $0 = true }

        XCTAssertTrue(ReadSettingsFeature.State().disablePageFlipAnimation)
        XCTAssertTrue(readerStore.disablePageFlipAnimation)
    }

    @MainActor
    func testToggleStampsVisibility() async {
        let state = makeState()
        state.$showStamps = Shared(value: false)
        let store = makeTestStore(initialState: state)

        await store.send(.toggleStampsVisibility) {
            $0.$showStamps.withLock { $0 = true }
        }
    }

    @MainActor
    func testUnsupportedServerDisablesStampControlsWithoutChangingPreference() async {
        var state = makeState()
        state.$showStamps = Shared(value: true)
        state.stamp.supported = false
        var page = PageFeature.State(archiveId: "archive", pageId: "1", pageNumber: 1)
        page.loadState = .loaded()
        state.pages = [page]
        let store = makeTestStore(initialState: state)

        XCTAssertFalse(store.state.canUseStamps)
        XCTAssertFalse(store.state.shouldShowStamps)
        await store.send(.toggleStampsVisibility)
        await store.send(.createStampRequested(
            pageId: page.id,
            position: ArchiveStampPosition(rawValue: "50,50")!
        ))
        XCTAssertTrue(store.state.showStamps)
        XCTAssertNil(store.state.stamp.creationTarget)
    }

    @MainActor
    func testOpeningReaderWithUnknownCapabilitiesDoesNotCheckServerVersion() async throws {
        configureReaderDefaults()
        let infoRequests = OSAllocatedUnfairLock(initialState: 0)
        stub(condition: isHost("localhost")) { @Sendable _ in
            HTTPStubsResponse(data: Data(), statusCode: 404, headers: nil)
        }
        stub(condition: isHost("localhost") && isPath("/api/info")) { @Sendable _ in
            infoRequests.withLock { $0 += 1 }
            return HTTPStubsResponse(error: URLError(.timedOut))
        }
        stub(condition: isHost("localhost") && isPath("/api/archives/archive/files") && isMethodGET()) { @Sendable _ in
            HTTPStubsResponse(
                data: Data(#"{"pages":["./api/archives/archive/page?path=1.jpg"]}"#.utf8),
                statusCode: 200,
                headers: ["Content-Type": "application/json"]
            )
        }
        let service = LANraragiService(
            connection: ServerConnection(url: "https://localhost", apiKey: "apiKey")
        )
        let database = try makeInMemoryDatabase()
        let store = makeTestStore(initialState: makeState()) {
            $0.lanraragiService = service
            $0.appDatabase = database
        }
        store.exhaustivity = .off

        await store.send(.extractArchive)
        await store.receive(.stamp(.supportResolved(nil)))
        await store.receive(.chapter(.mutationSupportResolved(nil)))
        await store.receive(\.finishExtracting)
        await finishSliderPreviewPrefetch(store)

        XCTAssertEqual(infoRequests.withLock { $0 }, 0)
        XCTAssertEqual(store.state.pages.count, 1)
        XCTAssertTrue(store.state.canUseStamps)
    }

    @MainActor
    func testUnsupportedServerKeepsChaptersReadOnly() async {
        configureReaderDefaults()
        let chapter = ArchiveChapter(name: "Opening", page: 1)
        var state = makeState(allArchives: [makeArchive(toc: [chapter])])
        state.pages = [PageFeature.State(archiveId: "archive", pageId: "1", pageNumber: 1)]
        state.chapter.mutationsSupported = false
        let store = makeTestStore(initialState: state)

        XCTAssertEqual(store.state.chapters, [chapter])
        XCTAssertFalse(store.state.canAddChapter)
        XCTAssertTrue(store.state.editableChapterPages.isEmpty)

        await store.send(.addChapterTapped)
        await store.send(.editChapterTapped(chapter.page))
        await store.send(.chapterSelected(chapter.page))
        await store.receive(.requestJump(0, source: .chapter)) {
            $0.scrollRequest = makeScrollRequest(
                id: 0,
                targetPageIndex: 0,
                source: .chapter,
                animated: false
            )
        }
    }

    @MainActor
    func testCreateStampUsesSourcePageAndShowsRefreshedStamps() async throws {
        configureReaderDefaults()
        try await configureTestServer()

        let position = ArchiveStampPosition(rawValue: "25,30")!
        let stamp = ArchiveStamp(id: "created-stamp", position: position.rawValue, content: "New comment")
        // The exact value the server receives, rather than the app's own formatter.
        stubAddArchiveStamp(archiveId: "source", page: 4, content: "New comment", position: "25.0,30.0")
        stubArchiveStampedPages(archiveId: "source", pages: ["4"])
        stubArchiveStamps(archiveId: "source", page: 4, stamps: [stamp])

        var initialState = makeState(archiveId: "TANK_test")
        initialState.$showStamps = Shared(value: false)
        let splitPages = makeStampSiblingPages(
            archiveId: "TANK_test", pageId: "page", pageNumber: 8, source: ("source", 4)
        )
        let (page, siblingPage) = (splitPages[0], splitPages[1])
        initialState.pages = IdentifiedArray(uniqueElements: splitPages)
        let target = StampCreationTarget(sourceArchiveId: "source", sourcePageNumber: 4, position: position)
        let store = makeTestStore(initialState: initialState)

        await store.send(.createStampRequested(pageId: page.id, position: position))
        await store.receive(.stamp(.creationRequested(target: target))) {
            $0.stamp.creationTarget = target
        }
        await store.send(.stamp(.commentChanged("  New comment\n"))) { $0.stamp.comment = "  New comment\n" }
        store.exhaustivity = .off(showSkippedAssertions: false)
        await store.send(.stamp(.confirmCreation))
        await store.receive(\.stamp.delegate.created)
        await store.receive(.stamp(.stampsLoadFinished(succeeded: true)))
        store.exhaustivity = .on
        await store.finish()

        XCTAssertFalse(store.state.stamp.requestInFlight)
        XCTAssertNil(store.state.stamp.creationTarget)
        XCTAssertEqual(store.state.stamp.comment, "")
        XCTAssertEqual(store.state.pages[id: page.id]?.stamps, [stamp])
        XCTAssertEqual(store.state.pages[id: siblingPage.id]?.stamps, [stamp])
        XCTAssertTrue(store.state.showStamps)
    }

    /// The stamp was saved on the server, so it must still show even when reloading the page's
    /// stamps right after fails.
    @MainActor
    func testCreatedStampStillShowsWhenRefreshingStampsFails() async throws {
        configureReaderDefaults()
        try await configureTestServer()
        let position = ArchiveStampPosition(rawValue: "25,30")!
        let stamp = ArchiveStamp(id: "created-stamp", position: position.rawValue, content: "New comment")
        stubAddArchiveStamp(archiveId: "archive", page: 1, content: "New comment", position: "25.0,30.0")
        stubArchiveStampedPages(archiveId: "archive", pages: ["1"])
        stub(condition: isHost("localhost")
                && isPath("/api/archives/archive/stamps/1")
                && isMethodGET()) { @Sendable _ in
            HTTPStubsResponse(data: Data(), statusCode: 500, headers: nil)
        }
        var initialState = makeState(archiveId: "archive")
        var page = PageFeature.State(
            archiveId: "archive",
            pageId: "page",
            pageNumber: 1,
            pageMode: .normal,
            loadState: .loaded()
        )
        initialState.pages = [page]
        let recorder = NotificationBannerRecorder()
        let store = makeTestStore(initialState: initialState) {
            $0.notificationBanner = recorder.client
        }
        store.exhaustivity = .off(showSkippedAssertions: false)

        await store.send(.createStampRequested(pageId: page.id, position: position))
        await store.receive(\.stamp.creationRequested)
        await store.send(.stamp(.commentChanged("New comment")))
        await store.send(.stamp(.confirmCreation))
        await store.receive(\.stamp.created) {
            $0.stamp.requestInFlight = false
        }
        await store.receive(\.stamp.delegate.created) {
            $0.pages[id: page.id]?.stamps = [stamp]
        }
        await store.finish()
        XCTAssertEqual(store.state.pages[id: page.id]?.stamps, [stamp])
        XCTAssertTrue(recorder.errorMessages.isEmpty)
    }

    @MainActor
    func testAddChapterUsesCurrentSourcePageAndUpdatesTankoubonChapters() async throws {
        configureReaderDefaults()
        try await configureTestServer()

        let tankId = "TANK_test"
        let existingChapter = ArchiveChapter(name: "Earlier", page: 2)
        stubAddArchiveChapter(archiveId: "source", page: 4, title: "New chapter")
        var initialState = makeState(
            archiveId: tankId,
            allArchives: [makeArchive(id: tankId, toc: [existingChapter])]
        )
        initialState.pages = [
            PageFeature.State(
                archiveId: tankId, pageId: "page", pageNumber: 8,
                sourceArchiveId: "source", sourcePageNumber: 4
            )
        ]
        initialState.currentTankoubonDetails = makeTankoubonDetailsMetadata(tankId: tankId, toc: [existingChapter])
        let target = ChapterMutationTarget(
            readerArchiveId: tankId, readerPageNumber: 8,
            sourceArchiveId: "source", sourcePageNumber: 4
        )
        let chapters = [existingChapter, ArchiveChapter(name: "New chapter", page: 8)]
        let store = makeTestStore(initialState: initialState)

        await store.send(.addChapterTapped)
        await store.receive(.chapter(.creationRequested(target: target))) {
            $0.chapter.creationTarget = target
        }
        await store.send(.chapter(.titleChanged("  New chapter\n"))) {
            $0.chapter.title = "  New chapter\n"
        }
        await store.send(.chapter(.confirmMutation)) {
            $0.chapter.creationTarget = nil
            $0.chapter.title = ""
            $0.chapter.requestInFlight = true
        }
        await store.receive(.chapter(.saved(target: target, title: "New chapter"))) {
            $0.chapter.requestInFlight = false
        }
        await store.receive(.chapter(.delegate(.saved(target: target, title: "New chapter")))) {
            $0.allArchives[id: tankId]?.withLock { $0.toc = chapters }
            $0.currentTankoubonDetails?.toc = chapters
        }
    }

    @MainActor
    func testDeleteFirstPageTankoubonChapterRestoresAutomaticChapter() async throws {
        configureReaderDefaults()
        try await configureTestServer()

        let tankId = "TANK_test"
        let manualChapter = ArchiveChapter(name: "Manual", page: 3)
        let defaultChapter = ArchiveChapter(name: "Source", page: 3)
        stubDeleteArchiveChapter(archiveId: "source", page: 1)
        var initialState = makeState(
            archiveId: tankId,
            allArchives: [makeArchive(id: tankId, toc: [manualChapter])]
        )
        initialState.pages = [
            PageFeature.State(
                archiveId: tankId, pageId: "page", pageNumber: 3,
                sourceArchiveId: "source", sourcePageNumber: 1
            )
        ]
        var details = makeTankoubonDetailsMetadata(tankId: tankId, toc: [manualChapter])
        details.defaultChapters = [defaultChapter]
        initialState.currentTankoubonDetails = details
        let target = ChapterMutationTarget(
            readerArchiveId: tankId, readerPageNumber: 3,
            sourceArchiveId: "source", sourcePageNumber: 1
        )
        let store = makeTestStore(initialState: initialState)

        await store.send(.editChapterTapped(manualChapter.page))
        await store.receive(.chapter(.editingRequested(target: target, title: manualChapter.name))) {
            $0.chapter.editingTarget = target
            $0.chapter.title = manualChapter.name
        }
        await store.send(.chapter(.confirmDeletion)) {
            $0.chapter.editingTarget = nil
            $0.chapter.title = ""
            $0.chapter.requestInFlight = true
        }
        await store.receive(.chapter(.deleted(target: target))) {
            $0.chapter.requestInFlight = false
        }
        await store.receive(.chapter(.delegate(.deleted(target: target)))) {
            $0.allArchives[id: tankId]?.withLock { $0.toc = [defaultChapter] }
            $0.currentTankoubonDetails?.toc = [defaultChapter]
            $0.currentTankoubonDetails?.automaticChapterPages = [defaultChapter.page]
        }
        XCTAssertTrue(store.state.editableChapterPages.isEmpty)
    }

    @MainActor
    func testEditStampUpdatesExistingStampText() async throws {
        configureReaderDefaults()
        try await configureTestServer()

        let stamp = ArchiveStamp(id: "stamp", position: "25,30", content: "Original text")
        stubUpdateArchiveStamp(stampId: "stamp", content: "Updated text")
        var initialState = makeState()
        let splitPages = makeStampSiblingPages(
            archiveId: "archive", pageId: "1", pageNumber: 1, initialStamps: [stamp]
        )
        let (page, siblingPage) = (splitPages[0], splitPages[1])
        initialState.pages = IdentifiedArray(uniqueElements: splitPages)
        let target = StampEditingTarget(stampId: "stamp", sourceArchiveId: "archive", sourcePageNumber: 1)
        let store = makeTestStore(initialState: initialState)

        await store.send(.editStampRequested(pageId: page.id, stamp: stamp))
        await store.receive(.stamp(.editingRequested(target: target, content: stamp.content))) {
            $0.stamp.editingTarget = target
            $0.stamp.editText = "Original text"
        }
        await store.send(.stamp(.editTextChanged("  Updated text\n"))) { $0.stamp.editText = "  Updated text\n" }
        await store.send(.stamp(.confirmEditing)) {
            $0.stamp.editingTarget = nil
            $0.stamp.editText = ""
            $0.stamp.requestInFlight = true
        }
        await store.receive(.stamp(.updated(target: target, content: "Updated text"))) {
            $0.stamp.requestInFlight = false
        }
        await store.receive(.stamp(.delegate(.updated(target: target, content: "Updated text")))) {
            let updatedStamp = ArchiveStamp(id: "stamp", position: "25,30", content: "Updated text")
            $0.pages[id: page.id]?.stamps = [updatedStamp]
            $0.pages[id: siblingPage.id]?.stamps = [updatedStamp]
        }
    }

    @MainActor
    func testDeleteStampRemovesExistingStamp() async throws {
        configureReaderDefaults()
        try await configureTestServer()

        let stamp = ArchiveStamp(id: "stamp", position: "25,30", content: "Delete me")
        stubDeleteArchiveStamp(stampId: "stamp")
        var initialState = makeState()
        var page = PageFeature.State(archiveId: "archive", pageId: "1", pageNumber: 1)
        page.loadState = .loaded()
        page.stamps = [stamp]
        initialState.pages = [page]
        let target = StampEditingTarget(
            stampId: "stamp",
            sourceArchiveId: "archive",
            sourcePageNumber: 1
        )
        let store = makeTestStore(initialState: initialState)

        await store.send(.editStampRequested(pageId: page.id, stamp: stamp))
        await store.receive(.stamp(.editingRequested(target: target, content: stamp.content))) {
            $0.stamp.editingTarget = target
            $0.stamp.editText = "Delete me"
        }
        await store.send(.stamp(.confirmDeletion)) {
            $0.stamp.editingTarget = nil
            $0.stamp.editText = ""
            $0.stamp.requestInFlight = true
        }
        await store.receive(.stamp(.deleted(target: target))) {
            $0.stamp.requestInFlight = false
        }
        await store.receive(.stamp(.delegate(.deleted(target: target)))) {
            $0.pages[id: page.id]?.stamps = []
        }
    }

    @MainActor
    func testReaderKeepsCurrentPageWhenWidthChangesWithoutRotation() async throws {
        configureReaderDefaults()
        var initialState = makeState(progress: 1)
        initialState.pages = makeDisplayedPageStates(count: 25)
        let store = Store(initialState: initialState) {
            ArchiveReaderFeature()
        } withDependencies: {
            $0.continuousClock = ImmediateClock()
            $0.uuid = .incrementing
        }
        let controller = UIPageCollectionController(store: store)
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 382, height: 644)
        controller.view.layoutIfNeeded()
        await Task.yield()
        store.send(.requestJump(13, source: .initialRestore))
        controller.view.layoutIfNeeded()
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(controller.collectionView.contentOffset.x, 13 * 382, accuracy: 1)
        XCTAssertEqual(store.currentPageIndex, 13)

        controller.view.frame = CGRect(x: 0, y: 0, width: 466, height: 562)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        await Task.yield()
        await Task.yield()

        XCTAssertEqual(controller.collectionView.contentOffset.x, 13 * 466, accuracy: 1)
        XCTAssertEqual(store.currentPageIndex, 13)
    }

    @MainActor
    func testVerticalReaderKeepsTopPageProgressWhenWidthChanges() async throws {
        configureReaderDefaults(readDirection: .upDown)
        var initialState = makeState(progress: 1, readDirection: .upDown)
        initialState.pages = makeDisplayedPageStates(count: 25)
        let store = Store(initialState: initialState) {
            ArchiveReaderFeature()
        } withDependencies: {
            $0.continuousClock = ImmediateClock()
            $0.uuid = .incrementing
        }
        let controller = UIPageCollectionController(store: store)
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 382, height: 644)
        controller.view.layoutIfNeeded()
        await Task.yield()
        let collectionView = controller.collectionView!
        collectionView.collectionViewLayout.invalidateLayout()
        collectionView.layoutIfNeeded()
        let pagePath = IndexPath(row: 5, section: 0)
        let narrowFrame = try XCTUnwrap(collectionView.layoutAttributesForItem(at: pagePath)?.frame)
        collectionView.setContentOffset(CGPoint(x: 0, y: narrowFrame.minY + narrowFrame.height * 0.4), animated: false)
        collectionView.layoutIfNeeded()

        controller.view.frame = CGRect(x: 0, y: 0, width: 466, height: 562)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        await Task.yield()

        let wideFrame = try XCTUnwrap(collectionView.layoutAttributesForItem(at: pagePath)?.frame)
        XCTAssertGreaterThan(wideFrame.height, narrowFrame.height)
        XCTAssertEqual(collectionView.contentOffset.y, wideFrame.minY + wideFrame.height * 0.4, accuracy: 1)
    }

    @MainActor
    func testUIPageLongPressRequestsStampAtRenderedImagePosition() async throws {
        configureReaderDefaults()
        let imageURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("stamp-wide-\(UUID().uuidString).png")
        try makeReaderPageData(size: CGSize(width: 1_000, height: 500)).write(to: imageURL)
        defer { try? FileManager.default.removeItem(at: imageURL) }

        var initialState = makeState(progress: 1)
        var page = PageFeature.State(
            archiveId: "archive",
            pageId: "1",
            pageNumber: 1,
            pageMode: .normal,
            loadState: .loaded(imageURL)
        )
        initialState.pages = [page]

        let store = Store(initialState: initialState) {
            ArchiveReaderFeature()
        } withDependencies: {
            $0.continuousClock = ImmediateClock()
        }
        let controller = UIPageCollectionController(store: store)

        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        controller.view.layoutIfNeeded()
        await Task.yield()
        await Task.yield()
        controller.collectionView.layoutIfNeeded()

        let cell = try XCTUnwrap(controller.collectionView.visibleCells.first as? UIPageCell)
        // A 2:1 image fills the 320pt width and is 160pt tall, centred at y 160–320. A press at (80, 200)
        // is a quarter of the way across and down the image, not of the whole cell.
        XCTAssertEqual(disabledLongPressCount(in: cell), 0)
        cell.requestStampCreation(at: CGPoint(x: 80, y: 200))

        XCTAssertEqual(
            store.stamp.creationTarget,
            StampCreationTarget(
                sourceArchiveId: "archive",
                sourcePageNumber: 1,
                position: ArchiveStampPosition(rawValue: "25,25")!
            )
        )
    }

    @MainActor
    func testUIPageLongPressDoesNotRequestStampForUnsupportedServer() async throws {
        configureReaderDefaults()

        var initialState = makeState(progress: 1)
        initialState.stamp.supported = false
        var page = PageFeature.State(
            archiveId: "archive",
            pageId: "1",
            pageNumber: 1,
            pageMode: .normal,
            loadState: .loaded()
        )
        initialState.pages = [page]

        let store = Store(initialState: initialState) {
            ArchiveReaderFeature()
        } withDependencies: {
            $0.continuousClock = ImmediateClock()
        }
        let controller = UIPageCollectionController(store: store)

        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        controller.view.layoutIfNeeded()
        await Task.yield()
        await Task.yield()
        controller.collectionView.layoutIfNeeded()

        let cell = try XCTUnwrap(controller.collectionView.visibleCells.first as? UIPageCell)
        // The cell turns its own stamp long-press off; the supported-server test expects none disabled.
        XCTAssertEqual(disabledLongPressCount(in: cell), 1)
        cell.requestStampCreation(at: CGPoint(x: cell.bounds.midX, y: cell.bounds.midY))

        XCTAssertNil(store.stamp.creationTarget)
    }

    @MainActor
    func testUIStampMarkerLongPressIsWiredToEditing() async throws {
        configureReaderDefaults()

        let stamp = ArchiveStamp(id: "stamp", position: "50,50", content: "Editable")
        var initialState = makeState(progress: 1)
        initialState.$showStamps = Shared(value: true)
        var page = PageFeature.State(
            archiveId: "archive",
            pageId: "1",
            pageNumber: 1,
            pageMode: .normal,
            loadState: .loaded()
        )
        page.stamps = [stamp]
        initialState.pages = [page]

        let store = Store(initialState: initialState) {
            ArchiveReaderFeature()
        } withDependencies: {
            $0.continuousClock = ImmediateClock()
        }
        let controller = UIPageCollectionController(store: store)

        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        controller.view.layoutIfNeeded()
        await Task.yield()
        await Task.yield()
        controller.collectionView.layoutIfNeeded()

        let cell = try XCTUnwrap(controller.collectionView.visibleCells.first as? UIPageCell)
        let marker = try XCTUnwrap(stampMarker(in: cell, comment: "Editable"))
        XCTAssertTrue(marker.gestureRecognizers?.contains { $0 is UILongPressGestureRecognizer } == true)
        let expandedHitPoint = marker.convert(
            CGPoint(x: -5, y: marker.bounds.midY),
            to: cell
        )
        XCTAssertTrue(cell.hitTest(expandedHitPoint, with: nil) === marker)

        // Run the marker's own long-press handler, which looks the stamp up from the marker.
        let longPress = try XCTUnwrap(
            marker.gestureRecognizers?.compactMap { $0 as? UILongPressGestureRecognizer }.first
        )
        longPress.state = .began
        let overlay = try XCTUnwrap(marker.superview)
        _ = overlay.perform(NSSelectorFromString("handleStampLongPress:"), with: longPress)
        await Task.yield()

        XCTAssertEqual(
            store.stamp.editingTarget,
            StampEditingTarget(
                stampId: "stamp",
                sourceArchiveId: "archive",
                sourcePageNumber: 1
            )
        )
        XCTAssertEqual(store.stamp.editText, "Editable")
    }

    @MainActor
    func testUIPageCollectionShowsLoadsAndClearsStampComments() async throws {
        configureReaderDefaults()
        try await configureTestServer()
        stubArchiveStampedPages(archiveId: "archive", pages: ["1"])
        stubArchiveStamps(archiveId: "archive", page: 1)

        var initialState = makeState(progress: 1)
        initialState.$showStamps = Shared(value: false)
        var page = PageFeature.State(
            archiveId: "archive",
            pageId: "1",
            pageNumber: 1,
            pageMode: .normal,
            loadState: .loaded()
        )
        initialState.pages = [page]

        let store = Store(initialState: initialState) {
            ArchiveReaderFeature()
        } withDependencies: {
            $0.continuousClock = ImmediateClock()
        }
        let controller = UIPageCollectionController(store: store)

        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        controller.view.layoutIfNeeded()
        await Task.yield()
        await Task.yield()
        controller.collectionView.layoutIfNeeded()

        let cell = try XCTUnwrap(controller.collectionView.visibleCells.first as? UIPageCell)
        XCTAssertNil(stampMarker(in: cell, comment: "Comment"))

        await store.send(.toggleStampsVisibility).finish()
        await waitForStampsToLoad(store)
        controller.view.layoutIfNeeded()
        controller.collectionView.layoutIfNeeded()

        let renderedMarker = await waitForStampMarker(in: cell, comment: "Comment")
        let marker = try XCTUnwrap(renderedMarker)
        XCTAssertFalse(isEffectivelyHidden(marker))

        marker.sendActions(for: .touchUpInside)
        marker.superview?.layoutIfNeeded()
        let comment = try XCTUnwrap(stampComment(in: cell, text: "Comment"))
        XCTAssertFalse(isEffectivelyHidden(comment))

        await store.send(.toggleStampsVisibility).finish()
        XCTAssertTrue(isEffectivelyHidden(marker))
        XCTAssertTrue(isEffectivelyHidden(comment))

        cell.prepareForReuse()
        XCTAssertNil(cell.store)
        XCTAssertNil(stampMarker(in: cell, comment: "Comment"))
        XCTAssertNil(stampComment(in: cell, text: "Comment"))
    }

    func testReaderPageLayoutValidatedAspectRatio() {
        XCTAssertEqual(ReaderPageLayout.validatedAspectRatio(nil), ReaderPageLayout.defaultAspectRatio)
        XCTAssertEqual(ReaderPageLayout.validatedAspectRatio(0), ReaderPageLayout.defaultAspectRatio)
        XCTAssertEqual(ReaderPageLayout.validatedAspectRatio(-1), ReaderPageLayout.defaultAspectRatio)
        XCTAssertEqual(ReaderPageLayout.validatedAspectRatio(.nan), ReaderPageLayout.defaultAspectRatio)
        XCTAssertEqual(ReaderPageLayout.validatedAspectRatio(.infinity), ReaderPageLayout.defaultAspectRatio)
        XCTAssertEqual(ReaderPageLayout.validatedAspectRatio(0.01), 0.01)
        XCTAssertEqual(ReaderPageLayout.validatedAspectRatio(100), 100)
        XCTAssertEqual(ReaderPageLayout.validatedAspectRatio(1.6), 1.6)
    }

    func testReaderPageLayoutMedianAspectRatio() {
        XCTAssertNil(ReaderPageLayout.medianAspectRatio([]))
        XCTAssertNil(ReaderPageLayout.medianAspectRatio([0, -1, .nan]))
        XCTAssertEqual(ReaderPageLayout.medianAspectRatio([1.5]), 1.5)
        XCTAssertEqual(ReaderPageLayout.medianAspectRatio([1.8, 1.2, 1.5]), 1.5)
        XCTAssertEqual(ReaderPageLayout.medianAspectRatio([1.0, 2.0, 1.4, 1.6]), 1.6)
    }

    func testReaderPageLayoutItemHeight() {
        XCTAssertEqual(ReaderPageLayout.itemHeight(width: 100, aspectRatio: 1.4), 140)
        XCTAssertEqual(ReaderPageLayout.itemHeight(width: 100, aspectRatio: 1.406), 141)
        // Long-strip webtoon pages must keep their full-width rendered height.
        XCTAssertEqual(ReaderPageLayout.itemHeight(width: 100, aspectRatio: 20), 2_000)
        // Unmeasured pages fall back to the default ratio rather than collapsing to zero height.
        XCTAssertEqual(ReaderPageLayout.itemHeight(width: 100, aspectRatio: nil), 140)
        XCTAssertEqual(ReaderPageLayout.itemHeight(width: 0, aspectRatio: 1.4), 0)
    }

    func testReaderPositioningFinishedMath() {
        // Progress is one-based, so an archive counts as finished only at the last page.
        XCTAssertTrue(ReaderPositioning.isFinished(progress: 5, archivePageCount: 5))
        XCTAssertFalse(ReaderPositioning.isFinished(progress: 4, archivePageCount: 5))
        XCTAssertFalse(ReaderPositioning.isFinished(progress: 6, archivePageCount: 5))
        XCTAssertFalse(ReaderPositioning.isFinished(progress: 0, archivePageCount: 0))
    }

    func testReaderPositioningDoublePageCanonicalAndAnchorMath() {
        XCTAssertEqual(
            ReaderPositioning.canonicalPageIndex(
                forVisibleIndex: 0,
                pageCount: 5,
                readDirection: .leftRight,
                doublePageLayout: true
            ),
            1
        )
        XCTAssertEqual(
            ReaderPositioning.canonicalPageIndex(
                forVisibleIndex: 2,
                pageCount: 5,
                readDirection: .rightLeft,
                doublePageLayout: true
            ),
            3
        )
        XCTAssertEqual(
            ReaderPositioning.scrollAnchorIndex(
                forPageIndex: 1,
                pageCount: 5,
                readDirection: .leftRight,
                doublePageLayout: true
            ),
            0
        )
        XCTAssertEqual(
            ReaderPositioning.scrollAnchorIndex(
                forPageIndex: 4,
                pageCount: 5,
                readDirection: .rightLeft,
                doublePageLayout: true
            ),
            4
        )
    }

    @MainActor
    func testFinishExtractingVerticalModeIgnoresDoublePageLayout() async throws {
        configureReaderDefaults(readDirection: .upDown, doublePageLayout: true)
        try await configureReadyThumbnailQueue()
        let store = makeTestStore(
            initialState: makeState(
                progress: 3,
                readDirection: .upDown,
                doublePageLayout: true
            )
        )

        await store.send(.finishExtracting(makeExtractedPages(count: 5), nil)) {
            $0.pages = makePageStates(count: 5)
            $0.currentPageIndex = 2
            $0.controlUiHidden = true
            $0.doublePageLayout = false
        }
        await store.receive(.requestJump(2, source: .initialRestore)) {
            $0.scrollRequest = makeScrollRequest(
                id: 0,
                targetPageIndex: 2,
                source: .initialRestore,
                animated: false
            )
        }
        await store.receive(.primePageAspectRatios)
        await store.receive(.sliderPreview(.prepareThumbnails))
        await store.receive(
            .sliderPreview(.thumbnailsQueued([readyThumbnailQueueResult()]))
        ) {
            $0.sliderPreview.readyThumbnailPages = Set([1, 2, 3, 4, 5])
            $0.sliderPreview.prefetchInFlight = true
        }
        await finishSliderPreviewPrefetch(store)
    }

    @MainActor
    func testFinishExtractingInWideAutomaticReaderShowsSavedPageAsTrailingPage() async throws {
        configureReaderDefaults()
        try await configureReadyThumbnailQueue()
        var initialState = makeState(progress: 3)
        initialState.$automaticPageLayout = Shared(value: true)
        initialState.readerSize = CGSize(width: 562, height: 466)
        let store = makeTestStore(initialState: initialState)

        await store.send(.finishExtracting(makeExtractedPages(count: 5), nil)) {
            $0.pages = makePageStates(count: 5)
            $0.currentPageIndex = 2
            $0.controlUiHidden = true
            $0.doublePageLayout = true
            $0.spreadPairingOffset = 1
            $0.spreadAnchorPageIndex = 2
        }
        await store.receive(.requestJump(2, source: .initialRestore)) {
            $0.scrollRequest = makeScrollRequest(
                id: 0,
                targetPageIndex: 2,
                source: .initialRestore,
                animated: false
            )
        }
        await store.receive(.primePageAspectRatios)
        await store.receive(.sliderPreview(.prepareThumbnails))
        await store.receive(
            .sliderPreview(.thumbnailsQueued([readyThumbnailQueueResult()]))
        ) {
            $0.sliderPreview.readyThumbnailPages = Set([1, 2, 3, 4, 5])
            $0.sliderPreview.prefetchInFlight = true
        }
        await finishSliderPreviewPrefetch(store)
    }

    @MainActor
    func testFinishExtractingRestoresSavedProgressAndQueuesInitialScroll() async throws {
        configureReaderDefaults()
        try await configureReadyThumbnailQueue()
        let store = makeTestStore(initialState: makeState(progress: 3))

        await store.send(.finishExtracting(makeExtractedPages(count: 5), nil)) {
            $0.pages = makePageStates(count: 5)
            $0.currentPageIndex = 2
            $0.controlUiHidden = true
        }
        await store.receive(.requestJump(2, source: .initialRestore)) {
            $0.scrollRequest = makeScrollRequest(
                id: 0,
                targetPageIndex: 2,
                source: .initialRestore,
                animated: false
            )
        }
        await store.receive(.primePageAspectRatios)
        await store.receive(.sliderPreview(.prepareThumbnails))
        await store.receive(
            .sliderPreview(.thumbnailsQueued([readyThumbnailQueueResult()]))
        ) {
            $0.sliderPreview.readyThumbnailPages = Set([1, 2, 3, 4, 5])
            $0.sliderPreview.prefetchInFlight = true
        }
        await finishSliderPreviewPrefetch(store)
    }

    @MainActor
    func testFinishExtractingFromStartStartsAtFirstPage() async throws {
        configureReaderDefaults()
        try await configureReadyThumbnailQueue()
        let store = makeTestStore(initialState: makeState(progress: 4, fromStart: true))

        await store.send(.finishExtracting(makeExtractedPages(count: 5), nil)) {
            $0.pages = makePageStates(count: 5)
            $0.controlUiHidden = true
        }
        await store.receive(.requestJump(0, source: .initialRestore)) {
            $0.scrollRequest = makeScrollRequest(
                id: 0,
                targetPageIndex: 0,
                source: .initialRestore,
                animated: false
            )
        }
        await store.receive(.primePageAspectRatios)
        await store.receive(.sliderPreview(.prepareThumbnails))
        await store.receive(
            .sliderPreview(.thumbnailsQueued([readyThumbnailQueueResult()]))
        ) {
            $0.sliderPreview.readyThumbnailPages = Set([1, 2, 3, 4, 5])
            $0.sliderPreview.prefetchInFlight = true
        }
        await finishSliderPreviewPrefetch(store)
    }

    @MainActor
    func testFinishExtractingRestartsFinishedArchiveWhenSettingEnabled() async throws {
        configureReaderDefaults(restartFinished: true)
        try await configureReadyThumbnailQueue()
        let store = makeTestStore(
            initialState: makeState(progress: 5, archivePageCount: 5, restartFinished: true)
        )

        await store.send(.finishExtracting(makeExtractedPages(count: 5), nil)) {
            $0.pages = makePageStates(count: 5)
            $0.controlUiHidden = true
        }
        await store.receive(.requestJump(0, source: .initialRestore)) {
            $0.scrollRequest = makeScrollRequest(
                id: 0,
                targetPageIndex: 0,
                source: .initialRestore,
                animated: false
            )
        }
        await store.receive(.primePageAspectRatios)
        await store.receive(.sliderPreview(.prepareThumbnails))
        await store.receive(
            .sliderPreview(.thumbnailsQueued([readyThumbnailQueueResult()]))
        ) {
            $0.sliderPreview.readyThumbnailPages = Set([1, 2, 3, 4, 5])
            $0.sliderPreview.prefetchInFlight = true
        }
        await finishSliderPreviewPrefetch(store)
    }

    @MainActor
    func testFinishExtractingUsesArchiveMetadataToDetermineFinishedState() async throws {
        configureReaderDefaults(restartFinished: true)
        try await configureReadyThumbnailQueue()
        let store = makeTestStore(initialState: makeState(progress: 5, restartFinished: true))

        await store.send(.finishExtracting(makeExtractedPages(count: 5), nil)) {
            $0.pages = makePageStates(count: 5)
            $0.currentPageIndex = 4
            $0.controlUiHidden = true
        }
        await store.receive(.requestJump(4, source: .initialRestore)) {
            $0.scrollRequest = makeScrollRequest(
                id: 0,
                targetPageIndex: 4,
                source: .initialRestore,
                animated: false
            )
        }
        await store.receive(.primePageAspectRatios)
        await store.receive(.sliderPreview(.prepareThumbnails))
        await store.receive(
            .sliderPreview(.thumbnailsQueued([readyThumbnailQueueResult()]))
        ) {
            $0.sliderPreview.readyThumbnailPages = Set([1, 2, 3, 4, 5])
            $0.sliderPreview.prefetchInFlight = true
        }
        await finishSliderPreviewPrefetch(store)
    }

    @MainActor
    func testFinishExtractingKeepsFinishedProgressWhenRestartDisabled() async throws {
        configureReaderDefaults()
        try await configureReadyThumbnailQueue()
        let store = makeTestStore(initialState: makeState(progress: 5, archivePageCount: 5))

        await store.send(.finishExtracting(makeExtractedPages(count: 5), nil)) {
            $0.pages = makePageStates(count: 5)
            $0.currentPageIndex = 4
            $0.controlUiHidden = true
        }
        await store.receive(.requestJump(4, source: .initialRestore)) {
            $0.scrollRequest = makeScrollRequest(
                id: 0,
                targetPageIndex: 4,
                source: .initialRestore,
                animated: false
            )
        }
        await store.receive(.primePageAspectRatios)
        await store.receive(.sliderPreview(.prepareThumbnails))
        await store.receive(
            .sliderPreview(.thumbnailsQueued([readyThumbnailQueueResult()]))
        ) {
            $0.sliderPreview.readyThumbnailPages = Set([1, 2, 3, 4, 5])
            $0.sliderPreview.prefetchInFlight = true
        }
        await finishSliderPreviewPrefetch(store)
    }

    @MainActor
    func testFinishExtractingClampsOutOfRangeProgress() async throws {
        configureReaderDefaults(restartFinished: true)
        try await configureReadyThumbnailQueue()
        let store = makeTestStore(initialState: makeState(progress: 99, restartFinished: true))

        await store.send(.finishExtracting(makeExtractedPages(count: 4), nil)) {
            $0.pages = makePageStates(count: 4)
            $0.currentPageIndex = 3
            $0.controlUiHidden = true
        }
        await store.receive(.requestJump(3, source: .initialRestore)) {
            $0.scrollRequest = makeScrollRequest(
                id: 0,
                targetPageIndex: 3,
                source: .initialRestore,
                animated: false
            )
        }
        await store.receive(.primePageAspectRatios)
        await store.receive(.sliderPreview(.prepareThumbnails))
        await store.receive(
            .sliderPreview(.thumbnailsQueued([readyThumbnailQueueResult()]))
        ) {
            $0.sliderPreview.readyThumbnailPages = Set([1, 2, 3, 4])
            $0.sliderPreview.prefetchInFlight = true
        }
        await finishSliderPreviewPrefetch(store)
    }

    /// Older servers are still supported: they extract through `POST /extract`, and the reader hides
    /// stamps and chapter editing instead of offering features the server can't handle.
    @MainActor
    func testOldServerExtractsWithLegacyEndpointAndHidesStampsAndChapterEditing() async throws {
        configureReaderDefaults()
        try await configureReadyThumbnailQueue()
        try await configureTestServer(version: TestServer.legacyVersion)
        stub(condition: isHost("localhost")
                && isPath("/api/archives/archive/extract")
                && isMethodPOST()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { @Sendable _ in
            HTTPStubsResponse(
                jsonObject: ["pages": [
                    "./api/archives/archive/page?path=1.jpg",
                    "./api/archives/archive/page?path=2.jpg"
                ]],
                statusCode: 200,
                headers: ["Content-Type": "application/json"]
            )
        }
        let database = try makeInMemoryDatabase()
        let store = makeTestStore(initialState: makeState(progress: 1)) {
            $0.appDatabase = database
        }
        store.exhaustivity = .off

        await store.send(.extractArchive)
        await store.receive(.stamp(.supportResolved(false)))
        await store.receive(.chapter(.mutationSupportResolved(false)))
        await store.receive(\.finishExtracting)
        await finishSliderPreviewPrefetch(store)

        XCTAssertEqual(store.state.pages.map(\.pageNumber), [1, 2])
        XCTAssertFalse(store.state.canUseStamps)
        XCTAssertFalse(store.state.canAddChapter)
    }

    @MainActor
    func testExtractTankoubonExtractsUnderlyingArchivesAndAggregatesManualAndDefaultChapters() async throws {
        configureReaderDefaults()
        try await configureTestServer()

        let tankId = "TANK_1783084742"
        let sourceArchives = makeTankSourceArchives(secondPageCount: 2)
        let extractedPages = makeExtractedPages(sourceArchives: sourceArchives)
        let chapterFixture = makeTankoubonChapterFixture(tankId: tankId)

        stubTankoubonReader(
            tankId: tankId,
            sourceArchives: sourceArchives,
            sourceTOCs: chapterFixture.sourceTOCs
        )

        let database = try makeInMemoryDatabase()
        let store = makeTestStore(initialState: makeState(archiveId: tankId, progress: 2)) {
            $0.appDatabase = database
        }

        await store.send(.extractArchive) { $0.extracting = true }
        await store.receive(.stamp(.supportResolved(true))) { $0.stamp.supported = true }
        await store.receive(.chapter(.mutationSupportResolved(true))) { $0.chapter.mutationsSupported = true }
        await store.receive(.finishExtracting(extractedPages, chapterFixture.metadata)) {
            $0.pages = makePageStates(archiveId: tankId, sourceArchives: sourceArchives)
            $0.currentPageIndex = 1
            $0.controlUiHidden = true
            $0.extracting = false
            $0.currentTankoubonDetails = chapterFixture.metadata
            $0.allArchives[id: tankId]?.withLock {
                $0.toc = chapterFixture.expectedChapters
            }
        }
        XCTAssertEqual(store.state.chapters, chapterFixture.expectedChapters)
        await store.receive(.requestJump(1, source: .initialRestore)) {
            $0.scrollRequest = makeScrollRequest(
                id: 0,
                targetPageIndex: 1,
                source: .initialRestore,
                animated: false
            )
        }
        await store.receive(.primePageAspectRatios)
        await store.receive(.sliderPreview(.prepareThumbnails))
        await store.receive(
            .sliderPreview(.thumbnailsQueued(readyThumbnailQueueResults(for: sourceArchives)))
        ) {
            $0.sliderPreview.readyThumbnailPages = Set([1, 2, 3, 4])
            $0.sliderPreview.prefetchInFlight = true
        }
        await finishSliderPreviewPrefetch(store)
    }

    /// Caching a Tankoubon from the reader must save its flattened chapter list, or the chapter
    /// menu is missing when the cached copy is read offline.
    @MainActor
    func testCachingTankoubonFromReaderSavesItsChaptersForOfflineReading() async throws {
        configureReaderDefaults()
        try await configureTestServer()
        let tankId = "TANK_1783084742"
        let sourceArchives = makeTankSourceArchives(secondPageCount: 2)
        let chapterFixture = makeTankoubonChapterFixture(tankId: tankId)
        stubTankoubonReader(tankId: tankId, sourceArchives: sourceArchives, sourceTOCs: chapterFixture.sourceTOCs)
        let services = try await makeStubbedPageDownloadService(
            for: self, archiveIds: [tankId] + sourceArchives.map(\.id)
        )
        let database = try makeInMemoryDatabase()
        let store = makeTestStore(initialState: makeState(archiveId: tankId, progress: 2)) {
            $0.appDatabase = database
            $0.lanraragiService = services.api
            $0.cacheDownloadService = services.cache
        }
        store.exhaustivity = .off(showSkippedAssertions: false)

        await store.send(.extractArchive)
        await store.receive(\.finishExtracting)
        XCTAssertEqual(store.state.chapters, chapterFixture.expectedChapters)

        await store.send(.downloadPages)
        await store.receive(.finishDownloadPages)
        await finishSliderPreviewPrefetch(store)

        XCTAssertEqual(try database.readCache(tankId)?.toc, chapterFixture.expectedChapters)
    }

    @MainActor
    func testSetThumbnailUsesArchiveEndpointForNormalArchive() async throws {
        configureReaderDefaults()
        try await configureTestServer()

        let archiveId = "archive"
        let thumbnailData = Data([0xFF, 0xD8, 0xFF, 0xDB])
        stubArchiveThumbnailUpdate(archiveId: archiveId, page: 2)
        stubReaderArchiveThumbnail(archiveId: archiveId, data: thumbnailData)

        let database = try makeInMemoryDatabase()
        var initialState = makeState(archiveId: archiveId)
        initialState.pages = makePageStates(count: 3, archiveId: archiveId)
        initialState.currentPageIndex = 1
        let recorder = NotificationBannerRecorder()
        let store = makeTestStore(initialState: initialState) {
            $0.appDatabase = database
            $0.notificationBanner = recorder.client
        }

        await store.send(.setThumbnail) {
            $0.settingThumbnail = true
        }
        await store.receive(.finishThumbnailLoading(updatedArchiveId: archiveId)) {
            $0.settingThumbnail = false
        }
        await store.finish()
        XCTAssertEqual(recorder.successMessages, [String(localized: "archive.thumbnail.set")])

        let savedThumbnail = try database.readArchiveThumbnail(archiveId)
        XCTAssertEqual(savedThumbnail?.thumbnail, thumbnailData)
    }

    @MainActor
    func testSetThumbnailUsesTankoubonEndpointForTankArchive() async throws {
        configureReaderDefaults()
        try await configureTestServer()

        let tankId = "TANK_1783084742"
        let sourceArchives = makeTankSourceArchives()
        let thumbnailData = Data([0x89, 0x50, 0x4E, 0x47])
        stubTankoubonThumbnailUpdate(tankId: tankId, page: 3)
        stubReaderTankoubonThumbnail(tankId: tankId, data: thumbnailData)

        let database = try makeInMemoryDatabase()
        var initialState = makeState(archiveId: tankId)
        initialState.pages = makePageStates(archiveId: tankId, sourceArchives: sourceArchives)
        initialState.currentPageIndex = 2
        let recorder = NotificationBannerRecorder()
        let store = makeTestStore(initialState: initialState) {
            $0.appDatabase = database
            $0.notificationBanner = recorder.client
        }

        await store.send(.setThumbnail) {
            $0.settingThumbnail = true
        }
        await store.receive(.finishThumbnailLoading(updatedArchiveId: tankId)) {
            $0.settingThumbnail = false
        }
        await store.finish()
        XCTAssertEqual(recorder.successMessages, [String(localized: "archive.thumbnail.set")])

        let savedThumbnail = try database.readArchiveThumbnail(tankId)
        XCTAssertEqual(savedThumbnail?.thumbnail, thumbnailData)
    }

    @MainActor
    func testSetThumbnailFailureKeepsUpdatedArchiveIdNil() async throws {
        configureReaderDefaults()
        try await configureTestServer()

        let archiveId = "archive"
        stub(condition: isHost("localhost")
            && isPath("/api/archives/\(archiveId)/thumbnail")
            && isMethodPUT()) { @Sendable _ in
            HTTPStubsResponse(data: Data(), statusCode: 500, headers: nil)
        }

        var initialState = makeState(archiveId: archiveId)
        initialState.pages = makePageStates(count: 2, archiveId: archiveId)

        let recorder = NotificationBannerRecorder()
        let store = makeTestStore(initialState: initialState) {
            $0.notificationBanner = recorder.client
        }
        store.exhaustivity = .off
        await store.send(.setThumbnail) {
            $0.settingThumbnail = true
        }
        await store.receive(.finishThumbnailLoading(updatedArchiveId: nil)) {
            $0.settingThumbnail = false
        }
        await store.finish()
        XCTAssertFalse(recorder.errorMessages.isEmpty)
        XCTAssertTrue(recorder.successMessages.isEmpty)
    }

    @MainActor
    func testFinishThumbnailLoadingRefreshesMatchingGridNonceAcrossTabs() async throws {
        let fixture = makeThumbnailRefreshAppState(targetId: "arc-target", otherId: "arc-other")
        let recorder = NotificationBannerRecorder()
        let store = TestStore(initialState: fixture.state) {
            AppFeature()
        } withDependencies: {
            $0.notificationBanner = recorder.client
        }

        await store.send(.library(.path(.element(
            id: fixture.readerID, action: .reader(.finishThumbnailLoading(updatedArchiveId: nil))
        ))))

        await store.send(.library(.path(.element(
            id: fixture.readerID, action: .reader(.finishThumbnailLoading(updatedArchiveId: "arc-target"))
        )))) {
            $0.library.archiveList.refreshThumbnail(id: "arc-target")
            $0.search.root.archiveList.refreshThumbnail(id: "arc-target")
            $0.category.path[id: fixture.categoryID, case: \.categoryArchives]?
                .archiveList.refreshThumbnail(id: "arc-target")
            $0.search.path[id: fixture.searchID, case: \.search]?
                .archiveList.refreshThumbnail(id: "arc-target")
            $0.library.path[id: fixture.cacheID, case: \.cache]?.archives[id: "arc-target"]?.nonce = 1
        }
        await store.finish()
        XCTAssertEqual(recorder.successMessages, [String(localized: "archive.thumbnail.set")])
        XCTAssertEqual(store.state.library.archiveList.archives[id: "arc-target"]?.nonce, 1)
        XCTAssertEqual(store.state.library.archiveList.archives[id: "arc-other"]?.nonce, 0)
        XCTAssertEqual(store.state.search.root.archiveList.archivesToDisplay[id: "arc-target"]?.nonce, 1)
        XCTAssertEqual(
            store.state.category.path[id: fixture.categoryID, case: \.categoryArchives]?
                .archiveList.archives[id: "arc-target"]?.nonce,
            1
        )
        XCTAssertEqual(
            store.state.search.path[id: fixture.searchID, case: \.search]?
                .archiveList.archivesToDisplay[id: "arc-other"]?.nonce,
            0
        )
        XCTAssertEqual(
            store.state.library.path[id: fixture.cacheID, case: \.cache]?.archives[id: "arc-other"]?.nonce,
            0
        )
    }

    @MainActor
    func testVisiblePageChangedUpdatesProgressAndClearsNewFlag() async throws {
        configureReaderDefaults()
        let database = try makeInMemoryDatabase()
        var cache = ArchiveCache(
            id: "archive",
            title: "Archive",
            tags: "",
            thumbnail: nil,
            cached: true,
            totalPages: 3,
            toc: nil,
            lastUpdate: Date(timeIntervalSince1970: 1)
        )
        try database.saveCache(&cache)
        var initialState = makeState(progress: 0, cached: true, isNew: true)
        initialState.pages = makePageStates(count: 3)
        let store = makeTestStore(initialState: initialState) {
            $0.appDatabase = database
        }

        await store.send(.visiblePageChanged(1)) {
            $0.currentPageIndex = 1
            $0.allArchives[id: "archive"]?.withLock {
                $0.progress = 2
                $0.isNew = false
            }
        }
        await store.finish()

        XCTAssertEqual(try database.readCache("archive")?.progress, 2)
    }

    @MainActor
    func testVisiblePageChangedDoesNotClearNewFlagForTankArchive() async throws {
        configureReaderDefaults()

        let tankId = "TANK_1783084742"
        let sourceArchives = makeTankSourceArchives()
        let database = try makeInMemoryDatabase()
        var cache = ArchiveCache(
            id: tankId,
            title: "Tank",
            tags: "",
            thumbnail: nil,
            cached: true,
            totalPages: 3,
            toc: nil,
            lastUpdate: Date(timeIntervalSince1970: 1)
        )
        try database.saveCache(&cache)
        var initialState = makeState(archiveId: tankId, progress: 0, cached: true, isNew: true)
        initialState.pages = makePageStates(archiveId: tankId, sourceArchives: sourceArchives)
        let store = makeTestStore(initialState: initialState) {
            $0.appDatabase = database
        }

        await store.send(.visiblePageChanged(1)) {
            $0.currentPageIndex = 1
            $0.allArchives[id: tankId]?.withLock {
                $0.progress = 2
            }
        }
        await store.finish()

        XCTAssertEqual(try database.readCache(tankId)?.progress, 2)
    }

    @MainActor
    func testRapidPageTurnsSendNewFlagBeforeProgressDebounce() async throws {
        configureReaderDefaults()
        try await configureTestServer()

        let clock = TestClock()
        let flagSent = expectation(description: "new flag request sent")
        flagSent.assertForOverFulfill = true
        stub(condition: isHost("localhost")
                && isPath("/api/archives/archive/isnew")
                && isMethodDELETE()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { @Sendable _ in
            flagSent.fulfill()
            return HTTPStubsResponse(data: Data(), statusCode: 401, headers: nil)
        }
        let progressUpdated = expectation(description: "latest progress updated")
        stubArchiveProgressUpdate(archiveId: "archive", progress: 3, expectation: progressUpdated)
        stub(condition: isHost("localhost") && isPath("/api/archives/archive/progress/2")) { @Sendable _ in
            XCTFail("Progress for a page turned past within the debounce must not be sent")
            return HTTPStubsResponse(data: Data(), statusCode: 500, headers: nil)
        }

        var initialState = makeState(isNew: true)
        initialState.pages = makePageStates(count: 4)
        initialState.$serverProgress = SharedReader(value: true)
        let recorder = NotificationBannerRecorder()
        let store = makeTestStore(initialState: initialState) {
            $0.continuousClock = clock
            $0.notificationBanner = recorder.client
        }

        await store.send(.visiblePageChanged(1)) {
            $0.currentPageIndex = 1
            $0.allArchives[id: "archive"]?.withLock {
                $0.progress = 2
                $0.isNew = false
            }
        }
        await store.send(.visiblePageChanged(2)) {
            $0.currentPageIndex = 2
            $0.allArchives[id: "archive"]?.withLock {
                $0.progress = 3
            }
        }
        await fulfillment(of: [flagSent], timeout: 5)
        await clock.advance(by: .seconds(1))
        await fulfillment(of: [progressUpdated], timeout: 5)
        await store.finish()
        XCTAssertFalse(store.state.allArchives[id: "archive"]!.wrappedValue.isNew)
        XCTAssertTrue(recorder.errorMessages.isEmpty)
    }

    @MainActor
    func testVisiblePageChangedUsesGlobalTankProgressEndpointForTankArchive() async throws {
        configureReaderDefaults()
        try await configureTestServer()

        let tankId = "TANK_1783084742"
        let sourceArchives = makeTankSourceArchives(secondPageCount: 2)
        let clock = TestClock()
        let progressUpdated = expectation(description: "tank progress updated")
        stubTankoubonProgressUpdate(tankId: tankId, progress: 3, expectation: progressUpdated)

        var initialState = makeState(archiveId: tankId, progress: 2)
        initialState.pages = makePageStates(archiveId: tankId, sourceArchives: sourceArchives)
        initialState.currentPageIndex = 1
        initialState.$serverProgress = SharedReader(value: true)
        let store = makeTestStore(initialState: initialState) {
            $0.continuousClock = clock
        }

        await store.send(.visiblePageChanged(2)) {
            $0.currentPageIndex = 2
            $0.allArchives[id: tankId]?.withLock {
                $0.progress = 3
            }
        }

        await Task.yield()
        await clock.advance(by: .seconds(1))
        await fulfillment(of: [progressUpdated], timeout: 5)
        await store.finish()
    }

    @MainActor
    func testNavigateNextUsesCanonicalDoublePageIndex() async {
        configureReaderDefaults(doublePageLayout: true)
        var initialState = makeState(
            progress: 2,
            readDirection: .leftRight,
            doublePageLayout: true
        )
        initialState.pages = makePageStates(count: 5)
        initialState.currentPageIndex = 1
        let store = makeTestStore(initialState: initialState)

        await store.send(.navigate(.next, source: .tap)) {
            $0.scrollRequest = makeScrollRequest(
                id: 0,
                targetPageIndex: 3,
                source: .tap,
                animated: true
            )
        }
    }

    @MainActor
    func testDisablingPageFlipAnimationMakesProgrammaticTurnsImmediate() async {
        configureReaderDefaults()

        let sources: [ReaderNavigationSource] = [.tap, .keyboard, .autoPage]
        for source in sources {
            var initialState = makeState(progress: 2)
            initialState.$disablePageFlipAnimation = SharedReader(value: true)
            initialState.pages = makePageStates(count: 4)
            initialState.currentPageIndex = 1
            let store = makeTestStore(initialState: initialState)

            await store.send(.navigate(.next, source: source)) {
                $0.scrollRequest = makeScrollRequest(
                    id: 0,
                    targetPageIndex: 2,
                    source: source,
                    animated: false
                )
            }
        }
    }

    @MainActor
    func testNavigateNextAtFinalEvenSpreadDoesNothing() async {
        configureReaderDefaults(doublePageLayout: true)
        var initialState = makeState(
            progress: 6,
            readDirection: .leftRight,
            doublePageLayout: true
        )
        initialState.pages = makePageStates(count: 6)
        initialState.currentPageIndex = 5
        let store = makeTestStore(initialState: initialState)

        await store.send(.navigate(.next, source: .tap))

        XCTAssertNil(store.state.scrollRequest)
    }

    @MainActor
    func testNavigatePreviousUsesCanonicalDoublePageIndex() async {
        configureReaderDefaults(
            readDirection: .rightLeft,
            doublePageLayout: true
        )
        var initialState = makeState(
            progress: 4,
            readDirection: .rightLeft,
            doublePageLayout: true
        )
        initialState.pages = makePageStates(count: 5)
        initialState.currentPageIndex = 4
        let store = makeTestStore(initialState: initialState)

        await store.send(.navigate(.previous, source: .keyboard)) {
            $0.scrollRequest = makeScrollRequest(
                id: 0,
                targetPageIndex: 3,
                source: .keyboard,
                animated: true
            )
        }
    }

    @MainActor
    func testNavigatePreviousSetsTrailingSplitModeForUnloadedTarget() async {
        configureReaderDefaults(splitWideImage: true)
        var initialState = makeState(progress: 3)
        initialState.$splitImage = SharedReader(value: true)
        initialState.pages = makePageStates(count: 4)
        initialState.currentPageIndex = 2
        let store = makeTestStore(initialState: initialState)

        await store.send(.navigate(.previous, source: .tap)) {
            $0.pages[1].pendingSplitMode = .left
            $0.scrollRequest = makeScrollRequest(
                id: 0,
                targetPageIndex: 1,
                source: .tap,
                animated: true
            )
        }
    }

    @MainActor
    func testRequestJumpToSamePageTwiceCreatesFreshScrollRequest() async {
        configureReaderDefaults()
        var initialState = makeState(progress: 2)
        initialState.pages = makePageStates(count: 4)
        initialState.currentPageIndex = 1
        let store = makeTestStore(initialState: initialState)

        await store.send(.requestJump(1, source: .slider)) {
            $0.scrollRequest = makeScrollRequest(
                id: 0,
                targetPageIndex: 1,
                source: .slider,
                animated: false
            )
        }
        await store.send(.scrollRequestHandled(incrementingUUID(0))) {
            $0.scrollRequest = nil
        }
        await store.send(.requestJump(1, source: .slider)) {
            $0.scrollRequest = makeScrollRequest(
                id: 1,
                targetPageIndex: 1,
                source: .slider,
                animated: false
            )
        }
    }

    @MainActor
    func testStaleScrollRequestAcknowledgementKeepsNewerRequest() async {
        configureReaderDefaults()
        var initialState = makeState(progress: 2)
        initialState.pages = makePageStates(count: 4)
        initialState.currentPageIndex = 1
        let store = makeTestStore(initialState: initialState)
        let firstRequest = makeScrollRequest(
            id: 0,
            targetPageIndex: 1,
            source: .slider,
            animated: false
        )
        let newerRequest = makeScrollRequest(
            id: 1,
            targetPageIndex: 2,
            source: .chapter,
            animated: false
        )

        await store.send(.requestJump(1, source: .slider)) {
            $0.scrollRequest = firstRequest
        }
        await store.send(.requestJump(2, source: .chapter)) {
            $0.scrollRequest = newerRequest
        }

        await store.send(.scrollRequestHandled(incrementingUUID(0)))
        XCTAssertEqual(store.state.scrollRequest, newerRequest)

        await store.send(.scrollRequestHandled(incrementingUUID(1))) {
            $0.scrollRequest = nil
        }
    }

    @MainActor
    func testChapterSelectionJumpsToOneBasedPageAfterSplitInsertion() async {
        configureReaderDefaults()
        let chapters = [
            ArchiveChapter(name: "Opening", page: 1),
            ArchiveChapter(name: "Second chapter", page: 3)
        ]
        var initialState = makeState(
            allArchives: [makeArchive(toc: chapters)]
        )
        initialState.pages = makeSplitPageStates()
        let store = makeTestStore(initialState: initialState)

        XCTAssertEqual(store.state.chapters, chapters)

        await store.send(.chapterSelected(3))
        await store.receive(.requestJump(3, source: .chapter)) {
            $0.scrollRequest = makeScrollRequest(
                id: 0,
                targetPageIndex: 3,
                source: .chapter,
                animated: false
            )
        }
    }

    @MainActor
    func testLoadCachedRestoresPersistedProgress() async throws {
        configureReaderDefaults()
        let id = "cachedRestoreArchive"
        let cacheFolder = PageStorage.cachePath!.appendingPathComponent(id, conformingTo: .folder)
        try? FileManager.default.removeItem(at: cacheFolder)
        try FileManager.default.createDirectory(at: cacheFolder, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: cacheFolder)
        }
        for page in 1...5 {
            FileManager.default.createFile(
                atPath: cacheFolder.appendingPathComponent("\(page)").path,
                contents: Data()
            )
        }

        let initialState = makeState(archiveId: id, progress: 3, cached: true)
        let store = makeTestStore(initialState: initialState)

        let expectedPages = IdentifiedArray(uniqueElements: (1...5).map {
            PageFeature.State(archiveId: id, pageId: "\($0)", pageNumber: $0, cached: true)
        })

        await store.send(.loadCached) {
            $0.pages = expectedPages
            $0.currentPageIndex = 2
            $0.controlUiHidden = true
        }
        await store.receive(.requestJump(2, source: .initialRestore)) {
            $0.scrollRequest = makeScrollRequest(
                id: 0,
                targetPageIndex: 2,
                source: .initialRestore,
                animated: false
            )
        }
        await store.receive(.primePageAspectRatios)
        await store.receive(.sliderPreview(.startPrefetchIfNeeded)) {
            $0.sliderPreview.prefetchInFlight = true
        }
        await finishSliderPreviewPrefetch(store)
    }

    @MainActor
    func testPullingToTheNextArchiveExtractsItAndRestoresItsProgress() async throws {
        configureReaderDefaults()
        try await configureReadyThumbnailQueue(archiveId: "next")
        stubExtractArchive(archiveId: "next", pages: (1...3).map { "./api/archives/next/page?path=\($0).jpg" })
        let database = try makeInMemoryDatabase()
        var state = makeState(
            archiveId: "current", progress: 4,
            allArchives: [makeArchive(id: "current", progress: 4), makeArchive(id: "next", progress: 3, pageCount: 3)]
        )
        state.pages = makePageStates(count: 4, archiveId: "current")
        state.currentPageIndex = 3
        state.chapter.title = "Draft for the previous archive"
        let store = makeTestStore(initialState: state) {
            $0.appDatabase = database
        }
        store.exhaustivity = .off(showSkippedAssertions: false)

        await store.send(.loadNextArchive) {
            $0.currentArchiveId = "next"
            $0.pages = []
            $0.chapter.title = ""
        }
        await store.receive(.extractArchive)
        await store.receive(\.finishExtracting)
        await finishSliderPreviewPrefetch(store)

        XCTAssertEqual(store.state.pages.map(\.pageNumber), [1, 2, 3])
        XCTAssertEqual(store.state.currentPageIndex, 2)
    }

    @MainActor
    func testPullingToThePreviousCachedArchiveOpensItOffline() async throws {
        configureReaderDefaults()
        let previousId = "cachedPreviousArchive"
        let cacheFolder = PageStorage.cachePath!.appendingPathComponent(previousId, conformingTo: .folder)
        try? FileManager.default.removeItem(at: cacheFolder)
        try FileManager.default.createDirectory(at: cacheFolder, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: cacheFolder)
        }
        for page in 1...3 {
            FileManager.default.createFile(atPath: cacheFolder.appendingPathComponent("\(page)").path, contents: Data())
        }
        var state = makeState(
            archiveId: "current", progress: 1, cached: true,
            allArchives: [makeArchive(id: previousId, progress: 2), makeArchive(id: "current", progress: 1)]
        )
        state.pages = makePageStates(count: 4, archiveId: "current")
        let store = makeTestStore(initialState: state)
        store.exhaustivity = .off(showSkippedAssertions: false)

        // No stubs are installed, so any request to the server fails the test.
        await store.send(.loadPreviousArchive) {
            $0.currentArchiveId = previousId
            $0.pages = []
        }
        await store.receive(.loadCached)
        await finishSliderPreviewPrefetch(store)

        XCTAssertEqual(store.state.pages.map(\.pageNumber), [1, 2, 3])
        XCTAssertTrue(store.state.pages.allSatisfy(\.cached))
        XCTAssertEqual(store.state.currentPageIndex, 1)
    }

    @MainActor
    func testLoadCachedFromStartIgnoresPersistedProgress() async throws {
        configureReaderDefaults()
        let id = "cachedFromStartArchive"
        let cacheFolder = PageStorage.cachePath!.appendingPathComponent(id, conformingTo: .folder)
        try? FileManager.default.removeItem(at: cacheFolder)
        try FileManager.default.createDirectory(at: cacheFolder, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: cacheFolder)
        }
        for page in 1...5 {
            FileManager.default.createFile(
                atPath: cacheFolder.appendingPathComponent("\(page)").path,
                contents: Data()
            )
        }

        let initialState = makeState(archiveId: id, progress: 3, fromStart: true, cached: true)
        let store = makeTestStore(initialState: initialState)

        let expectedPages = IdentifiedArray(uniqueElements: (1...5).map {
            PageFeature.State(archiveId: id, pageId: "\($0)", pageNumber: $0, cached: true)
        })

        await store.send(.loadCached) {
            $0.pages = expectedPages
            $0.currentPageIndex = 0
            $0.controlUiHidden = true
        }
        await store.receive(.requestJump(0, source: .initialRestore)) {
            $0.scrollRequest = makeScrollRequest(
                id: 0,
                targetPageIndex: 0,
                source: .initialRestore,
                animated: false
            )
        }
        await store.receive(.primePageAspectRatios)
        await store.receive(.sliderPreview(.startPrefetchIfNeeded)) {
            $0.sliderPreview.prefetchInFlight = true
        }
        await finishSliderPreviewPrefetch(store)
    }

    @MainActor
    func testLoadCachedRestartsFinishedArchiveWhenSettingEnabled() async throws {
        configureReaderDefaults(restartFinished: true)
        let id = "cachedRestartFinishedArchive"
        let cacheFolder = PageStorage.cachePath!.appendingPathComponent(id, conformingTo: .folder)
        try? FileManager.default.removeItem(at: cacheFolder)
        try FileManager.default.createDirectory(at: cacheFolder, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: cacheFolder)
        }
        for page in 1...5 {
            FileManager.default.createFile(
                atPath: cacheFolder.appendingPathComponent("\(page)").path,
                contents: Data()
            )
        }

        let initialState = makeState(
            archiveId: id,
            progress: 5,
            cached: true,
            archivePageCount: 5,
            restartFinished: true
        )
        let store = makeTestStore(initialState: initialState)

        let expectedPages = IdentifiedArray(uniqueElements: (1...5).map {
            PageFeature.State(archiveId: id, pageId: "\($0)", pageNumber: $0, cached: true)
        })

        await store.send(.loadCached) {
            $0.pages = expectedPages
            $0.currentPageIndex = 0
            $0.controlUiHidden = true
        }
        await store.receive(.requestJump(0, source: .initialRestore)) {
            $0.scrollRequest = makeScrollRequest(
                id: 0,
                targetPageIndex: 0,
                source: .initialRestore,
                animated: false
            )
        }
        await store.receive(.primePageAspectRatios)
        await store.receive(.sliderPreview(.startPrefetchIfNeeded)) {
            $0.sliderPreview.prefetchInFlight = true
        }
        await finishSliderPreviewPrefetch(store)
    }

    @MainActor
    func testCachedReadUpdatesCacheGridProgress() async throws {
        configureReaderDefaults()
        let id = "cachedGridProgressArchive"
        let cacheFolder = PageStorage.cachePath!.appendingPathComponent(id, conformingTo: .folder)
        try? FileManager.default.removeItem(at: cacheFolder)
        try FileManager.default.createDirectory(at: cacheFolder, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: cacheFolder)
        }
        for page in 1...5 {
            FileManager.default.createFile(
                atPath: cacheFolder.appendingPathComponent("\(page)").path,
                contents: Data()
            )
        }
        let database = try makeInMemoryDatabase()
        var cache = ArchiveCache(
            id: id,
            title: "Archive",
            tags: "",
            thumbnail: nil,
            cached: true,
            totalPages: 5,
            toc: nil,
            lastUpdate: Date(timeIntervalSince1970: 1)
        )
        try database.saveCache(&cache)
        let cacheStore = TestStore(initialState: CacheFeature.State()) {
            CacheFeature()
        } withDependencies: {
            $0.appDatabase = database
            $0.continuousClock = TestClock()
        }
        cacheStore.exhaustivity = .off
        await cacheStore.send(.load)

        let sharedArchive = try XCTUnwrap(cacheStore.state.archives[id: id]?.$archive)
        let readerStore = makeTestStore(
            initialState: ArchiveReaderFeature.State(
                currentArchiveId: id,
                allArchives: [sharedArchive],
                cached: true
            )
        ) {
            $0.appDatabase = database
        }
        readerStore.exhaustivity = .off

        await readerStore.send(.loadCached)
        await readerStore.send(.visiblePageChanged(3))
        await readerStore.finish()

        XCTAssertEqual(try database.readCache(id)?.progress, 4)
        XCTAssertEqual(cacheStore.state.archives[id: id]?.archive.progress, 4)
    }

    @MainActor
    func testCacheBatchRemovalOnlyDeletesSelectedArchives() async throws {
        let database = try makeInMemoryDatabase()
        var initialState = CacheFeature.State()
        let ids = (0..<3).map { "batch-\(UUID().uuidString)-\($0)" }.sorted()
        for id in ids {
            var cache = ArchiveCache(
                id: id, title: id, tags: "", thumbnail: nil,
                cached: true, totalPages: 1, lastUpdate: Date()
            )
            try database.saveCache(&cache)
            initialState.archives.append(GridFeature.State(archive: Shared(value: cache.toArchiveItem()), cached: true))
        }
        let store = TestStore(initialState: initialState) {
            CacheFeature()
        } withDependencies: {
            $0.appDatabase = database
        }
        await store.send(.toggleSelectionMode) { $0.isSelecting = true }
        await store.send(.toggleSelection(ids[0])) { $0.selected = [ids[0]] }
        await store.send(.toggleSelection(ids[1])) { $0.selected = [ids[0], ids[1]] }
        await store.send(.toggleSelection(ids[1])) { $0.selected = [ids[0]] }
        await store.send(.toggleSelection(ids[2])) { $0.selected = [ids[0], ids[2]] }
        await store.send(.removeSelected)
        for id in [ids[0], ids[2]] {
            await store.receive(.removeCache(id)) {
                $0.archives.remove(id: id)
                $0.selected.remove(id)
            }
        }
        await store.finish()
        XCTAssertEqual(try database.readAllCached().map(\.id), [ids[1]])
        await store.send(.toggleSelection(ids[1])) { $0.selected = [ids[1]] }
        await store.send(.toggleSelectionMode) {
            $0.isSelecting = false
            $0.selected = []
        }
    }

    @MainActor
    func testCacheFeatureLoadRestoresChapters() async throws {
        let chapters = [
            ArchiveChapter(name: "Opening", page: 1),
            ArchiveChapter(name: "Second chapter", page: 3)
        ]
        let database = try makeInMemoryDatabase()
        var cache = ArchiveCache(
            id: "archive",
            title: "Archive",
            tags: "artist:test",
            thumbnail: nil,
            cached: true,
            totalPages: 5,
            toc: chapters,
            lastUpdate: Date(timeIntervalSince1970: 1)
        )
        try database.saveCache(&cache)
        let store = TestStore(initialState: CacheFeature.State()) {
            CacheFeature()
        } withDependencies: {
            $0.appDatabase = database
        }

        await store.send(.load) {
            $0.archives = [
                GridFeature.State(
                    archive: Shared(value: cache.toArchiveItem()),
                    cached: true
                )
            ]
        }
        await store.finish()
        // Checked directly too: the expected state above is built with the same conversion it tests.
        XCTAssertEqual(store.state.archives.first?.archive.toc, chapters)
    }

    @MainActor
    func testCacheFeatureLoadCountsValidPagesAndStopsWhenDownloadsHaveEnded() async throws {
        let id = "cacheProgressPolling"
        let cacheFolder = PageStorage.cachePath!.appendingPathComponent(id, conformingTo: .folder)
        try? FileManager.default.removeItem(at: cacheFolder)
        try FileManager.default.createDirectory(at: cacheFolder, withIntermediateDirectories: true)
        for filename in ["0.jpg", "1.jpg", "1.png", "4.jpg", "notes.txt"] {
            _ = FileManager.default.createFile(
                atPath: cacheFolder.appendingPathComponent(filename).path,
                contents: makeCacheTestImageData()
            )
        }
        addTeardownBlock {
            try? FileManager.default.removeItem(at: cacheFolder)
        }

        let database = try makeInMemoryDatabase()
        var cache = ArchiveCache(
            id: id,
            title: "Archive",
            tags: "",
            thumbnail: nil,
            cached: false,
            totalPages: 3,
            toc: nil,
            lastUpdate: Date(timeIntervalSince1970: 1)
        )
        try database.saveCache(&cache)
        let store = TestStore(initialState: CacheFeature.State()) {
            CacheFeature()
        } withDependencies: {
            $0.appDatabase = database
            $0.continuousClock = TestClock()
        }

        let task = await store.send(.load) {
            $0.archives = [
                GridFeature.State(
                    archive: Shared(value: cache.toArchiveItem()),
                    cached: true
                )
            ]
            $0.downloading[id] = PageProgress(current: 0, total: 3)
        }
        await store.receive(.updateProgressInDownloading(id, 1)) {
            $0.downloading[id]?.current = 1
        }
        await store.receive(.cacheDownloadFailed(id)) {
            $0.failedDownloads.insert(id)
        }
        await task.finish()

        XCTAssertEqual(try database.readCache(id)?.cached, false)
    }

    @MainActor
    func testCacheFeatureLoadMarksCompleteDownloadWithoutAnotherPollingDelay() async throws {
        let id = "cacheProgressComplete"
        let cacheFolder = PageStorage.cachePath!.appendingPathComponent(id, conformingTo: .folder)
        try? FileManager.default.removeItem(at: cacheFolder)
        try FileManager.default.createDirectory(at: cacheFolder, withIntermediateDirectories: true)
        for page in 1...2 {
            _ = FileManager.default.createFile(
                atPath: cacheFolder.appendingPathComponent("\(page).jpg").path,
                contents: makeCacheTestImageData()
            )
        }
        addTeardownBlock {
            try? FileManager.default.removeItem(at: cacheFolder)
        }

        let database = try makeInMemoryDatabase()
        var cache = ArchiveCache(
            id: id,
            title: "Archive",
            tags: "",
            thumbnail: nil,
            cached: false,
            totalPages: 2,
            toc: nil,
            lastUpdate: Date(timeIntervalSince1970: 1)
        )
        try database.saveCache(&cache)
        let store = TestStore(initialState: CacheFeature.State()) {
            CacheFeature()
        } withDependencies: {
            $0.appDatabase = database
            $0.continuousClock = TestClock()
        }

        let task = await store.send(.load) {
            $0.archives = [
                GridFeature.State(
                    archive: Shared(value: cache.toArchiveItem()),
                    cached: true
                )
            ]
            $0.downloading[id] = PageProgress(current: 0, total: 2)
        }
        await store.receive(.removeItemFromDownloading(id)) {
            $0.downloading.removeValue(forKey: id)
        }
        await task.finish()

        XCTAssertEqual(try database.readCache(id)?.cached, true)
    }

    @MainActor
    func testPageAspectRatiosPrimedAssignsRatiosAndMedianEstimate() async {
        configureReaderDefaults(readDirection: .upDown)
        var initialState = makeState(readDirection: .upDown)
        initialState.pages = makePageStates(count: 3)
        let store = makeTestStore(initialState: initialState)

        await store.send(.pageAspectRatiosPrimed([1: 1.2, 2: 1.5, 3: 1.8])) {
            $0.pages[0].imageAspectRatio = 1.2
            $0.pages[1].imageAspectRatio = 1.5
            $0.pages[2].imageAspectRatio = 1.8
            $0.estimatedPageAspectRatio = 1.5
        }
    }

    @MainActor
    func testPageAspectRatiosPrimedLeavesAlreadyMeasuredPagesUntouched() async {
        configureReaderDefaults(readDirection: .upDown)
        var initialState = makeState(readDirection: .upDown)
        initialState.pages = makePageStates(count: 2)
        initialState.pages[0].imageAspectRatio = 2.0
        let store = makeTestStore(initialState: initialState)

        await store.send(.pageAspectRatiosPrimed([1: 1.2, 2: 1.4])) {
            $0.pages[1].imageAspectRatio = 1.4
            $0.estimatedPageAspectRatio = 2.0
        }
    }

    @MainActor
    func testSplitPageResolutionCopiesAspectRatioAndStoredURLToInsertedSibling() async {
        configureReaderDefaults(splitWideImage: true)
        var initialState = makeState(progress: 1)
        initialState.$splitImage = SharedReader(value: true)
        initialState.pages = makePageStates(count: 2)
        initialState.pages[0].imageAspectRatio = 0.7
        let storedURL = URL(fileURLWithPath: "/tmp/archive/1.jpg")
        initialState.pages[0].loadState = .loaded(storedURL)
        initialState.currentPageIndex = 0
        let splittingPageId = initialState.pages[0].id
        let store = makeTestStore(initialState: initialState)

        await store.send(.page(.element(
            id: splittingPageId,
            action: .storedImageResolved(shouldDisplayAsSplitPages: true)
        ))) {
            $0.pages[0].pageMode = .right
            $0.pages[0].loadState = .loaded(storedURL)
            var sibling = loadedPageState(
                archiveId: "archive",
                pageId: "1",
                pageNumber: 1,
                pageMode: .left,
                storedImageURL: storedURL
            )
            sibling.imageAspectRatio = 0.7
            $0.pages.insert(sibling, at: 1)
            $0.estimatedPageAspectRatio = 0.7
        }

        // A split page shows half the source width, so it renders twice as tall relative to its width.
        XCTAssertEqual(store.state.pages[0].displayAspectRatio, 1.4)
        XCTAssertEqual(store.state.pages[1].displayAspectRatio, 1.4)
    }

    @MainActor
    func testReloadingTrailingSplitHalfKeepsItsHalf() async throws {
        try await assertReloadKeepsTrailingSplitHalf(priorityLeft: false)
    }

    @MainActor
    func testReloadingTrailingSplitHalfKeepsItsHalfWithPriorityLeft() async throws {
        try await assertReloadKeepsTrailingSplitHalf(priorityLeft: true)
    }

    @MainActor
    func testFailedReloadOfSplitHalfRestoresSibling() async throws {
        try await configureTestServer()
        configureReaderDefaults(splitWideImage: true)
        let archiveId = "reload-split-failure"
        stubReaderPageFailure(path: "/1")
        let fixture = makeLoadedSplitPageFixture(archiveId: archiveId, priorityLeft: false)
        let store = makeTestStore(initialState: fixture.state)
        store.exhaustivity = .off

        await store.send(.page(.element(id: fixture.trailingId, action: .load(true)))) {
            $0.pages[id: fixture.trailingId]?.loadState = .loading()
            $0.pages[id: fixture.leadingId]?.loadState = .loaded(awaitingSiblingReload: true)
        }
        await store.receive(\.page[id: fixture.trailingId].setError)
        await store.finish()

        XCTAssertEqual(store.state.pages.map(\.id), [fixture.leadingId, fixture.trailingId])
        XCTAssertEqual(store.state.pages[id: fixture.trailingId]?.pageMode, .left)
        if case let .failed(message) = store.state.pages[id: fixture.trailingId]?.loadState {
            XCTAssertFalse(message.isEmpty)
        } else {
            XCTFail("Expected failed state on trailing page")
        }
        XCTAssertNil(store.state.pages[id: fixture.trailingId]?.pendingSplitMode)
        XCTAssertEqual(store.state.pages[id: fixture.leadingId]?.loadState, .loaded())
    }

    @MainActor
    func testFailedReloadOfForwardSplitHalfKeepsBothHalvesOnDiskReloadAndRetry() async throws {
        try await assertFailedReloadPreservesHalvesAfterDiskReloadAndRetry(
            priorityLeft: false,
            backwardEntered: false
        )
        try await assertFailedReloadPreservesHalvesAfterDiskReloadAndRetry(
            priorityLeft: true,
            backwardEntered: false
        )
    }

    @MainActor
    func testFailedReloadOfBackwardEnteredSplitHalfDoesNotInsertThirdPage() async throws {
        try await assertFailedReloadPreservesHalvesAfterDiskReloadAndRetry(
            priorityLeft: false,
            backwardEntered: true
        )
        try await assertFailedReloadPreservesHalvesAfterDiskReloadAndRetry(
            priorityLeft: true,
            backwardEntered: true
        )
    }

    @MainActor
    func testFailedReloadOfLeadingSplitHalfDoesNotInsertThirdPageOnBackwardReturn() async throws {
        try await configureTestServer()
        configureReaderDefaults(splitWideImage: true)
        let archiveId = "reload-leading-split-backward-return"
        let folder = try XCTUnwrap(PageStorage.downloadPath)
            .appendingPathComponent(archiveId, conformingTo: .folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try makeReaderPageData().write(to: folder.appendingPathComponent("1.png"))
        stubReaderPageFailure(path: "/1")

        var fixture = makeLoadedSplitPageFixture(archiveId: archiveId, priorityLeft: false)
        fixture.state.currentPageIndex = 0
        let store = makeTestStore(initialState: fixture.state) { $0.continuousClock = ImmediateClock() }
        store.exhaustivity = .off

        await store.send(.page(.element(id: fixture.leadingId, action: .load(true))))
        await store.receive(\.page[id: fixture.leadingId].setError)
        await store.finish()

        await store.send(.visiblePageChanged(1))
        await store.send(.navigate(.previous, source: .tap))
        XCTAssertNil(store.state.pages[id: fixture.leadingId]?.pendingSplitMode)
        await store.send(.visiblePageChanged(0))
        await store.send(.page(.element(id: fixture.leadingId, action: .load(false))))
        await store.receive(\.page[id: fixture.leadingId].storedImageResolved)
        await store.finish()

        XCTAssertEqual(store.state.pages.map(\.id), [fixture.leadingId, fixture.trailingId])
        XCTAssertEqual(store.state.pages.map(\.pageMode), [.right, .left])
        XCTAssertNil(store.state.pages[id: fixture.leadingId]?.pendingSplitMode)
        assertAllSplitHalvesLoaded(in: store.state, expectedFileName: "1.png")
    }

    @MainActor
    func testForcedReloadClearsPendingSplitResolution() async throws {
        try await configureTestServer()
        configureReaderDefaults(splitWideImage: true)
        stubReaderPageFailure(path: "/1")
        var fixture = makeLoadedSplitPageFixture(archiveId: "reload-clear-pending", priorityLeft: false)
        fixture.state.collectionScrolling = true
        fixture.state.pendingSplitResolutions[fixture.trailingId] = true
        let store = makeTestStore(initialState: fixture.state)
        store.exhaustivity = .off

        await store.send(.page(.element(id: fixture.trailingId, action: .load(true))))
        XCTAssertNil(store.state.pendingSplitResolutions[fixture.trailingId])

        await store.receive(\.page[id: fixture.trailingId].setError)
        await store.finish()

        await store.send(.collectionScrollStarted)
        await store.send(.page(.element(
            id: fixture.trailingId,
            action: .storedImageResolved(shouldDisplayAsSplitPages: true)
        )))
        XCTAssertEqual(store.state.pendingSplitResolutions[fixture.trailingId], true)

        await store.send(.page(.element(id: fixture.trailingId, action: .setError("stale"))))
        XCTAssertNil(store.state.pendingSplitResolutions[fixture.trailingId])
    }

    @MainActor
    func testScrollingAwayDuringInFlightSplitReloadPreservesSplitHalf() async throws {
        try await configureTestServer()
        configureReaderDefaults(splitWideImage: true)
        let archiveId = "reload-split-in-flight-scroll"
        let folder = try XCTUnwrap(PageStorage.downloadPath)
            .appendingPathComponent(archiveId, conformingTo: .folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let imageData = makeReaderPageData()
        stub(condition: isHost("localhost") && isPath("/1") && isMethodGET()) { @Sendable _ in
            _ = release.wait(timeout: .now() + 5)
            return HTTPStubsResponse(data: imageData, statusCode: 200, headers: ["Content-Type": "image/png"])
        }

        let fixture = makeLoadedSplitPageFixture(archiveId: archiveId, priorityLeft: false)
        let store = makeTestStore(initialState: fixture.state) { $0.continuousClock = ImmediateClock() }
        store.exhaustivity = .off

        await store.send(.page(.element(id: fixture.trailingId, action: .load(true))))
        XCTAssertEqual(store.state.pages[id: fixture.trailingId]?.loadState, .loading())
        XCTAssertEqual(store.state.pages[id: fixture.trailingId]?.pageMode, .left)

        await store.send(.visiblePageChanged(0))
        await store.send(.visiblePageChanged(1))
        XCTAssertEqual(store.state.pages[id: fixture.trailingId]?.loadState, .loading())
        XCTAssertNil(store.state.pages[id: fixture.trailingId]?.pendingSplitMode)
        XCTAssertEqual(store.state.pages[id: fixture.trailingId]?.pageMode, .left)

        release.signal()
        await store.receive(\.page[id: fixture.trailingId].storedImageResolved)
        await store.finish()

        XCTAssertEqual(store.state.pages.map(\.id), [fixture.leadingId, fixture.trailingId])
        XCTAssertEqual(store.state.pages.map(\.pageMode), [.right, .left])
        assertAllSplitHalvesLoaded(in: store.state, expectedFileName: "1.png")
    }

    @MainActor
    func testReloadingSplitHalfThatIsNoLongerWideCollapsesToOnePage() async throws {
        try await configureTestServer()
        configureReaderDefaults(splitWideImage: true)
        let archiveId = "reload-split-narrow"
        let folder = try XCTUnwrap(PageStorage.downloadPath)
            .appendingPathComponent(archiveId, conformingTo: .folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        stubReaderPage(path: "/1", data: makeReaderPageData(size: CGSize(width: 100, height: 200)))
        let fixture = makeLoadedSplitPageFixture(archiveId: archiveId, priorityLeft: false)
        let store = makeTestStore(initialState: fixture.state)
        store.exhaustivity = .off

        await store.send(.page(.element(id: fixture.trailingId, action: .load(true))))
        await store.receive(\.page[id: fixture.trailingId].storedImageResolved)
        await store.finish()

        XCTAssertEqual(store.state.pages.map(\.id), [fixture.leadingId])
        XCTAssertEqual(store.state.pages.map(\.pageMode), [.normal])
        XCTAssertEqual(store.state.currentPageIndex, 0)
    }

    @MainActor
    private func assertReloadKeepsTrailingSplitHalf(
        priorityLeft: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        try await configureTestServer()
        configureReaderDefaults(splitWideImage: true, splitPiorityLeft: priorityLeft)
        let archiveId = "reload-split-\(priorityLeft ? "left" : "right")"
        let folder = try XCTUnwrap(PageStorage.downloadPath)
            .appendingPathComponent(archiveId, conformingTo: .folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        stubReaderPage(path: "/1", data: makeReaderPageData())
        let fixture = makeLoadedSplitPageFixture(archiveId: archiveId, priorityLeft: priorityLeft)
        let leadingMode = PageMode.preferredSplitMode(priorityLeft: priorityLeft)
        let trailingMode = PageMode.trailingSplitMode(priorityLeft: priorityLeft)
        let store = makeTestStore(initialState: fixture.state)
        store.exhaustivity = .off

        await store.send(.page(.element(id: fixture.trailingId, action: .load(true)))) {
            $0.pages[id: fixture.trailingId]?.loadState = .loading()
            $0.pages[id: fixture.leadingId]?.loadState = .loaded(awaitingSiblingReload: true)
        }
        XCTAssertEqual(store.state.pages[id: fixture.trailingId]?.pageMode, trailingMode)
        XCTAssertNil(store.state.pages[id: fixture.trailingId]?.pendingSplitMode)
        await store.receive(\.page[id: fixture.trailingId].storedImageResolved)
        await store.finish()

        XCTAssertEqual(
            store.state.pages.map(\.id),
            [fixture.leadingId, fixture.trailingId],
            file: file,
            line: line
        )
        XCTAssertEqual(
            store.state.pages.map(\.pageMode),
            [leadingMode, trailingMode],
            file: file,
            line: line
        )
        assertAllSplitHalvesLoaded(in: store.state, expectedFileName: "1.png", file: file, line: line)
        XCTAssertEqual(
            store.state.pages.map(\.imageAspectRatio),
            [0.5, 0.5],
            file: file,
            line: line
        )
        XCTAssertEqual(store.state.currentPageIndex, 1, file: file, line: line)
    }

    @MainActor
    private func assertFailedReloadPreservesHalvesAfterDiskReloadAndRetry(
        priorityLeft: Bool,
        backwardEntered: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        try await configureTestServer()
        configureReaderDefaults(splitWideImage: true, splitPiorityLeft: priorityLeft)
        let entry = backwardEntered ? "backward" : "forward"
        let priority = priorityLeft ? "left" : "right"
        let archiveId = "reload-split-recover-\(entry)-\(priority)"
        let folder = try XCTUnwrap(PageStorage.downloadPath).appendingPathComponent(archiveId, conformingTo: .folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try makeReaderPageData().write(to: folder.appendingPathComponent("1.png"))

        let failureStub = stubReaderPageFailure(path: "/1")
        let fixture = makeLoadedSplitPageFixture(
            archiveId: archiveId, priorityLeft: priorityLeft, backwardEntered: backwardEntered
        )
        let store = makeTestStore(initialState: fixture.state) { $0.continuousClock = ImmediateClock() }
        store.exhaustivity = .off

        await store.send(.page(.element(id: fixture.trailingId, action: .load(true))))
        await store.receive(\.page[id: fixture.trailingId].setError)
        await store.finish()
        assertSplitPair(in: store.state, fixture: fixture, priorityLeft: priorityLeft, expectFailedTrailing: true,
                        file: file, line: line)

        await store.send(.visiblePageChanged(0))
        await store.send(.visiblePageChanged(1))
        await store.send(.page(.element(id: fixture.trailingId, action: .load(false))))
        await store.receive(\.page[id: fixture.trailingId].storedImageResolved)
        await store.finish()
        assertSplitPair(in: store.state, fixture: fixture, priorityLeft: priorityLeft, expectedAspectRatio: 0.5,
                        file: file, line: line)

        await store.send(.page(.element(id: fixture.trailingId, action: .load(true))))
        await store.receive(\.page[id: fixture.trailingId].setError)
        await store.finish()

        HTTPStubs.removeStub(failureStub)
        stubReaderPage(path: "/1", data: makeReaderPageData(size: CGSize(width: 400, height: 100)))
        await store.send(.page(.element(id: fixture.trailingId, action: .load(true))))
        await store.receive(\.page[id: fixture.trailingId].storedImageResolved)
        await store.finish()
        assertSplitPair(in: store.state, fixture: fixture, priorityLeft: priorityLeft, expectedAspectRatio: 0.25,
                        file: file, line: line)
    }

    private func assertSplitPair(
        in state: ArchiveReaderFeature.State,
        fixture: LoadedSplitPageFixture,
        priorityLeft: Bool,
        expectFailedTrailing: Bool = false,
        expectedAspectRatio: Double? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let leadingMode = PageMode.preferredSplitMode(priorityLeft: priorityLeft)
        let trailingMode = PageMode.trailingSplitMode(priorityLeft: priorityLeft)
        XCTAssertEqual(state.pages.map(\.id), [fixture.leadingId, fixture.trailingId], file: file, line: line)
        XCTAssertEqual(state.pages.map(\.pageMode), [leadingMode, trailingMode], file: file, line: line)
        XCTAssertNil(state.pages[id: fixture.trailingId]?.pendingSplitMode, file: file, line: line)
        if expectFailedTrailing {
            if case .failed = state.pages[id: fixture.trailingId]?.loadState {} else {
                XCTFail("Expected failed loadState", file: file, line: line)
            }
        } else {
            assertAllSplitHalvesLoaded(in: state, expectedFileName: "1.png", file: file, line: line)
        }
        if let expectedAspectRatio {
            XCTAssertEqual(
                state.pages.map(\.imageAspectRatio),
                [expectedAspectRatio, expectedAspectRatio],
                file: file,
                line: line
            )
        }
    }

    private func assertAllSplitHalvesLoaded(
        in state: ArchiveReaderFeature.State,
        expectedFileName: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for page in state.pages {
            if case let .loaded(url, awaitingSiblingReload) = page.loadState {
                XCTAssertFalse(awaitingSiblingReload, file: file, line: line)
                XCTAssertEqual(url?.lastPathComponent, expectedFileName, file: file, line: line)
            } else {
                XCTFail("Expected loaded state, got \(page.loadState)", file: file, line: line)
            }
        }
    }

    @MainActor
    func testLoadingStoredPageKeepsItsURLAndForcedReloadClearsIt() async throws {
        let state = PageFeature.State(archiveId: UUID().uuidString, pageId: "/stored-url", pageNumber: 1, cached: true)
        let folder = try XCTUnwrap(state.folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let pageURL = folder.appendingPathComponent("1.jpg")
        try makeReaderPageData().write(to: pageURL)
        let store = TestStore(initialState: state) { PageFeature() }
        store.exhaustivity = .off

        await store.send(.load(false))
        await store.receive(\.storedImageResolved)
        guard case let .loaded(loadedURL, false) = store.state.loadState else {
            return XCTFail("Expected loaded state, got \(store.state.loadState)")
        }
        XCTAssertEqual(loadedURL?.standardizedFileURL, pageURL.standardizedFileURL)
        XCTAssertNotNil(store.state.imageAspectRatio)

        await store.send(.load(true)) {
            $0.loadState = .loading()
        }
        await store.receive(\.setError)
        await store.finish()
        if case .failed = store.state.loadState {} else {
            XCTFail("Expected failed state, got \(store.state.loadState)")
        }
    }

    @MainActor
    func testPageCellRendersFromStoredURLAndShowsErrorsOnConfigure() async throws {
        let imageURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("stored-url-\(UUID().uuidString).jpg")
        let good = makeReaderPageData()
        try good.write(to: imageURL)
        defer { try? FileManager.default.removeItem(at: imageURL) }
        let loaded = PageFeature.State(
            archiveId: UUID().uuidString,
            pageId: "/cell-url",
            pageNumber: 1,
            pageMode: .normal,
            loadState: .loaded(imageURL)
        )
        let cell = UIPageCell(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        cell.configure(with: Store(initialState: loaded) { PageFeature() }, fitPageWidth: false,
                       showsStamps: false, onCreateStamp: { _ in }, onEditStamp: { _ in })

        let rendered = visibleSubviews(of: UIImageView.self, in: cell).compactMap(\.image).last
        XCTAssertEqual(rendered?.isSymbolImage, false)
        XCTAssertEqual(rendered?.cgImage?.width, UIImage(data: good)?.cgImage?.width)

        var failed = PageFeature.State(
            archiveId: UUID().uuidString,
            pageId: "/cell-error",
            pageNumber: 1,
            pageMode: .left,
            loadState: .failed("Page failed"),
            cached: true
        )
        let folder = try XCTUnwrap(failed.folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try good.write(to: folder.appendingPathComponent("1.png"))
        failed.$splitImage = SharedReader(value: true)
        let failedStore = Store(initialState: failed) { PageFeature() }
        cell.configure(with: failedStore, fitPageWidth: false,
                       showsStamps: false, onCreateStamp: { _ in }, onEditStamp: { _ in })

        XCTAssertTrue(visibleSubviews(of: UILabel.self, in: cell).contains { $0.text == "Page failed" })

        await failedStore.send(.load(false)).finish()
        await Task.yield()
        XCTAssertFalse(visibleSubviews(of: UILabel.self, in: cell).contains { $0.text == "Page failed" })
        let splitRendered = visibleSubviews(of: UIImageView.self, in: cell).compactMap(\.image).last
        XCTAssertEqual(splitRendered?.isSymbolImage, false)
        XCTAssertEqual(splitRendered?.cgImage?.width, 100)
    }

    @MainActor
    func testSplitPageResolutionBeforeCurrentPreservesVisiblePage() async {
        configureReaderDefaults(splitWideImage: true)
        var initialState = makeState(progress: 3)
        initialState.$splitImage = SharedReader(value: true)
        initialState.pages = makePageStates(count: 4)
        initialState.currentPageIndex = 2
        let splittingPageId = initialState.pages[0].id
        let store = makeTestStore(initialState: initialState)

        await store.send(.page(.element(
            id: splittingPageId,
            action: .storedImageResolved(shouldDisplayAsSplitPages: true)
        ))) {
            $0.pages[0].pageMode = .right
            $0.pages[0].loadState = .loaded()
            $0.pages.insert(
                loadedPageState(
                    archiveId: "archive",
                    pageId: "1",
                    pageNumber: 1,
                    pageMode: .left
                ),
                at: 1
            )
            $0.currentPageIndex = 3
        }
    }

    @MainActor
    func testSplitPageResolutionForCurrentPageDoesNotForceRescroll() async {
        configureReaderDefaults(splitWideImage: true)
        var initialState = makeState(progress: 3)
        initialState.$splitImage = SharedReader(value: true)
        initialState.pages = makePageStates(count: 4)
        initialState.currentPageIndex = 2
        let splittingPageId = initialState.pages[2].id
        let store = makeTestStore(initialState: initialState)

        await store.send(.page(.element(
            id: splittingPageId,
            action: .storedImageResolved(shouldDisplayAsSplitPages: true)
        ))) {
            $0.pages[2].pageMode = .right
            $0.pages[2].loadState = .loaded()
            $0.pages.insert(
                loadedPageState(
                    archiveId: "archive",
                    pageId: "3",
                    pageNumber: 3,
                    pageMode: .left
                ),
                at: 3
            )
        }
    }

    @MainActor
    func testSplitPageResolutionBeforeTrailingCurrentPreservesVisiblePage() async {
        configureReaderDefaults(splitWideImage: true)
        var initialState = makeState(progress: 2)
        initialState.$splitImage = SharedReader(value: true)
        var pages = makePageStates(count: 3)
        pages[1].pageMode = .left
        pages[1].loadState = .loaded()
        initialState.pages = pages
        initialState.currentPageIndex = 1
        let splittingPageId = initialState.pages[1].id
        let store = makeTestStore(initialState: initialState)

        await store.send(.page(.element(
            id: splittingPageId,
            action: .storedImageResolved(shouldDisplayAsSplitPages: true)
        ))) {
            $0.pages.insert(
                loadedPageState(
                    archiveId: "archive",
                    pageId: "2",
                    pageNumber: 2,
                    pageMode: .right
                ),
                at: 1
            )
            $0.currentPageIndex = 2
        }
    }

    @MainActor
    func testSplitPageResolutionUsesPendingTrailingModeForUnloadedCurrentPage() async {
        configureReaderDefaults(splitWideImage: true)
        var initialState = makeState(progress: 2)
        initialState.$splitImage = SharedReader(value: true)
        initialState.pages = makePageStates(count: 3)
        initialState.pages[1].pendingSplitMode = .left
        initialState.currentPageIndex = 1
        let splittingPageId = initialState.pages[1].id
        let store = makeTestStore(initialState: initialState)

        await store.send(.page(.element(
            id: splittingPageId,
            action: .storedImageResolved(shouldDisplayAsSplitPages: true)
        ))) {
            $0.pages.insert(
                loadedPageState(
                    archiveId: "archive",
                    pageId: "2",
                    pageNumber: 2,
                    pageMode: .right
                ),
                at: 1
            )
            $0.pages[2].pageMode = .left
            $0.pages[2].pendingSplitMode = nil
            $0.pages[2].loadState = .loaded()
            $0.currentPageIndex = 2
        }
    }

    @MainActor
    func testQueuedSplitPageResolutionAppliesWhenCollectionStopsScrolling() async {
        configureReaderDefaults(splitWideImage: true)
        var initialState = makeState(progress: 2)
        initialState.$splitImage = SharedReader(value: true)
        initialState.pages = makePageStates(count: 3)
        initialState.currentPageIndex = 1
        let splittingPageId = initialState.pages[1].id
        let store = makeTestStore(initialState: initialState)

        await store.send(.collectionScrollStarted) {
            $0.collectionScrolling = true
        }
        await store.send(.page(.element(
            id: splittingPageId,
            action: .storedImageResolved(shouldDisplayAsSplitPages: true)
        ))) {
            $0.pendingSplitResolutions[splittingPageId] = true
        }
        await store.send(.collectionScrollEnded) {
            $0.collectionScrolling = false
            $0.pendingSplitResolutions = [:]
            $0.pages[1].pageMode = .right
            $0.pages[1].loadState = .loaded()
            $0.pages.insert(
                loadedPageState(
                    archiveId: "archive",
                    pageId: "2",
                    pageNumber: 2,
                    pageMode: .left
                ),
                at: 2
            )
        }
    }

    @MainActor
    func testQueuedSplitPageResolutionPreservesVisiblePageAfterInsertionBeforeCurrent() async {
        configureReaderDefaults(splitWideImage: true)
        var initialState = makeState(progress: 3)
        initialState.$splitImage = SharedReader(value: true)
        initialState.pages = makePageStates(count: 4)
        initialState.currentPageIndex = 2
        initialState.collectionScrolling = true
        let splittingPageId = initialState.pages[0].id
        let store = makeTestStore(initialState: initialState)

        await store.send(.page(.element(
            id: splittingPageId,
            action: .storedImageResolved(shouldDisplayAsSplitPages: true)
        ))) {
            $0.pendingSplitResolutions[splittingPageId] = true
        }
        await store.send(.collectionScrollEnded) {
            $0.collectionScrolling = false
            $0.pendingSplitResolutions = [:]
            $0.pages[0].pageMode = .right
            $0.pages[0].loadState = .loaded()
            $0.pages.insert(
                loadedPageState(
                    archiveId: "archive",
                    pageId: "1",
                    pageNumber: 1,
                    pageMode: .left
                ),
                at: 1
            )
            $0.currentPageIndex = 3
        }
    }

    @MainActor
    func testUIPageCollectionConsumesPendingScrollRequestAfterPagesLoad() async {
        configureReaderDefaults()
        var initialState = makeState(progress: 2)
        initialState.pages = makeDisplayedPageStates(count: 4)
        // As when an archive opens: the restored page is already current and waits to be scrolled to.
        initialState.currentPageIndex = 1
        initialState.scrollRequest = ScrollRequest(targetPageIndex: 1, source: .initialRestore, animated: false)

        let store = Store(initialState: initialState) {
            ArchiveReaderFeature()
        } withDependencies: {
            $0.continuousClock = ImmediateClock()
        }
        let controller = UIPageCollectionController(store: store)

        // Setting the frame loads the view at its real size, so the request is consumed at that size.
        controller.view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        controller.view.layoutIfNeeded()
        await Task.yield()
        await Task.yield()
        await waitForScrollRequestToFinish(store)

        XCTAssertNil(store.scrollRequest)
        XCTAssertEqual(controller.collectionView.contentOffset.x, 320, accuracy: 1)
        XCTAssertEqual(store.currentPageIndex, 1)
    }

    @MainActor
    func testUIPageCollectionTurnsImmediatelyWhenPageFlipAnimationIsDisabled() async {
        configureReaderDefaults()
        var initialState = makeState(progress: 1)
        initialState.$disablePageFlipAnimation = SharedReader(value: true)
        initialState.pages = makeDisplayedPageStates(count: 4)
        let store = Store(initialState: initialState) {
            ArchiveReaderFeature()
        } withDependencies: {
            $0.continuousClock = ImmediateClock()
            $0.uuid = .incrementing
        }
        let controller = UIPageCollectionController(store: store)

        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        controller.view.layoutIfNeeded()
        await Task.yield()
        await Task.yield()
        XCTAssertTrue(store.disablePageFlipAnimation)

        store.send(.navigate(.next, source: .tap))
        await waitForScrollRequestToFinish(store)
        controller.collectionView.layoutIfNeeded()

        XCTAssertEqual(
            controller.collectionView.contentOffset.x,
            controller.collectionView.bounds.width,
            accuracy: 1
        )
        XCTAssertFalse(store.collectionScrolling)
    }

    @MainActor
    func testUIPageCollectionPreloadsNextPageAfterInitialRestore() async throws {
        configureReaderDefaults()
        let (store, controller) = try makeInitialRestoreReader(
            archiveId: "initial-preload",
            pageCount: 3,
            targetPageIndex: 0
        )
        await waitForScrollRequestToFinish(store)
        await waitForPageToLoad(store, pageId: "2-normal")

        assertPageSettled(store, pageId: "2-normal")
        _ = controller
    }

    @MainActor
    func testUIPageCollectionPreloadsNextSpreadAfterInitialRestore() async throws {
        configureReaderDefaults(doublePageLayout: true)
        let (store, controller) = try makeInitialRestoreReader(
            archiveId: "spread-preload",
            pageCount: 5,
            targetPageIndex: 1,
            doublePageLayout: true
        )
        await waitForScrollRequestToFinish(store)
        await waitForPageToLoad(store, pageId: "3-normal")
        await waitForPageToLoad(store, pageId: "4-normal")

        assertPageSettled(store, pageId: "3-normal")
        assertPageSettled(store, pageId: "4-normal")
        _ = controller
    }

    @MainActor
    func testUIPageCollectionPreloadsNextPageInVerticalReader() async throws {
        configureReaderDefaults(readDirection: .upDown)
        // Pages are 448pt tall at this width, so in a 440pt viewport page 3 is not on screen and only
        // the preload can load it.
        let (store, controller) = try makeInitialRestoreReader(
            archiveId: "vertical-preload",
            pageCount: 4,
            targetPageIndex: 1,
            readDirection: .upDown,
            viewSize: CGSize(width: 320, height: 440)
        )
        await waitForScrollRequestToFinish(store)
        await waitForPageToLoad(store, pageId: "3-normal")

        XCTAssertFalse(controller.collectionView.indexPathsForVisibleItems.contains(IndexPath(item: 2, section: 0)))
        assertPageSettled(store, pageId: "3-normal")
    }

    @MainActor
    func testUIPageCollectionDoesNotOverwriteRestoredPageDuringInitialSnapshot() async {
        configureReaderDefaults()
        var initialState = makeState(progress: 3)
        initialState.pages = makeDisplayedPageStates(count: 4)
        initialState.currentPageIndex = 2

        let store = Store(initialState: initialState) {
            ArchiveReaderFeature()
        } withDependencies: {
            $0.continuousClock = ImmediateClock()
        }
        let controller = UIPageCollectionController(store: store)

        controller.loadViewIfNeeded()
        await Task.yield()
        await Task.yield()

        XCTAssertEqual(store.currentPageIndex, 2)
        XCTAssertEqual(store.allArchives[id: "archive"]?.wrappedValue.progress, 3)
    }

    @MainActor
    func testUIPageCollectionShiftsSpreadItemsWhenToggledFromSecondPage() async {
        configureReaderDefaults()
        var initialState = makeState(progress: 2)
        initialState.pages = makeDisplayedPageStates(count: 5)
        initialState.currentPageIndex = 1
        let expectedItems = [ReaderCollectionItem.spreadPlaceholder]
            + initialState.pages.map { ReaderCollectionItem.page($0.id) }

        let store = Store(initialState: initialState) {
            ArchiveReaderFeature()
        } withDependencies: {
            $0.continuousClock = ImmediateClock()
            $0.uuid = .incrementing
        }
        let controller = UIPageCollectionController(store: store)

        controller.loadViewIfNeeded()
        await Task.yield()
        await store.send(.pageLayoutModeChanged(.double)).finish()
        await Task.yield()
        await Task.yield()
        await waitForScrollRequestToFinish(store)

        XCTAssertEqual(store.spreadPairingOffset, 1)
        let collectionItems = controller.dataSource.snapshot().itemIdentifiers
        XCTAssertEqual(collectionItems, expectedItems)
        XCTAssertEqual(collectionItems[2], .page(initialState.pages[1].id))
        XCTAssertEqual(collectionItems[3], .page(initialState.pages[2].id))
        XCTAssertNil(store.scrollRequest)
    }

    @MainActor
    func testUIPageCollectionRepeatedDoublePageTogglesStayAlignedToSpreadBoundary() async {
        configureReaderDefaults()
        var initialState = makeState(progress: 2)
        initialState.pages = makeDisplayedPageStates(count: 5)
        initialState.currentPageIndex = 1

        let store = Store(initialState: initialState) {
            ArchiveReaderFeature()
        } withDependencies: {
            $0.continuousClock = ImmediateClock()
            $0.uuid = .incrementing
        }
        let controller = UIPageCollectionController(store: store)

        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        controller.view.layoutIfNeeded()
        await Task.yield()
        await Task.yield()

        store.send(.pageLayoutModeChanged(.double))
        store.send(.pageLayoutModeChanged(.single))
        store.send(.pageLayoutModeChanged(.double))
        await Task.yield()
        await Task.yield()
        await Task.yield()
        await waitForScrollRequestToFinish(store)
        controller.collectionView.layoutIfNeeded()

        let viewportWidth = controller.collectionView.bounds.width
        let remainder = controller.collectionView.contentOffset.x
            .truncatingRemainder(dividingBy: viewportWidth)
        XCTAssertEqual(remainder, 0, accuracy: 1)
        XCTAssertNil(store.scrollRequest)
    }

    @MainActor
    func testUIPageCollectionPreservesVisiblePageWhenSplitSiblingIsInsertedBeforeIt() async {
        configureReaderDefaults(splitWideImage: true)
        var initialState = makeState(progress: 2)
        initialState.$splitImage = SharedReader(value: true)
        var pages = makeDisplayedPageStates(count: 3)
        pages[1].pageMode = .left
        pages[1].loadState = .loaded()
        initialState.pages = pages
        initialState.currentPageIndex = 1

        let store = Store(initialState: initialState) {
            ArchiveReaderFeature()
        } withDependencies: {
            $0.continuousClock = ImmediateClock()
        }
        let controller = UIPageCollectionController(store: store)

        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        controller.view.layoutIfNeeded()
        await Task.yield()
        await Task.yield()

        let pageWidth = controller.collectionView.bounds.width
        XCTAssertGreaterThan(pageWidth, 0)
        controller.collectionView.setContentOffset(CGPoint(x: pageWidth, y: 0), animated: false)
        controller.collectionView.layoutIfNeeded()

        let visiblePageId = store.pages[1].id
        store.send(.page(.element(
            id: visiblePageId,
            action: .storedImageResolved(shouldDisplayAsSplitPages: true)
        )))
        await Task.yield()
        await Task.yield()
        controller.collectionView.layoutIfNeeded()

        XCTAssertEqual(store.currentPageIndex, 2)
        XCTAssertEqual(controller.collectionView.contentOffset.x, pageWidth * 2, accuracy: 1)
    }

    @MainActor
    func testUIPageCollectionQueuesPriorityLeftBackwardSplitDuringAnimatedScroll() async {
        configureReaderDefaults(splitWideImage: true, splitPiorityLeft: true)
        var initialState = makeState(progress: 3)
        initialState.$splitImage = SharedReader(value: true)
        initialState.$piorityLeft = SharedReader(value: true)
        initialState.pages = makeDisplayedPageStates(count: 3)
        initialState.currentPageIndex = 2

        let store = Store(initialState: initialState) {
            ArchiveReaderFeature()
        } withDependencies: {
            $0.continuousClock = ImmediateClock()
            $0.uuid = .incrementing
        }
        let controller = UIPageCollectionController(store: store)

        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        controller.view.layoutIfNeeded()
        await Task.yield()
        await Task.yield()

        let pageWidth = controller.collectionView.bounds.width
        XCTAssertGreaterThan(pageWidth, 0)
        controller.collectionView.setContentOffset(CGPoint(x: pageWidth * 2, y: 0), animated: false)
        controller.collectionView.layoutIfNeeded()

        store.send(.navigate(.previous, source: .tap))
        await Task.yield()
        store.send(.collectionScrollStarted)
        controller.collectionView.setContentOffset(CGPoint(x: pageWidth * 1.5, y: 0), animated: false)
        XCTAssertTrue(store.collectionScrolling)

        let targetPageId = store.pages[1].id
        store.send(
            .page(
                .element(
                    id: targetPageId,
                    action: .setStoredImage(shouldDisplayAsSplitPages: true)
                )
            )
        )
        await Task.yield()
        await Task.yield()
        controller.collectionView.layoutIfNeeded()

        XCTAssertEqual(store.pendingSplitResolutions[targetPageId], true)
        XCTAssertEqual(store.pages.count, 3)
    }

    @MainActor
    func testUIArchiveReaderControllerObservesNavigationBarAfterLateNavigationAttachment() async {
        configureReaderDefaults()
        var initialState = makeState(progress: 2)
        initialState.pages = makeDisplayedPageStates(count: 4)

        let store = Store(initialState: initialState) {
            ArchiveReaderFeature()
        }
        let controller = UIArchiveReaderController(store: store)

        controller.loadViewIfNeeded()
        let navigationController = UINavigationController(rootViewController: controller)
        navigationController.loadViewIfNeeded()

        XCTAssertFalse(navigationController.isNavigationBarHidden)

        store.send(.toggleControlUi(true))
        await Task.yield()

        XCTAssertTrue(navigationController.isNavigationBarHidden)

        store.send(.toggleControlUi(false))
        await Task.yield()

        XCTAssertFalse(navigationController.isNavigationBarHidden)
    }

    @MainActor
    func testUIArchiveReaderControllerLeavesNavigationBarRestoreToDestination() {
        configureReaderDefaults()
        let store = Store(initialState: makeState(progress: 2)) {
            ArchiveReaderFeature()
        }
        let controller = UIArchiveReaderController(store: store)
        let navigationController = UINavigationController(rootViewController: controller)
        navigationController.loadViewIfNeeded()
        controller.loadViewIfNeeded()
        navigationController.setNavigationBarHidden(true, animated: false)

        controller.viewWillDisappear(false)

        XCTAssertTrue(navigationController.isNavigationBarHidden)
    }

    @MainActor
    func testReaderStackKeepsSliderPreviewWhileCoveredAndCancelsEffectsOnPop() async throws {
        configureReaderDefaults()
        try await configureTestServer()
        let clock = TestClock()
        stub(condition: isHost("localhost") && isPath("/api/minion/42") && isMethodGET()) { @Sendable _ in
            HTTPStubsResponse(
                jsonObject: ["state": "active"],
                statusCode: 200,
                headers: ["Content-Type": "application/json"]
            )
        }
        var readerState = makeState(progress: 2)
        readerState.pages = makeDisplayedPageStates(count: 4)
        readerState.sliderPreview.previewVisible = true
        readerState.sliderPreview.previewPageIndex = 1
        readerState.sliderPreview.previewImageURL = URL(fileURLWithPath: "/tmp/preview.jpg")
        readerState.sliderPreview.previewLoading = true
        readerState.sliderPreview.thumbnailJobsById = [42: "archive"]
        readerState.sliderPreview.readyThumbnailPages = Set([1, 2])
        readerState.sliderPreview.previewStatus = [1: .stored, 2: .fetching]

        var libraryState = LibraryFeature.State()
        libraryState.path.append(.reader(readerState))
        let store = TestStore(initialState: libraryState) {
            LibraryFeature()
        } withDependencies: {
            $0.continuousClock = clock
        }
        store.timeout = .seconds(5)
        store.exhaustivity = .off

        let readerID = try XCTUnwrap(store.state.path.ids.first)
        await store.send(.path(.element(
            id: readerID,
            action: .reader(.sliderPreview(.pollThumbnailJob(42, archiveId: "archive")))
        )))

        // Covering the reader with details keeps its preview state intact on the stack.
        await store.send(.path(.element(id: readerID, action: .reader(.openDetailsTapped))))
        guard case let .reader(coveredReader) = store.state.path[id: readerID] else {
            return XCTFail("Expected reader to remain in stack beneath details")
        }
        XCTAssertTrue(coveredReader.sliderPreview.previewVisible)
        XCTAssertEqual(coveredReader.sliderPreview.thumbnailJobsById, [42: "archive"])

        // Popping the reader from the stack cancels its in-flight polling effect automatically.
        await store.send(.path(.popFrom(id: readerID)))
        store.exhaustivity = .on
        await store.finish()
        XCTAssertTrue(store.state.path.isEmpty)
    }

    @MainActor
    func testPoppingReaderImmediatelyAfterStartingSliderPreviewPrefetchDoesNotEmitToMissingElement() async throws {
        configureReaderDefaults()
        try await configureTestServer()
        let archiveId = "pop-race-\(UUID().uuidString)"
        let previewFolder = sliderPreviewURL(archiveId: archiveId, pageNumber: 1).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: previewFolder, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: previewFolder)
        }
        try writeSliderPreview(archiveId: archiveId, pageNumber: 1)
        stubSliderPreviewThumbnails(archiveId: archiveId, delay: 5)
        var readerState = makeState(archiveId: archiveId, progress: 1)
        readerState.pages = makePageStates(count: 6, archiveId: archiveId)

        var libraryState = LibraryFeature.State()
        libraryState.path.append(.reader(readerState))
        let store = TestStore(initialState: libraryState) { LibraryFeature() }
        store.timeout = .seconds(5)
        store.exhaustivity = .off
        let readerID = try XCTUnwrap(store.state.path.ids.first)

        await store.send(.path(.element(
            id: readerID,
            action: .reader(.sliderPreview(.thumbnailsQueued([readyThumbnailQueueResult(archiveId: archiveId)])))
        )))
        await store.receive(\.path[id: readerID].reader.sliderPreview.previewFetched)
        await store.send(.path(.popFrom(id: readerID)))
        store.exhaustivity = .on
        await store.finish()

        XCTAssertTrue(store.state.path.isEmpty)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: sliderPreviewURL(archiveId: archiveId, pageNumber: 6).path)
        )
    }

    @MainActor
    func testDeletingArchiveImmediatelyAfterStartingSliderPreviewPrefetchDoesNotEmitToMissingElement() async throws {
        configureReaderDefaults()
        try await configureTestServer()
        let archiveId = "delete-race-\(UUID().uuidString)"
        let previewFolder = sliderPreviewURL(archiveId: archiveId, pageNumber: 1).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: previewFolder, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: previewFolder)
        }
        try writeSliderPreview(archiveId: archiveId, pageNumber: 1)
        stubSliderPreviewThumbnails(archiveId: archiveId, delay: 5)
        var readerState = makeState(archiveId: archiveId, progress: 1)
        readerState.pages = makePageStates(count: 6, archiveId: archiveId)

        var libraryState = LibraryFeature.State()
        libraryState.path.append(.reader(readerState))
        let store = TestStore(initialState: libraryState) { LibraryFeature() }
        store.timeout = .seconds(5)
        store.exhaustivity = .off
        let readerID = try XCTUnwrap(store.state.path.ids.first)
        await store.send(.path(.element(id: readerID, action: .reader(.openDetailsTapped))))
        let detailsID = try XCTUnwrap(store.state.path.ids.last)

        await store.send(.path(.element(
            id: readerID,
            action: .reader(.sliderPreview(.thumbnailsQueued([readyThumbnailQueueResult(archiveId: archiveId)])))
        )))
        await store.receive(\.path[id: readerID].reader.sliderPreview.previewFetched)
        await store.send(.path(.element(id: detailsID, action: .details(.deleteSuccess))))
        store.exhaustivity = .on
        await store.finish()

        XCTAssertTrue(store.state.path.isEmpty)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: sliderPreviewURL(archiveId: archiveId, pageNumber: 6).path)
        )
    }

    @MainActor
    func testAutoPageTickRequestsNextPage() async {
        configureReaderDefaults(autoPageInterval: 1)
        let clock = TestClock()
        var initialState = makeState(progress: 2, autoPageInterval: 1)
        initialState.pages = makePageStates(count: 3)
        initialState.currentPageIndex = 1
        initialState.pages[1].loadState = .loaded()
        let store = makeTestStore(initialState: initialState) {
            $0.continuousClock = clock
        }

        await store.send(.autoPageTick)
        await clock.advance(by: .seconds(1))

        await store.receive(.navigate(.next, source: .autoPage)) {
            $0.scrollRequest = makeScrollRequest(
                id: 0,
                targetPageIndex: 2,
                source: .autoPage,
                animated: true
            )
        }
        await store.receive(.setLastAutoPageIndex(1)) {
            $0.lastAutoPageIndex = 1
        }
        await store.receive(.autoPageTick)
        await store.send(.toggleControlUi(false)) {
            $0.lastAutoPageIndex = nil
        }
    }

    @MainActor
    func testSliderDragChangeAfterEndDoesNotReopenPreview() async {
        configureReaderDefaults()
        var initialState = makeState(progress: 2)
        initialState.pages = makePageStates(count: 4)
        initialState.sliderPreview.draftIndex = 3
        initialState.sliderPreview.dragging = true
        initialState.sliderPreview.previewVisible = true
        initialState.sliderPreview.previewPageIndex = 3
        let store = makeTestStore(initialState: initialState)

        await store.send(.sliderPreview(.dragEnded)) {
            $0.sliderPreview.draftIndex = nil
            $0.sliderPreview.dragging = false
            $0.sliderPreview.previewVisible = false
            $0.sliderPreview.previewPageIndex = nil
            $0.sliderPreview.previewImageURL = nil
            $0.sliderPreview.previewLoading = false
        }
        await store.receive(.requestJump(3, source: .slider)) {
            $0.scrollRequest = makeScrollRequest(
                id: 0,
                targetPageIndex: 3,
                source: .slider,
                animated: false
            )
        }

        await store.send(.sliderPreview(.dragChanged(3)))
    }

    /// A cached archive makes its previews from the downloaded pages, without the server.
    @MainActor
    func testCachedArchiveMakesSliderPreviewsFromItsPages() async throws {
        configureReaderDefaults()
        let id = "cachedPreviewArchive"
        let cacheFolder = PageStorage.cachePath!.appendingPathComponent(id, conformingTo: .folder)
        try? FileManager.default.removeItem(at: cacheFolder)
        try FileManager.default.createDirectory(at: cacheFolder, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: cacheFolder)
        }
        for page in 1...3 {
            try makeCacheTestImageData().write(to: cacheFolder.appendingPathComponent("\(page).jpg"))
        }
        let store = makeTestStore(initialState: makeState(archiveId: id, progress: 1, cached: true))
        store.exhaustivity = .off(showSkippedAssertions: false)

        // No server is configured, so any request fails the test.
        await store.send(.loadCached)
        await finishSliderPreviewPrefetch(store)

        XCTAssertEqual(store.state.sliderPreview.previewStatus, [1: .stored, 2: .stored, 3: .stored])
        for pageNumber in 1...3 {
            let previewPath = sliderPreviewURL(archiveId: id, pageNumber: pageNumber).path
            XCTAssertNotNil(UIImage(contentsOfFile: previewPath))
        }
    }

    @MainActor
    func testSwitchingArchiveCancelsInFlightSliderPreviewPolling() async throws {
        configureReaderDefaults()
        try await configureReadyThumbnailQueue(archiveId: "two")
        stubExtractArchive(archiveId: "two", pages: ["./api/archives/two/page?path=1.jpg"])
        let pollRequests = OSAllocatedUnfairLock(initialState: 0)
        stub(condition: isHost("localhost") && isPath("/api/minion/42") && isMethodGET()) { @Sendable _ in
            pollRequests.withLock { $0 += 1 }
            return HTTPStubsResponse(
                jsonObject: ["state": "active"],
                statusCode: 200,
                headers: ["Content-Type": "application/json"]
            )
        }
        let clock = TestClock()
        let database = try makeInMemoryDatabase()
        var state = makeState(
            archiveId: "one",
            allArchives: [makeArchive(id: "one", progress: 1), makeArchive(id: "two", progress: 1)]
        )
        state.pages = makePageStates(count: 2, archiveId: "one")
        state.sliderPreview.thumbnailJobsById = [42: "one"]
        let store = makeTestStore(initialState: state) {
            $0.continuousClock = clock
            $0.appDatabase = database
        }
        store.exhaustivity = .off(showSkippedAssertions: false)

        await store.send(.sliderPreview(.pollThumbnailJob(42, archiveId: "one")))
        await store.send(.loadNextArchive)
        await store.receive(.extractArchive)
        await store.receive(\.finishExtracting)
        await finishSliderPreviewPrefetch(store)

        XCTAssertEqual(store.state.currentArchiveId, "two")
        XCTAssertTrue(store.state.sliderPreview.thumbnailJobsById.isEmpty)
        XCTAssertEqual(store.state.sliderPreview.readyThumbnailPages, Set([1]))
        let requestsAtSwitch = pollRequests.withLock { $0 }
        await clock.advance(by: .seconds(2))
        XCTAssertEqual(pollRequests.withLock { $0 }, requestsAtSwitch)
    }

    func testResetStateClearsTransientReaderState() {
        configureReaderDefaults()
        var state = makeDirtyReaderState()

        ArchiveReaderFeature().resetState(state: &state)

        XCTAssertTrue(state.pages.isEmpty)
        XCTAssertEqual(state.currentPageIndex, 0)
        XCTAssertEqual(state.spreadPairingOffset, 0)
        XCTAssertFalse(state.fromStart)
        XCTAssertNil(state.scrollRequest)
        XCTAssertNil(state.lastAutoPageIndex)
        XCTAssertEqual(state.sliderPreview, ReaderSliderPreviewFeature.State())
        XCTAssertNil(state.spreadAnchorPageIndex)
        XCTAssertFalse(state.collectionScrolling)
        XCTAssertTrue(state.pendingSplitResolutions.isEmpty)
        XCTAssertEqual(state.estimatedPageAspectRatio, ReaderPageLayout.defaultAspectRatio)
        XCTAssertEqual(state.stamp, ReaderStampFeature.State())
        XCTAssertEqual(state.chapter, ReaderChapterFeature.State())
    }

    @MainActor
    func testSwitchingArchiveCancelsActiveAutoPage() async throws {
        configureReaderDefaults(autoPageInterval: 1)
        let clock = TestClock()
        let database = try makeInMemoryDatabase()
        try await configureReadyThumbnailQueue(archiveId: "two")
        stubExtractArchive(
            archiveId: "two",
            pages: ["./api/archives/two/page?path=1.jpg", "./api/archives/two/page?path=2.jpg"]
        )
        var state = makeState(
            archiveId: "one",
            allArchives: [makeArchive(id: "one", progress: 1), makeArchive(id: "two", progress: 1)],
            autoPageInterval: 1
        )
        state.pages = makePageStates(count: 2, archiveId: "one")
        state.pages[0].loadState = .loaded()
        let store = makeTestStore(initialState: state) {
            $0.continuousClock = clock
            $0.appDatabase = database
        }
        store.exhaustivity = .off(showSkippedAssertions: false)

        await store.send(.autoPageTick)
        await store.send(.loadNextArchive)
        await store.receive(.extractArchive)
        await store.receive(\.finishExtracting)
        await finishSliderPreviewPrefetch(store)
        await clock.advance(by: .seconds(5))

        XCTAssertEqual(store.state.currentArchiveId, "two")
        XCTAssertNil(store.state.lastAutoPageIndex)
        XCTAssertEqual(store.state.currentPageIndex, 0)
        XCTAssertNotEqual(store.state.scrollRequest?.source, .autoPage)
    }

    @MainActor
    func testEditChapterUpdatesArchiveAndTankoubonTOC() async throws {
        configureReaderDefaults()
        try await configureTestServer()

        let tankId = "TANK_test"
        let originalChapter = ArchiveChapter(name: "Original", page: 8)
        stubAddArchiveChapter(archiveId: "source", page: 4, title: "Updated")
        var initialState = makeState(
            archiveId: tankId,
            allArchives: [makeArchive(id: tankId, toc: [originalChapter])]
        )
        initialState.pages = [
            PageFeature.State(
                archiveId: tankId,
                pageId: "page",
                pageNumber: 8,
                sourceArchiveId: "source",
                sourcePageNumber: 4
            )
        ]
        initialState.currentTankoubonDetails = makeTankoubonDetailsMetadata(tankId: tankId, toc: [originalChapter])
        let target = ChapterMutationTarget(
            readerArchiveId: tankId,
            readerPageNumber: 8,
            sourceArchiveId: "source",
            sourcePageNumber: 4
        )
        let updatedChapters = [ArchiveChapter(name: "Updated", page: 8)]
        let store = makeTestStore(initialState: initialState)

        await store.send(.editChapterTapped(originalChapter.page))
        await store.receive(.chapter(.editingRequested(target: target, title: originalChapter.name))) {
            $0.chapter.editingTarget = target
            $0.chapter.title = "Original"
        }
        await store.send(.chapter(.titleChanged("  Updated\n"))) {
            $0.chapter.title = "  Updated\n"
        }
        await store.send(.chapter(.confirmMutation)) {
            $0.chapter.editingTarget = nil
            $0.chapter.title = ""
            $0.chapter.requestInFlight = true
        }
        await store.receive(.chapter(.saved(target: target, title: "Updated"))) {
            $0.chapter.requestInFlight = false
        }
        await store.receive(.chapter(.delegate(.saved(target: target, title: "Updated")))) {
            $0.allArchives[id: tankId]?.withLock { $0.toc = updatedChapters }
            $0.currentTankoubonDetails?.toc = updatedChapters
        }
    }

    @MainActor
    func testDeleteLastChapterClearsArchiveTOC() async throws {
        configureReaderDefaults()
        try await configureTestServer()

        let onlyChapter = ArchiveChapter(name: "Only", page: 2)
        stubDeleteArchiveChapter(archiveId: "archive", page: 2)
        var initialState = makeState(
            archiveId: "archive",
            allArchives: [makeArchive(id: "archive", toc: [onlyChapter])]
        )
        initialState.pages = [
            PageFeature.State(
                archiveId: "archive",
                pageId: "page-2",
                pageNumber: 2,
                sourceArchiveId: "archive",
                sourcePageNumber: 2
            )
        ]
        let target = ChapterMutationTarget(
            readerArchiveId: "archive",
            readerPageNumber: 2,
            sourceArchiveId: "archive",
            sourcePageNumber: 2
        )
        let store = makeTestStore(initialState: initialState)

        await store.send(.editChapterTapped(onlyChapter.page))
        await store.receive(.chapter(.editingRequested(target: target, title: onlyChapter.name))) {
            $0.chapter.editingTarget = target
            $0.chapter.title = "Only"
        }
        await store.send(.chapter(.confirmDeletion)) {
            $0.chapter.editingTarget = nil
            $0.chapter.title = ""
            $0.chapter.requestInFlight = true
        }
        await store.receive(.chapter(.deleted(target: target))) {
            $0.chapter.requestInFlight = false
        }
        await store.receive(.chapter(.delegate(.deleted(target: target))))
        XCTAssertNil(store.state.allArchives[id: "archive"]?.wrappedValue.toc)
        XCTAssertTrue(store.state.chapters.isEmpty)
    }

    @MainActor
    func testCachedArchiveRejectsChapterAndStampIntentActions() async {
        configureReaderDefaults()
        let stamp = ArchiveStamp(id: "stamp", position: "50,50", content: "Offline")
        let chapter = ArchiveChapter(name: "Cached Chapter", page: 1)
        var state = makeState(
            archiveId: "archive",
            cached: true,
            allArchives: [makeArchive(id: "archive", toc: [chapter])]
        )
        var page = PageFeature.State(archiveId: "archive", pageId: "1", pageNumber: 1, cached: true)
        page.loadState = .loaded()
        page.stamps = [stamp]
        state.pages = [page]
        let store = makeTestStore(initialState: state)

        await store.send(.addChapterTapped)
        await store.send(.editChapterTapped(1))
        await store.send(.createStampRequested(
            pageId: page.id,
            position: ArchiveStampPosition(rawValue: "50,50")!
        ))
        await store.send(.editStampRequested(pageId: page.id, stamp: stamp))
    }

    @MainActor
    func testAutomaticTankoubonChapterRejectsEditIntentAction() async {
        configureReaderDefaults()
        let tankId = "TANK_test"
        let manualChapter = ArchiveChapter(name: "Manual", page: 1)
        let automaticChapter = ArchiveChapter(name: "Source 2", page: 3)
        var state = makeState(
            archiveId: tankId,
            allArchives: [makeArchive(id: tankId, toc: [manualChapter, automaticChapter])]
        )
        state.pages = [
            PageFeature.State(
                archiveId: tankId, pageId: "p1", pageNumber: 1,
                sourceArchiveId: "source-1", sourcePageNumber: 1
            ),
            PageFeature.State(
                archiveId: tankId, pageId: "p3", pageNumber: 3,
                sourceArchiveId: "source-2", sourcePageNumber: 1
            )
        ]
        var details = makeTankoubonDetailsMetadata(tankId: tankId, toc: [manualChapter, automaticChapter])
        details.automaticChapterPages = [3]
        state.currentTankoubonDetails = details
        let manualTarget = ChapterMutationTarget(
            readerArchiveId: tankId, readerPageNumber: 1,
            sourceArchiveId: "source-1", sourcePageNumber: 1
        )
        let store = makeTestStore(initialState: state)

        await store.send(.editChapterTapped(3))
        await store.send(.editChapterTapped(1))
        await store.receive(.chapter(.editingRequested(target: manualTarget, title: "Manual"))) {
            $0.chapter.editingTarget = manualTarget
            $0.chapter.title = "Manual"
        }
    }

    @MainActor
    func testStampIntentsRequireLoadedPageAndExistingStamp() async {
        configureReaderDefaults()
        let existingStamp = ArchiveStamp(id: "stamp", position: "25,30", content: "Saved")
        let emptyIdStamp = ArchiveStamp(id: "", position: "10,10", content: "Empty")
        let unknownStamp = ArchiveStamp(id: "missing", position: "20,20", content: "Missing")
        var state = makeState()
        let unloadedPage = PageFeature.State(archiveId: "archive", pageId: "1", pageNumber: 1)
        var loadedPage = PageFeature.State(archiveId: "archive", pageId: "2", pageNumber: 2)
        loadedPage.loadState = .loaded()
        loadedPage.stamps = [existingStamp]
        state.pages = [unloadedPage, loadedPage]
        let store = makeTestStore(initialState: state)

        let position = ArchiveStampPosition(rawValue: "50,50")!
        await store.send(.createStampRequested(pageId: unloadedPage.id, position: position))
        await store.send(.editStampRequested(pageId: loadedPage.id, stamp: emptyIdStamp))
        await store.send(.editStampRequested(pageId: loadedPage.id, stamp: unknownStamp))
        let target = StampEditingTarget(stampId: "stamp", sourceArchiveId: "archive", sourcePageNumber: 2)
        await store.send(.editStampRequested(pageId: loadedPage.id, stamp: existingStamp))
        await store.receive(.stamp(.editingRequested(target: target, content: "Saved"))) {
            $0.stamp.editingTarget = target
            $0.stamp.editText = "Saved"
        }
    }

    @MainActor
    func testChildFeatureErrorsPropagateToReaderErrorMessage() async {
        configureReaderDefaults()
        let recorder = NotificationBannerRecorder()
        var initialState = makeState()
        initialState.controlUiHidden = true
        let store = makeTestStore(initialState: initialState) {
            $0.notificationBanner = recorder.client
        }

        await store.send(.chapter(.delegate(.errorOccurred("chapter error")))) {
            $0.controlUiHidden = false
        }
        await store.send(.stamp(.delegate(.errorOccurred("stamp error"))))
        await store.finish()
        XCTAssertEqual(recorder.errorMessages, ["chapter error", "stamp error"])
    }

    @MainActor
    func testToggleDoublePageLayoutEnablesLayoutAndJumpsToSpreadCanonicalPage() async {
        configureReaderDefaults()
        var initialState = makeState(progress: 3)
        initialState.pages = makePageStates(count: 5)
        initialState.currentPageIndex = 2
        let store = makeTestStore(initialState: initialState)

        await store.send(.pageLayoutModeChanged(.double)) {
            $0.$manualDoublePageLayout.withLock { $0 = true }
            $0.doublePageLayout = true
            $0.spreadAnchorPageIndex = 2
        }
        await store.receive(.requestJump(3, source: .layoutChange)) {
            $0.scrollRequest = makeScrollRequest(
                id: 0,
                targetPageIndex: 3,
                source: .layoutChange,
                animated: false
            )
        }
    }

    @MainActor
    func testToggleDoublePageLayoutMakesCurrentPageStartOfShiftedSpread() async {
        for direction in [ReadDirection.leftRight, .rightLeft] {
            configureReaderDefaults(readDirection: direction)
            var initialState = makeState(progress: 2, readDirection: direction)
            initialState.pages = makePageStates(count: 5)
            initialState.currentPageIndex = 1
            let store = makeTestStore(initialState: initialState)

            await store.send(.pageLayoutModeChanged(.double)) {
                $0.spreadPairingOffset = 1
                $0.$manualDoublePageLayout.withLock { $0 = true }
                $0.doublePageLayout = true
                $0.spreadAnchorPageIndex = 1
            }
            await store.receive(.requestJump(2, source: .layoutChange)) {
                $0.scrollRequest = makeScrollRequest(
                    id: 0,
                    targetPageIndex: 2,
                    source: .layoutChange,
                    animated: false
                )
            }
        }
    }

    @MainActor
    func testToggleDoublePageLayoutDisablesLayoutAndReturnsToFirstPageOfSpread() async {
        configureReaderDefaults(doublePageLayout: true)
        var initialState = makeState(progress: 3, doublePageLayout: true)
        initialState.pages = makePageStates(count: 5)
        initialState.currentPageIndex = 2
        initialState.spreadPairingOffset = 1
        let store = makeTestStore(initialState: initialState)

        await store.send(.pageLayoutModeChanged(.single)) {
            $0.spreadPairingOffset = 0
            $0.$manualDoublePageLayout.withLock { $0 = false }
            $0.doublePageLayout = false
        }
        await store.receive(.requestJump(1, source: .layoutChange)) {
            $0.scrollRequest = makeScrollRequest(
                id: 0,
                targetPageIndex: 1,
                source: .layoutChange,
                animated: false
            )
        }
    }

    @MainActor
    func testToggleDoublePageLayoutOnThenOffReturnsToStartingPage() async {
        for direction in [ReadDirection.leftRight, .rightLeft] {
            configureReaderDefaults(readDirection: direction)
            var initialState = makeState(progress: 10, readDirection: direction)
            initialState.pages = makePageStates(count: 25)
            initialState.currentPageIndex = 9
            let store = makeTestStore(initialState: initialState) {
                $0.continuousClock = ImmediateClock()
            }
            store.exhaustivity = .off

            await store.send(.pageLayoutModeChanged(.double))
            await store.receive(.requestJump(10, source: .layoutChange))
            await store.send(.visiblePageChanged(10))
            await store.send(.pageLayoutModeChanged(.single))
            await store.receive(.requestJump(9, source: .layoutChange))
            XCTAssertFalse(store.state.doublePageLayout)
        }
    }

    @MainActor
    func testToggleDoublePageLayoutIgnoredInVerticalModeAndWhenSplitEnabled() async {
        configureReaderDefaults(readDirection: .upDown)
        var verticalState = makeState(readDirection: .upDown)
        verticalState.pages = makePageStates(count: 4)
        let verticalStore = makeTestStore(initialState: verticalState)
        await verticalStore.send(.pageLayoutModeChanged(.double))

        configureReaderDefaults(splitWideImage: true)
        var splitState = makeState()
        splitState.pages = makePageStates(count: 4)
        splitState.$splitImage = SharedReader(value: true)
        let splitStore = makeTestStore(initialState: splitState)
        await splitStore.send(.pageLayoutModeChanged(.double))
    }

    @MainActor
    func testUIPageCollectionLoadsOnlyStampedPagesOnce() async throws {
        configureReaderDefaults()
        try await configureTestServer()
        let requestedPages = OSAllocatedUnfairLock(initialState: [Int]())
        stubArchiveStampedPages(archiveId: "archive", pages: ["2"])
        stubRecordingArchiveStamps(archiveId: "archive", pages: [1, 2, 3], requestedPages: requestedPages)

        var initialState = makeState(progress: 1)
        initialState.$showStamps = Shared(value: false)
        initialState.pages = makeDisplayedPageStates(count: 3)
        let store = makeUIPageCollectionStore(initialState: initialState)
        let controller = makeMountedPageCollectionController(store: store)
        await Task.yield()

        await store.send(.toggleStampsVisibility).finish()
        await waitForStampsToLoad(store)
        await store.send(.toggleStampsVisibility).finish()
        await store.send(.toggleStampsVisibility).finish()

        store.send(.requestJump(1, source: .slider))
        controller.view.layoutIfNeeded()
        let marker = await waitForStampMarker(in: controller.collectionView, comment: "Comment")
        XCTAssertNotNil(marker)
        XCTAssertEqual(requestedPages.withLock { $0 }, [2])
        XCTAssertTrue(store.stamp.loaded)
        XCTAssertTrue(store.pages[0].stamps.isEmpty)
        XCTAssertEqual(store.pages[1].stamps.count, 1)
        XCTAssertTrue(store.pages[2].stamps.isEmpty)
    }

    @MainActor
    func testExtractTankoubonWithStampsEnabledLoadsStampsPerSourceArchive() async throws {
        configureReaderDefaults()
        try await configureTestServer()
        let tankId = "TANK_1783084742"
        let sourceArchives = makeTankSourceArchives(secondPageCount: 2)
        let chapterFixture = makeTankoubonChapterFixture(tankId: tankId)
        let stampOne = ArchiveStamp(id: "s1", position: "10,20", content: "First")
        let stampTwo = ArchiveStamp(id: "s2", position: "30,40", content: "Second")
        stubTankoubonReader(tankId: tankId, sourceArchives: sourceArchives, sourceTOCs: chapterFixture.sourceTOCs)
        stubArchiveStampedPages(archiveId: sourceArchives[0].id, pages: ["2"])
        stubArchiveStampedPages(archiveId: sourceArchives[1].id, pages: ["1"])
        stubArchiveStamps(archiveId: sourceArchives[0].id, page: 2, stamps: [stampOne])
        stubArchiveStamps(archiveId: sourceArchives[1].id, page: 1, stamps: [stampTwo])

        var state = makeState(archiveId: tankId, progress: 1)
        state.$showStamps = Shared(value: true)
        let database = try makeInMemoryDatabase()
        let store = makeTestStore(initialState: state) { $0.appDatabase = database }
        store.exhaustivity = .off(showSkippedAssertions: false)

        await store.send(.extractArchive)
        await store.receive(\.finishExtracting)
        await store.receive(\.stamp.delegate.pageStampsLoaded)
        await store.receive(\.stamp.delegate.pageStampsLoaded)
        await store.receive(.stamp(.stampsLoadFinished(succeeded: true)))
        await finishSliderPreviewPrefetch(store)

        XCTAssertTrue(store.state.stamp.loaded)
        XCTAssertEqual(store.state.pages.map(\.stamps), [[], [stampOne], [stampTwo], []])
    }

    @MainActor
    func testStampedPagesUnavailableDisablesStampsForSession() async throws {
        configureReaderDefaults()
        try await configureTestServer()
        stubArchiveStampedPagesFailure(archiveId: "archive", statusCode: 404)

        var initialState = makeState()
        initialState.$showStamps = Shared(value: false)
        initialState.pages = makePageStates(count: 2)
        let store = makeTestStore(initialState: initialState)

        await store.send(.toggleStampsVisibility) {
            $0.$showStamps.withLock { $0 = true }
        }
        await store.receive(.stamp(.loadStamps(["archive"]))) {
            $0.stamp.loading = true
        }
        await store.receive(.stamp(.supportResolved(false))) {
            $0.stamp.supported = false
            $0.stamp.loading = false
        }
        XCTAssertFalse(store.state.canUseStamps)
        XCTAssertFalse(store.state.shouldShowStamps)
        XCTAssertTrue(store.state.showStamps)
    }

    @MainActor
    func testSplitSiblingCopiesLoadedStampsAndCachedArchiveStaysOffline() async throws {
        configureReaderDefaults(splitWideImage: true)
        let stamp = ArchiveStamp(id: "s1", position: "25,30", content: "Split note")
        var splitState = makeState()
        splitState.$splitImage = SharedReader(value: true)
        var widePage = PageFeature.State(archiveId: "archive", pageId: "1", pageNumber: 1)
        widePage.stamps = [stamp]
        splitState.pages = [widePage]
        ReaderSplitPageCoordinator.handleSplitResolution(
            id: widePage.id,
            shouldDisplayAsSplitPages: true,
            state: &splitState
        )
        XCTAssertEqual(splitState.pages.count, 2)
        XCTAssertTrue(splitState.pages.allSatisfy { $0.stamps == [stamp] })

        let cacheFolder = PageStorage.cachePath!.appendingPathComponent("cached-stamp-id")
        try FileManager.default.createDirectory(at: cacheFolder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: cacheFolder) }
        FileManager.default.createFile(atPath: cacheFolder.appendingPathComponent("1.jpg").path, contents: Data())
        var cachedState = makeState(archiveId: "cached-stamp-id", cached: true)
        cachedState.$showStamps = Shared(value: true)
        cachedState.stamp.supported = true
        let store = makeTestStore(initialState: cachedState)
        store.exhaustivity = .off(showSkippedAssertions: false)
        await store.send(.loadCached)
        await finishSliderPreviewPrefetch(store)
        XCTAssertFalse(store.state.stamp.loading)
        XCTAssertFalse(store.state.stamp.loaded)
        XCTAssertFalse(store.state.canUseStamps)
    }
}

@MainActor
private func waitForScrollRequestToFinish(_ store: StoreOf<ArchiveReaderFeature>) async {
    for _ in 0..<500 where store.scrollRequest != nil {
        try? await Task<Never, Never>.sleep(for: .milliseconds(10))
    }
}

@MainActor
private func makeInitialRestoreReader(
    archiveId: String,
    pageCount: Int,
    targetPageIndex: Int,
    readDirection: ReadDirection = .leftRight,
    doublePageLayout: Bool = false,
    viewSize: CGSize = CGSize(width: 320, height: 480)
) throws -> (StoreOf<ArchiveReaderFeature>, UIPageCollectionController) {
    var initialState = makeState(
        archiveId: archiveId,
        progress: targetPageIndex + 1,
        cached: true,
        readDirection: readDirection,
        doublePageLayout: doublePageLayout
    )
    initialState.pages = IdentifiedArray(
        uniqueElements: (1...pageCount).map {
            PageFeature.State(
                archiveId: archiveId,
                pageId: "\($0)",
                pageNumber: $0,
                cached: true
            )
        }
    )
    initialState.currentPageIndex = targetPageIndex
    initialState.scrollRequest = ScrollRequest(
        targetPageIndex: targetPageIndex,
        source: .initialRestore,
        animated: false
    )

    let database = try makeInMemoryDatabase()
    let store = Store(initialState: initialState) {
        ArchiveReaderFeature()
    } withDependencies: {
        $0.continuousClock = ImmediateClock()
        $0.appDatabase = database
    }
    let controller = UIPageCollectionController(store: store)
    controller.loadViewIfNeeded()
    controller.collectionView.isPrefetchingEnabled = false
    controller.view.frame = CGRect(origin: .zero, size: viewSize)
    controller.view.layoutIfNeeded()
    return (store, controller)
}

@MainActor
private func assertPageSettled(
    _ store: StoreOf<ArchiveReaderFeature>,
    pageId: PageFeature.State.ID,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    switch store.pages[id: pageId]?.loadState {
    case .loaded(_, awaitingSiblingReload: false), .failed:
        break
    default:
        XCTFail("Expected page \(pageId) to settle, got \(String(describing: store.pages[id: pageId]?.loadState))",
                file: file, line: line)
    }
}

@MainActor
private func waitForPageToLoad(
    _ store: StoreOf<ArchiveReaderFeature>,
    pageId: PageFeature.State.ID
) async {
    for _ in 0..<500 {
        switch store.pages[id: pageId]?.loadState {
        case .loaded(_, awaitingSiblingReload: false), .failed:
            return
        default:
            try? await Task<Never, Never>.sleep(for: .milliseconds(10))
        }
    }
}

@MainActor
private func waitForStampsToLoad(
    _ store: StoreOf<ArchiveReaderFeature>
) async {
    for _ in 0..<500 where !store.stamp.loaded {
        try? await Task<Never, Never>.sleep(for: .milliseconds(10))
    }
}

@MainActor
private func makeUIPageCollectionStore(
    initialState: ArchiveReaderFeature.State
) -> StoreOf<ArchiveReaderFeature> {
    Store(initialState: initialState) {
        ArchiveReaderFeature()
    } withDependencies: {
        $0.continuousClock = ImmediateClock()
        $0.uuid = .incrementing
    }
}

@MainActor
private func makeMountedPageCollectionController(
    store: StoreOf<ArchiveReaderFeature>
) -> UIPageCollectionController {
    let controller = UIPageCollectionController(store: store)
    controller.loadViewIfNeeded()
    controller.collectionView.isPrefetchingEnabled = false
    controller.view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
    controller.view.layoutIfNeeded()
    return controller
}

@MainActor
private func waitForStampMarker(in view: UIView, comment: String) async -> UIButton? {
    for _ in 0..<500 {
        view.layoutIfNeeded()
        if let marker = stampMarker(in: view, comment: comment) {
            return marker
        }
        try? await Task<Never, Never>.sleep(for: .milliseconds(10))
    }
    return nil
}

@MainActor
private func stampMarker(in view: UIView, comment: String) -> UIButton? {
    firstDescendant(in: view) { button in
        button.accessibilityLabel == comment
    }
}

@MainActor
private func stampComment(in view: UIView, text: String) -> UILabel? {
    firstDescendant(in: view) { label in
        label.text == text
    }
}

@MainActor
private func firstDescendant<View: UIView>(
    in root: UIView,
    matching predicate: (View) -> Bool
) -> View? {
    for subview in root.subviews {
        if let candidate = subview as? View, predicate(candidate) {
            return candidate
        }
        if let candidate: View = firstDescendant(in: subview, matching: predicate) {
            return candidate
        }
    }
    return nil
}

@MainActor
private func isEffectivelyHidden(_ view: UIView) -> Bool {
    var currentView: UIView? = view
    while let current = currentView {
        if current.isHidden || current.alpha == 0 {
            return true
        }
        currentView = current.superview
    }
    return false
}

private func configureReaderDefaults(
    readDirection: ReadDirection = .leftRight,
    doublePageLayout: Bool = false,
    autoPageInterval: Double = 5,
    splitWideImage: Bool = false,
    splitPiorityLeft: Bool = false,
    restartFinished: Bool = false
) {
    UserDefaults.standard.set(readDirection.rawValue, forKey: SettingsKey.readDirection)
    UserDefaults.standard.set(doublePageLayout, forKey: SettingsKey.doublePageLayout)
    UserDefaults.standard.set(false, forKey: SettingsKey.automaticPageLayout)
    UserDefaults.standard.set(autoPageInterval, forKey: SettingsKey.autoPageInterval)
    UserDefaults.standard.set(splitWideImage, forKey: SettingsKey.splitWideImage)
    UserDefaults.standard.set(splitPiorityLeft, forKey: SettingsKey.splitPiorityLeft)
    UserDefaults.standard.set(restartFinished, forKey: SettingsKey.restartFinished)
}

private func configureReadyThumbnailQueue(
    archiveId: String = "archive"
) async throws {
    try await configureTestServer()

    stubReadyThumbnailQueue(archiveId: archiveId)
    stubSliderPreviewThumbnails(archiveId: archiveId)
}

private func sliderPreviewsDirectory() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("LANreader", isDirectory: true)
        .appendingPathComponent("slider-previews", isDirectory: true)
}

private func sliderPreviewURL(archiveId: String = "archive", pageNumber: Int) -> URL {
    sliderPreviewsDirectory()
        .appendingPathComponent(archiveId, isDirectory: true)
        .appendingPathComponent("\(pageNumber).jpg", isDirectory: false)
}

@discardableResult
private func writeSliderPreview(archiveId: String = "archive", pageNumber: Int) throws -> URL {
    let url = sliderPreviewURL(archiveId: archiveId, pageNumber: pageNumber)
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try makeCacheTestImageData().write(to: url)
    return url
}

/// Answers the reader's slider preview downloads for one archive with a small image, after `delay`
/// seconds, and records each requested page.
@discardableResult
private func stubSliderPreviewThumbnails(
    archiveId: String = "archive",
    delay: TimeInterval = 0
) -> OSAllocatedUnfairLock<[Int]> {
    let requestedPages = OSAllocatedUnfairLock(initialState: [Int]())
    let imageData = makeCacheTestImageData()
    stub(condition: isHost("localhost")
            && isPath("/api/archives/\(archiveId)/thumbnail")
            && isMethodGET()
            && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { @Sendable request in
        let page = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "page" }?.value
        requestedPages.withLock { $0.append(page.flatMap(Int.init) ?? -1) }
        return HTTPStubsResponse(data: imageData, statusCode: 200, headers: ["Content-Type": "image/jpeg"])
            .requestTime(delay, responseTime: 0)
    }
    return requestedPages
}

/// Opening the reader starts downloading every page's slider preview. Tests about something else let
/// those downloads finish here.
@MainActor
private func finishSliderPreviewPrefetch(_ store: TestStoreOf<ArchiveReaderFeature>) async {
    // An exhaustive `finish()` fails on the download results it waits for, so wait without it.
    let exhaustivity = store.exhaustivity
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.finish(timeout: .seconds(15))
    await store.skipReceivedActions(strict: false)
    store.exhaustivity = exhaustivity
}

private func readyThumbnailQueueResponse() -> PageThumbnailQueueResponse {
    PageThumbnailQueueResponse(
        job: nil,
        message: "No job queued, all thumbnails already exist.",
        operation: "generate_page_thumbnails",
        success: "1"
    )
}

private func readyThumbnailQueueResult(archiveId: String = "archive") -> SliderPreviewThumbnailQueueResult {
    SliderPreviewThumbnailQueueResult(
        archiveId: archiveId,
        response: readyThumbnailQueueResponse()
    )
}

private func stubReadyThumbnailQueue(
    archiveId: String = "archive"
) {
    stub(condition: isHost("localhost")
            && isPath("/api/archives/\(archiveId)/files/thumbnails")
            && isMethodPOST()) { _ in
        HTTPStubsResponse(
            data: Data("""
            {
              "message": "No job queued, all thumbnails already exist.",
              "operation": "generate_page_thumbnails",
              "success": 1
            }
            """.utf8),
            statusCode: 200,
            headers: ["Content-Type": "application/json"]
        )
    }
}

private func stubArchiveThumbnailUpdate(archiveId: String, page: Int) {
    stub(condition: isHost("localhost")
            && isPath("/api/archives/\(archiveId)/thumbnail")
            && containsQueryParams(["page": "\(page)"])
            && isMethodPUT()
            && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
        HTTPStubsResponse(data: Data("OK".utf8), statusCode: 200, headers: nil)
    }
}

private func stubReaderArchiveThumbnail(archiveId: String, data: Data) {
    stub(condition: isHost("localhost")
            && isPath("/api/archives/\(archiveId)/thumbnail")
            && containsQueryParams(["no_fallback": "true", "page": "0"])
            && isMethodGET()
            && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
        HTTPStubsResponse(data: data, statusCode: 200, headers: ["Content-Type": "image/jpeg"])
    }
}

private func stubTankoubonThumbnailUpdate(tankId: String, page: Int) {
    stub(condition: isHost("localhost")
            && isPath("/api/tankoubons/\(tankId)/thumbnail")
            && containsQueryParams(["page": "\(page)"])
            && isMethodPUT()
            && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
        HTTPStubsResponse(
            data: Data("""
            {
              "operation": "update_tankoubon_thumbnail",
              "success": 1,
              "new_thumbnail": "thumb.jpg"
            }
            """.utf8),
            statusCode: 200,
            headers: ["Content-Type": "application/json"]
        )
    }
}

private func stubReaderTankoubonThumbnail(tankId: String, data: Data) {
    stub(condition: isHost("localhost")
            && isPath("/api/tankoubons/\(tankId)/thumbnail")
            && containsQueryParams(["no_fallback": "true"])
            && isMethodGET()
            && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
        HTTPStubsResponse(data: data, statusCode: 200, headers: ["Content-Type": "image/png"])
    }
}

private func stubArchiveProgressUpdate(
    archiveId: String,
    progress: Int,
    expectation: XCTestExpectation
) {
    stub(condition: isHost("localhost")
            && isPath("/api/archives/\(archiveId)/progress/\(progress)")
            && isMethodPUT()
            && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
        expectation.fulfill()
        return HTTPStubsResponse(data: Data("OK".utf8), statusCode: 200, headers: nil)
    }
}

private func stubTankoubonProgressUpdate(
    tankId: String,
    progress: Int,
    expectation: XCTestExpectation
) {
    stub(condition: isHost("localhost")
            && isPath("/api/tankoubons/\(tankId)/progress/\(progress)")
            && isMethodPUT()
            && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
        expectation.fulfill()
        return HTTPStubsResponse(
            data: Data("""
            {
              "id": "\(tankId)",
              "operation": "update_tank_progress",
              "page": \(progress),
              "lastreadtime": 123943543,
              "success": 1
            }
            """.utf8),
            statusCode: 200,
            headers: ["Content-Type": "application/json"]
        )
    }
}

private func makeCacheTestImageData() -> Data {
    let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { context in
        UIColor.blue.setFill()
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
    }
    return image.jpegData(compressionQuality: 0.9)!
}

private func makeInMemoryDatabase() throws -> AppDatabase {
    try AppDatabase(DatabaseQueue())
}

@MainActor
private func makeTestStore(
    initialState: @autoclosure () -> ArchiveReaderFeature.State,
    configureDependencies: ((inout DependencyValues) -> Void)? = nil
) -> TestStoreOf<ArchiveReaderFeature> {
    let store = TestStore(initialState: initialState()) {
        ArchiveReaderFeature()
    } withDependencies: {
        $0.uuid = .incrementing
        configureDependencies?(&$0)
    }
    store.timeout = .seconds(5)
    return store
}

private func makeScrollRequest(
    id: Int,
    targetPageIndex: Int,
    source: ReaderNavigationSource,
    animated: Bool
) -> ScrollRequest {
    ScrollRequest(
        id: incrementingUUID(id),
        targetPageIndex: targetPageIndex,
        source: source,
        animated: animated
    )
}

private func incrementingUUID(_ value: Int) -> UUID {
    UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", value))!
}

private func makeState(
    archiveId: String = "archive",
    progress: Int = 0,
    fromStart: Bool = false,
    cached: Bool = false,
    isNew: Bool = false,
    allArchives: [ArchiveItem]? = nil,
    readDirection: ReadDirection = .leftRight,
    doublePageLayout: Bool = false,
    autoPageInterval: Double = 5,
    archivePageCount: Int = 10,
    restartFinished: Bool = false
) -> ArchiveReaderFeature.State {
    let archives = allArchives ?? [
        makeArchive(id: archiveId, progress: progress, isNew: isNew, pageCount: archivePageCount)
    ]
    var state = ArchiveReaderFeature.State(
        currentArchiveId: archiveId,
        allArchives: archives.map { Shared(value: $0) },
        fromStart: fromStart,
        cached: cached
    )
    state.$readDirection = SharedReader(value: readDirection.rawValue)
    state.$manualDoublePageLayout = Shared(value: doublePageLayout)
    state.doublePageLayout = doublePageLayout
    state.$autoPageInterval = SharedReader(value: autoPageInterval)
    state.$restartFinished = SharedReader(value: restartFinished)
    return state
}

private func makeArchive(
    id: String = "archive",
    progress: Int = 0,
    isNew: Bool = false,
    pageCount: Int = 10,
    toc: [ArchiveChapter]? = nil
) -> ArchiveItem {
    ArchiveItem(
        id: id,
        name: "Archive \(id)",
        extension: "zip",
        tags: "",
        isNew: isNew,
        progress: progress,
        pagecount: pageCount,
        dateAdded: nil,
        toc: toc
    )
}

private typealias SourceArchiveFixture = (id: String, pages: [String])

private func makeTankSourceArchives(secondPageCount: Int = 1) -> [SourceArchiveFixture] {
    [
        (
            id: "first",
            pages: [
                "./api/archives/first/page?path=first/001.jpg",
                "./api/archives/first/page?path=first/002.jpg"
            ]
        ),
        (
            id: "second",
            pages: Array([
                "./api/archives/second/page?path=second/001.jpg",
                "./api/archives/second/page?path=second/002.jpg"
            ].prefix(secondPageCount))
        )
    ]
}

private func readyThumbnailQueueResults(
    for sourceArchives: [SourceArchiveFixture]
) -> [SliderPreviewThumbnailQueueResult] {
    sourceArchives.map {
        readyThumbnailQueueResult(archiveId: $0.id)
    }
}

private func stubReadyThumbnailQueues(for sourceArchives: [SourceArchiveFixture]) {
    for sourceArchive in sourceArchives {
        stubReadyThumbnailQueue(archiveId: sourceArchive.id)
        stubSliderPreviewThumbnails(archiveId: sourceArchive.id)
    }
}

private func stubExtractArchives(for sourceArchives: [SourceArchiveFixture]) {
    for sourceArchive in sourceArchives {
        stubExtractArchive(archiveId: sourceArchive.id, pages: sourceArchive.pages)
    }
}

private func stubTankoubonReader(
    tankId: String,
    sourceArchives: [SourceArchiveFixture],
    sourceTOCs: [[ArchiveChapter]?]
) {
    stubTankoubonFull(
        tankId: tankId,
        archiveIds: sourceArchives.map(\.id),
        tags: "artist:tank",
        fullDataTags: ["artist:first,series:one", "artist:second,series:one"],
        fullDataTOCs: sourceTOCs
    )
    stubExtractArchives(for: sourceArchives)
    stubReadyThumbnailQueues(for: sourceArchives)
}

private func makeTankoubonDetailsMetadata(
    tankId: String,
    toc: [ArchiveChapter]? = nil
) -> TankoubonDetailsMetadata {
    var metadata = TankoubonDetailsMetadata(
        id: tankId,
        name: "Tank",
        tags: "artist:tank",
        includedArchiveTags: "artist:first,series:one,artist:second"
    )
    metadata.toc = toc
    return metadata
}

private struct TankoubonChapterFixture {
    let sourceTOCs: [[ArchiveChapter]?]
    let expectedChapters: [ArchiveChapter]
    let metadata: TankoubonDetailsMetadata
}

private func makeTankoubonChapterFixture(tankId: String) -> TankoubonChapterFixture {
    let sourceTOCs: [[ArchiveChapter]?] = [
        [
            ArchiveChapter(name: "Opening", page: 1),
            ArchiveChapter(name: "First ending", page: 2)
        ],
        [
            ArchiveChapter(name: "Bonus", page: 2),
            ArchiveChapter(name: "Out of range", page: 3)
        ]
    ]
    let expectedChapters = [
        ArchiveChapter(name: "Opening", page: 1),
        ArchiveChapter(name: "First ending", page: 2),
        ArchiveChapter(name: "Source 1", page: 3),
        ArchiveChapter(name: "Bonus", page: 4)
    ]
    var metadata = makeTankoubonDetailsMetadata(tankId: tankId, toc: expectedChapters)
    metadata.automaticChapterPages = [3]
    metadata.defaultChapters = [
        ArchiveChapter(name: "Source 0", page: 1),
        ArchiveChapter(name: "Source 1", page: 3)
    ]
    return TankoubonChapterFixture(
        sourceTOCs: sourceTOCs,
        expectedChapters: expectedChapters,
        metadata: metadata
    )
}

private func makeExtractedPages(count: Int, archiveId: String = "archive") -> [ReaderExtractedPage] {
    (1...count).map {
        ReaderExtractedPage(archiveId: archiveId, path: "p\($0)", archivePageNumber: $0)
    }
}

private func makeExtractedPages(
    sourceArchives: [SourceArchiveFixture]
) -> [ReaderExtractedPage] {
    sourceArchives.flatMap { sourceArchive in
        sourceArchive.pages.enumerated().map { index, page in
            ReaderExtractedPage(
                archiveId: sourceArchive.id,
                path: page,
                archivePageNumber: index + 1
            )
        }
    }
}

private func stubTankoubonFull(
    tankId: String,
    archiveIds: [String],
    tags: String? = nil,
    fullDataTags: [String] = [],
    fullDataTOCs: [[ArchiveChapter]?] = []
) {
    let data = makeTankoubonFullResponseData(
        tankId: tankId,
        archiveIds: archiveIds,
        tags: tags,
        fullDataTags: fullDataTags,
        fullDataTOCs: fullDataTOCs
    )

    stub(condition: isHost("localhost")
            && isPath("/api/tankoubons/\(tankId)/full")
            && isMethodGET()) { _ in
        HTTPStubsResponse(
            data: data,
            statusCode: 200,
            headers: ["Content-Type": "application/json"]
        )
    }
}

private func makeTankoubonFullResponseData(
    tankId: String,
    archiveIds: [String],
    tags: String?,
    fullDataTags: [String],
    fullDataTOCs: [[ArchiveChapter]?]
) -> Data {
    var result: [String: Any] = [
        "id": tankId,
        "name": "Tank",
        "archives": archiveIds
    ]
    if let tags {
        result["tags"] = tags
    }
    if !fullDataTags.isEmpty || !fullDataTOCs.isEmpty {
        result["full_data"] = archiveIds.enumerated().map { index, archiveId in
            makeTankoubonArchiveMetadata(
                id: archiveId,
                index: index,
                tags: fullDataTags,
                tocs: fullDataTOCs
            )
        }
    }
    let response: [String: Any] = [
        "result": result,
        "total": archiveIds.count,
        "filtered": archiveIds.count
    ]
    return (try? JSONSerialization.data(withJSONObject: response)) ?? Data()
}

private func makeTankoubonArchiveMetadata(
    id: String,
    index: Int,
    tags: [String],
    tocs: [[ArchiveChapter]?]
) -> [String: Any] {
    var metadata: [String: Any] = [
        "arcid": id,
        "extension": ".zip",
        "isnew": "false",
        "tags": tags.indices.contains(index) ? tags[index] : "",
        "title": "Source \(index)",
        "pagecount": 1,
        "progress": 0
    ]
    if tocs.indices.contains(index), let toc = tocs[index] {
        metadata["toc"] = toc.map { chapter in
            ["name": chapter.name, "page": chapter.page] as [String: Any]
        }
    }
    return metadata
}

private func stubExtractArchive(archiveId: String, pages: [String]) {
    let pageBody = pages
        .map { "\"\($0)\"" }
        .joined(separator: ",")

    stub(condition: isHost("localhost")
            && isPath("/api/archives/\(archiveId)/files")
            && isMethodGET()) { _ in
        HTTPStubsResponse(
            data: Data("{\"pages\":[\(pageBody)]}".utf8),
            statusCode: 200,
            headers: ["Content-Type": "application/json"]
        )
    }
}

private func loadedPageState(
    archiveId: String,
    pageId: String,
    pageNumber: Int,
    pageMode: PageMode,
    storedImageURL: URL? = nil
) -> PageFeature.State {
    PageFeature.State(
        archiveId: archiveId,
        pageId: pageId,
        pageNumber: pageNumber,
        pageMode: pageMode,
        loadState: .loaded(storedImageURL)
    )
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
            && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
        HTTPStubsResponse(
            data: responseData,
            statusCode: 200,
            headers: ["Content-Type": "application/json"]
        )
    }
}

private func stubRecordingArchiveStamps(
    archiveId: String,
    pages: [Int],
    requestedPages: OSAllocatedUnfairLock<[Int]>
) {
    let responseData = (try? JSONSerialization.data(withJSONObject: [
        "result": [["id": "stamp", "position": "12,34", "content": "Comment"]]
    ])) ?? Data()
    for page in pages {
        stub(condition: isHost("localhost")
                && isPath("/api/archives/\(archiveId)/stamps/\(page)")
                && isMethodGET()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { @Sendable _ in
            requestedPages.withLock { $0.append(page) }
            return HTTPStubsResponse(
                data: responseData,
                statusCode: 200,
                headers: ["Content-Type": "application/json"]
            )
        }
    }
}

private func stubAddArchiveChapter(archiveId: String, page: Int, title: String, success: Int = 1) {
    stub(condition: isHost("localhost")
            && isPath("/api/archives/\(archiveId)/toc")
            && containsQueryParams(["page": "\(page)", "title": title])
            && isMethodPUT()
            && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
        HTTPStubsResponse(
            data: Data("{\"operation\":\"update_toc\",\"success\":\(success)}".utf8),
            statusCode: 200,
            headers: ["Content-Type": "application/json"]
        )
    }
}

private func stubDeleteArchiveChapter(archiveId: String, page: Int, success: Int = 1) {
    stub(condition: isHost("localhost")
            && isPath("/api/archives/\(archiveId)/toc")
            && containsQueryParams(["page": "\(page)"])
            && isMethodDELETE()
            && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
        HTTPStubsResponse(
            data: Data("{\"operation\":\"remove_toc\",\"success\":\(success)}".utf8),
            statusCode: 200,
            headers: ["Content-Type": "application/json"]
        )
    }
}

private func stubAddArchiveStamp(
    archiveId: String,
    page: Int,
    content: String,
    position: String,
    success: Int = 1
) {
    stub(condition: isHost("localhost")
            && isPath("/api/archives/\(archiveId)/stamps/\(page)")
            && containsQueryParams([
                "content": content,
                "position": position
            ])
            && isMethodPUT()
            && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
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
    }
}

private func stubUpdateArchiveStamp(stampId: String, content: String, success: Int = 1) {
    stub(condition: isHost("localhost")
            && isPath("/api/stamps/\(stampId)")
            && containsQueryParams(["content": content])
            && isMethodPUT()
            && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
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
            && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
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

@MainActor
private func allGestureRecognizers(in view: UIView) -> [UIGestureRecognizer] {
    (view.gestureRecognizers ?? []) + view.subviews.flatMap(allGestureRecognizers(in:))
}

/// Counts disabled plain long-press recognizers, which is how a page cell turns stamp creation off.
@MainActor
private func disabledLongPressCount(in cell: UIView) -> Int {
    allGestureRecognizers(in: cell)
        .filter { type(of: $0) == UILongPressGestureRecognizer.self && !$0.isEnabled }
        .count
}

/// A reader state with every transient field set, for checking that switching archives clears it.
private func makeDirtyReaderState() -> ArchiveReaderFeature.State {
    var state = makeState(
        archiveId: "one",
        progress: 2,
        allArchives: [
            makeArchive(id: "one", progress: 2),
            makeArchive(id: "two", progress: 4)
        ]
    )
    state.pages = makePageStates(count: 3, archiveId: "one")
    state.currentPageIndex = 2
    state.spreadPairingOffset = 1
    state.fromStart = true
    state.scrollRequest = ScrollRequest(targetPageIndex: 2, source: .slider, animated: false)
    state.lastAutoPageIndex = 1
    state.sliderPreview.draftIndex = 1
    state.sliderPreview.dragging = true
    state.sliderPreview.previewVisible = true
    state.sliderPreview.previewPageIndex = 1
    state.sliderPreview.previewImageURL = URL(fileURLWithPath: "/tmp/preview.jpg")
    state.sliderPreview.previewLoading = true
    state.sliderPreview.thumbnailJobsById = [42: "archive"]
    state.sliderPreview.readyThumbnailPages = Set([1, 2])
    state.sliderPreview.previewStatus = [1: .stored, 2: .fetching]
    state.sliderPreview.prefetchStopped = true
    state.sliderPreview.prefetchInFlight = true
    state.spreadAnchorPageIndex = 2
    state.collectionScrolling = true
    state.pendingSplitResolutions = ["1": true]
    state.estimatedPageAspectRatio = 2
    let target = ChapterMutationTarget(
        readerArchiveId: "one", readerPageNumber: 3, sourceArchiveId: "one", sourcePageNumber: 3
    )
    state.stamp.creationTarget = StampCreationTarget(
        sourceArchiveId: "one", sourcePageNumber: 3,
        position: ArchiveStampPosition(horizontalPercentage: 10, verticalPercentage: 20)
    )
    state.stamp.comment = "draft"
    state.stamp.editingTarget = StampEditingTarget(stampId: "stamp", sourceArchiveId: "one", sourcePageNumber: 3)
    state.stamp.editText = "edit"
    state.stamp.requestInFlight = true
    state.stamp.loading = true
    state.stamp.loaded = true
    state.chapter.creationTarget = target
    state.chapter.editingTarget = target
    state.chapter.title = "Chapter"
    state.chapter.requestInFlight = true
    return state
}

/// Pages that already show an image, for UIKit tests: a page still in `.idle` downloads its image
/// as soon as its cell is displayed.
private func makeDisplayedPageStates(count: Int) -> IdentifiedArrayOf<PageFeature.State> {
    var pages = makePageStates(count: count)
    for id in pages.ids {
        pages[id: id]?.pageMode = .normal
        pages[id: id]?.loadState = .loaded()
    }
    return pages
}

private func makeStampSiblingPages(
    archiveId: String,
    pageId: String,
    pageNumber: Int,
    source: (id: String, page: Int)? = nil,
    initialStamps: [ArchiveStamp] = []
) -> [PageFeature.State] {
    [PageMode.left, .right].map { mode in
        var page = PageFeature.State(
            archiveId: archiveId,
            pageId: pageId,
            pageNumber: pageNumber,
            sourceArchiveId: source?.id,
            sourcePageNumber: source?.page,
            pageMode: mode,
            loadState: .loaded()
        )
        if !initialStamps.isEmpty {
            page.stamps = initialStamps
        }
        return page
    }
}

private func makePageStates(
    count: Int,
    archiveId: String = "archive"
) -> IdentifiedArrayOf<PageFeature.State> {
    IdentifiedArray(
        uniqueElements: (1...count).map {
            PageFeature.State(
                archiveId: archiveId,
                pageId: "\($0)",
                pageNumber: $0
            )
        }
    )
}

private func makePageStates(
    archiveId: String,
    sourceArchives: [SourceArchiveFixture]
) -> IdentifiedArrayOf<PageFeature.State> {
    var globalPageNumber = 0
    let pageStates = sourceArchives.flatMap { sourceArchive in
        sourceArchive.pages.enumerated().map { index, page in
            globalPageNumber += 1
            return PageFeature.State(
                archiveId: archiveId,
                pageId: String(page.dropFirst(1)),
                pageNumber: globalPageNumber,
                sourceArchiveId: sourceArchive.id,
                sourcePageNumber: index + 1
            )
        }
    }
    return IdentifiedArray(uniqueElements: pageStates)
}

private struct LoadedSplitPageFixture {
    var state: ArchiveReaderFeature.State
    let leadingId: PageFeature.State.ID
    let trailingId: PageFeature.State.ID
}

/// Mirrors a split page after resolution: the original item keeps its normal identity and shows
/// the resolved half, and the inserted sibling shows the opposite half.
@MainActor
private func makeLoadedSplitPageFixture(
    archiveId: String,
    priorityLeft: Bool,
    backwardEntered: Bool = false
) -> LoadedSplitPageFixture {
    var state = makeState(archiveId: archiveId, progress: 1)
    state.$splitImage = SharedReader(value: true)
    state.$piorityLeft = SharedReader(value: priorityLeft)
    let leadingMode = PageMode.preferredSplitMode(priorityLeft: priorityLeft)
    let trailingMode = PageMode.trailingSplitMode(priorityLeft: priorityLeft)
    var leading: PageFeature.State
    var trailing: PageFeature.State
    if backwardEntered {
        leading = loadedPageState(archiveId: archiveId, pageId: "1", pageNumber: 1, pageMode: leadingMode)
        trailing = loadedPageState(archiveId: archiveId, pageId: "1", pageNumber: 1, pageMode: .normal)
        trailing.pageMode = trailingMode
    } else {
        leading = loadedPageState(archiveId: archiveId, pageId: "1", pageNumber: 1, pageMode: .normal)
        leading.pageMode = leadingMode
        trailing = loadedPageState(archiveId: archiveId, pageId: "1", pageNumber: 1, pageMode: trailingMode)
    }
    leading.$splitImage = SharedReader(value: true)
    trailing.$splitImage = SharedReader(value: true)
    state.pages = IdentifiedArray(uniqueElements: [leading, trailing])
    state.currentPageIndex = 1
    return LoadedSplitPageFixture(state: state, leadingId: leading.id, trailingId: trailing.id)
}

@discardableResult
private func stubReaderPage(path: String, data: Data) -> HTTPStubsDescriptor {
    stub(condition: isHost("localhost") && isPath(path) && isMethodGET()) { @Sendable _ in
        HTTPStubsResponse(data: data, statusCode: 200, headers: ["Content-Type": "image/png"])
    }
}

@discardableResult
private func stubReaderPageFailure(path: String) -> HTTPStubsDescriptor {
    stub(condition: isHost("localhost") && isPath(path) && isMethodGET()) { @Sendable _ in
        HTTPStubsResponse(data: Data(), statusCode: 500, headers: nil)
    }
}

@MainActor
private func visibleSubviews<View: UIView>(of type: View.Type, in root: UIView) -> [View] {
    var views = [root]
    var matches = [View]()
    while let view = views.popLast() {
        guard !view.isHidden else { continue }
        views.append(contentsOf: view.subviews)
        if let match = view as? View {
            matches.append(match)
        }
    }
    return matches
}

private func makeReaderPageData(size: CGSize = CGSize(width: 200, height: 100)) -> Data {
    let format = UIGraphicsImageRendererFormat.default()
    format.opaque = true
    format.scale = 1
    let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
        UIColor.systemBlue.setFill()
        context.fill(CGRect(origin: .zero, size: size))
    }
    return image.pngData()!
}

private func makeSplitPageStates(
    archiveId: String = "archive"
) -> IdentifiedArrayOf<PageFeature.State> {
    IdentifiedArray(
        uniqueElements: [
            PageFeature.State(
                archiveId: archiveId,
                pageId: "1",
                pageNumber: 1,
                pageMode: .normal,
                loadState: .loaded()
            ),
            PageFeature.State(
                archiveId: archiveId,
                pageId: "2",
                pageNumber: 2,
                pageMode: .left,
                loadState: .loaded()
            ),
            PageFeature.State(
                archiveId: archiveId,
                pageId: "2",
                pageNumber: 2,
                pageMode: .right,
                loadState: .loaded()
            ),
            PageFeature.State(
                archiveId: archiveId,
                pageId: "3",
                pageNumber: 3,
                pageMode: .normal,
                loadState: .loaded()
            )
        ]
    )
}

private struct ThumbnailRefreshAppFixture {
    let state: AppFeature.State
    let readerID: StackElementID
    let cacheID: StackElementID
    let categoryID: StackElementID
    let searchID: StackElementID
}

@MainActor
private func makeThumbnailRefreshAppState(
    targetId: String,
    otherId: String
) -> ThumbnailRefreshAppFixture {
    let target = Shared(value: makeArchive(id: targetId))
    let other = Shared(value: makeArchive(id: otherId))
    let grids: IdentifiedArrayOf<GridFeature.State> = [
        GridFeature.State(archive: target),
        GridFeature.State(archive: other)
    ]

    var state = AppFeature.State()
    state.destination = nil
    state.library.archiveList.archives = grids
    state.library.archiveList.archivesToDisplay = grids
    state.search.root.archiveList.archives = grids
    state.search.root.archiveList.archivesToDisplay = grids

    var categoryList = ArchiveListFeature.State(
        filter: SearchFilter(category: "c1", filter: nil), loadOnAppear: false, currentTab: .category
    )
    categoryList.archives = grids
    categoryList.archivesToDisplay = grids
    state.category.path.append(.categoryArchives(
        CategoryArchiveListFeature.State(id: "c1", name: "C", archiveList: categoryList)
    ))
    let categoryID = state.category.path.ids.last!

    var searchState = SearchFeature.State(keyword: "k")
    searchState.archiveList.archives = grids
    searchState.archiveList.archivesToDisplay = grids
    state.search.path.append(.search(searchState))
    let searchID = state.search.path.ids.last!

    state.library.path.append(.cache(CacheFeature.State(archives: grids)))
    let cacheID = state.library.path.ids.last!
    state.library.path.append(.reader(ArchiveReaderFeature.State(currentArchiveId: targetId, allArchives: [target])))
    let readerID = state.library.path.ids.last!

    return ThumbnailRefreshAppFixture(
        state: state, readerID: readerID, cacheID: cacheID, categoryID: categoryID, searchID: searchID
    )
}
// swiftlint:enable type_body_length file_length
