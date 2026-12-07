//
// Created on 7/10/20.
//

import ComposableArchitecture
import XCTest
import os
import OHHTTPStubs
import OHHTTPStubsSwift
import SwiftUI
@testable import LANreader

// swiftlint:disable type_body_length file_length
class LANraragiServiceTest: LANreaderTestCase {

    private let url = "https://localhost"
    private let apiKey = "apiKey"
    private let tankId = "TANK_1783084742"
    private let archiveId = "0123456789012345678901234567890123456789"

    private var service: LANraragiService!

    override func setUp() async throws {
        try await super.setUp()
        UserDefaults.standard.set(url, forKey: SettingsKey.lanraragiUrl)
        UserDefaults.standard.set(apiKey, forKey: SettingsKey.lanraragiApiKey)
        service = LANraragiService.shared
    }

    override func tearDownWithError() throws {
        HTTPStubs.removeAllStubs()
    }

    func testGetServerInfo() async throws {
        // Verification signs the request with the key being entered, not the one already saved.
        stub(condition: isHost("localhost")
                && isPath("/api/info")
                && isMethodGET()
                && hasHeaderNamed("Authorization", value: "Bearer bmV3S2V5")) { _ in
            HTTPStubsResponse(
                    fileAtPath: OHPathForFile("ServerInfoResponse.json", type(of: self))!,
                    statusCode: 200, headers: ["Content-Type": "application/json"])
        }

        let actual = try await service.verifyClient(connection: ServerConnection(url: url, apiKey: "newKey"))
        XCTAssertEqual(actual.archivesPerPage, 100)
        XCTAssertEqual(actual.debugMode, false)
        XCTAssertEqual(actual.hasPassword, true)
    }

    func testGetServerInfoDecodesLegacyIntegerBooleansAndAuthProgress() async throws {
        let legacyBody = Data("""
        {
          "archives_per_page": 50,
          "authenticated_progress": 1,
          "debug_mode": 0,
          "has_password": 1,
          "motd": "",
          "name": "Legacy",
          "nofun_mode": 0,
          "server_tracks_progress": 0,
          "version": "0.8.9",
          "version_name": "Legacy"
        }
        """.utf8)
        stub(condition: isHost("localhost")
                && isPath("/api/info")
                && isMethodGET()) { _ in
            HTTPStubsResponse(
                data: legacyBody,
                statusCode: 200,
                headers: ["Content-Type": "application/json"]
            )
        }

        let actual = try await service.verifyClient(connection: ServerConnection(url: url, apiKey: "newKey"))
        XCTAssertEqual(actual.archivesPerPage, 50)
        XCTAssertEqual(actual.authenticatedProgress, true)
        XCTAssertEqual(actual.debugMode, false)
        XCTAssertEqual(actual.hasPassword, true)
        XCTAssertEqual(actual.nofunMode, false)
        XCTAssertEqual(actual.serverTracksProgress, false)
        XCTAssertTrue(actual.supportsServerProgress(apiKey: "newKey"))
        XCTAssertFalse(actual.supportsServerProgress(apiKey: ""))
    }

    func testStartupCheckRefreshesServerProgressPreference() async throws {
        UserDefaults.standard.set(false, forKey: SettingsKey.serverProgress)

        let body = Data("""
        {
          "archives_per_page": 100,
          "authenticated_progress": true,
          "debug_mode": false,
          "has_password": true,
          "motd": "",
          "name": "LANraragi",
          "nofun_mode": false,
          "server_tracks_progress": false,
          "version": "0.9.80",
          "version_name": "Test"
        }
        """.utf8)
        stub(condition: isHost("localhost")
                && isPath("/api/info")
                && isMethodGET()) { _ in
            HTTPStubsResponse(
                data: body,
                statusCode: 200,
                headers: ["Content-Type": "application/json"]
            )
        }

        let localService = LANraragiService()
        let withKey = await localService.checkServerVersion(
            connection: ServerConnection(url: url, apiKey: apiKey)
        )
        XCTAssertEqual(withKey?.supportsServerProgress, true)
        let storedCapabilities = await localService.capabilities
        XCTAssertEqual(storedCapabilities, withKey)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: SettingsKey.serverProgress))

        let withoutKey = await localService.checkServerVersion(
            connection: ServerConnection(url: url, apiKey: "")
        )
        XCTAssertEqual(withoutKey?.supportsServerProgress, false)
    }

    @MainActor
    func testAppFeatureStartupCheckRefreshesServerProgressInAppStorage() async {
        let suite = "AppFeatureStartup-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let localService = LANraragiService()

        let unconfiguredStore = makeAppFeatureStartupStore(defaults: defaults, service: localService)
        await unconfiguredStore.send(.checkServerVersionAtStartup)

        stubStartupInfo(authenticatedProgress: true)
        defaults.set(url, forKey: SettingsKey.lanraragiUrl)
        defaults.set(apiKey, forKey: SettingsKey.lanraragiApiKey)
        defaults.set(false, forKey: SettingsKey.serverProgress)

        let configuredStore = makeAppFeatureStartupStore(defaults: defaults, service: localService)
        await configuredStore.send(.checkServerVersionAtStartup)
        let expectedEnabled = ServerCapabilities(serverVersion: "0.9.80", supportsServerProgress: true)
        await configuredStore.receive(\.serverCapabilitiesResolved) {
            $0.$serverProgress.withLock { $0 = true }
        }
        let enabledCapabilities = await localService.capabilities
        XCTAssertEqual(enabledCapabilities, expectedEnabled)
        XCTAssertTrue(defaults.bool(forKey: SettingsKey.serverProgress))

        defaults.set("", forKey: SettingsKey.lanraragiApiKey)
        let noKeyStore = makeAppFeatureStartupStore(defaults: defaults, service: localService)
        await noKeyStore.send(.checkServerVersionAtStartup)
        let expectedDisabled = ServerCapabilities(serverVersion: "0.9.80", supportsServerProgress: false)
        await noKeyStore.receive(\.serverCapabilitiesResolved) {
            $0.$serverProgress.withLock { $0 = false }
        }
        let disabledCapabilities = await localService.capabilities
        XCTAssertEqual(disabledCapabilities, expectedDisabled)
        XCTAssertFalse(defaults.bool(forKey: SettingsKey.serverProgress))
    }

    @MainActor
    private func makeAppFeatureStartupStore(
        defaults: UserDefaults,
        service: LANraragiService
    ) -> TestStoreOf<AppFeature> {
        let store = withDependencies {
            $0.defaultAppStorage = defaults
            $0.lanraragiService = service
        } operation: {
            TestStore(initialState: AppFeature.State()) {
                AppFeature()
            }
        }
        store.timeout = .seconds(5)
        return store
    }

    private func stubStartupInfo(authenticatedProgress: Bool) {
        let body = Data("""
        {
          "archives_per_page": 100,
          "authenticated_progress": \(authenticatedProgress),
          "debug_mode": false,
          "has_password": true,
          "motd": "",
          "name": "LANraragi",
          "nofun_mode": false,
          "server_tracks_progress": false,
          "version": "0.9.80",
          "version_name": "Test"
        }
        """.utf8)
        stub(condition: isHost("localhost")
                && isPath("/api/info")
                && isMethodGET()) { @Sendable _ in
            HTTPStubsResponse(
                data: body,
                statusCode: 200,
                headers: ["Content-Type": "application/json"]
            )
        }
    }

    func testStaleStartupCheckDoesNotOverwriteVerifiedServerConnectionOrCapabilities() async throws {
        let oldConnection = ServerConnection(url: "https://old.example", apiKey: "oldKey")
        let newConnection = ServerConnection(url: "https://new.example", apiKey: "newKey")
        let localService = LANraragiService(connection: oldConnection)

        let started = DispatchSemaphore(value: 0)
        stubServerInfo(
            host: "old.example",
            version: "0.9.60",
            serverTracksProgress: true,
            requestDelay: 1.0,
            started: started
        )
        stubServerInfo(host: "new.example", version: "0.9.80", serverTracksProgress: false)
        stub(condition: isHost("new.example")
                && isPath("/api/categories")
                && isMethodGET()
                && hasHeaderNamed("Authorization", value: "Bearer bmV3S2V5")) { @Sendable _ in
            HTTPStubsResponse(data: Data("[]".utf8), statusCode: 200, headers: ["Content-Type": "application/json"])
        }

        let startupTask = Task {
            await localService.checkServerVersion(connection: oldConnection)
        }
        XCTAssertEqual(started.wait(timeout: .now() + 5), .success)

        _ = try await localService.verifyClient(connection: newConnection)

        let startupResult = await startupTask.value
        XCTAssertNil(startupResult)
        let capabilities = await localService.capabilities
        XCTAssertEqual(capabilities, ServerCapabilities(serverVersion: "0.9.80", supportsServerProgress: false))

        let categories = try await localService.retrieveCategories()
        XCTAssertTrue(categories.isEmpty)
    }

    @MainActor
    func testAppFeatureIgnoresStaleStartupCapabilitiesAfterConnectionChanges() async {
        let suite = "AppFeatureStale-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set("https://new.example", forKey: SettingsKey.lanraragiUrl)
        defaults.set("newKey", forKey: SettingsKey.lanraragiApiKey)
        defaults.set(false, forKey: SettingsKey.serverProgress)

        let store = makeAppFeatureStartupStore(
            defaults: defaults,
            service: LANraragiService()
        )
        let oldConnection = ServerConnection(url: "https://old.example", apiKey: "oldKey")
        let staleCapabilities = ServerCapabilities(serverVersion: "0.9.80", supportsServerProgress: true)

        await store.send(.serverCapabilitiesResolved(connection: oldConnection, capabilities: staleCapabilities))
        XCTAssertFalse(store.state.serverProgress)
        XCTAssertFalse(defaults.bool(forKey: SettingsKey.serverProgress))
    }

    private func stubServerInfo(
        host: String,
        version: String,
        serverTracksProgress: Bool,
        requestDelay: TimeInterval = 0,
        started: DispatchSemaphore? = nil
    ) {
        let body = Data("""
        {
          "archives_per_page": 100,
          "debug_mode": false,
          "has_password": true,
          "motd": "",
          "name": "LANraragi",
          "nofun_mode": false,
          "server_tracks_progress": \(serverTracksProgress),
          "version": "\(version)",
          "version_name": "Test"
        }
        """.utf8)
        stub(condition: isHost(host) && isPath("/api/info") && isMethodGET()) { @Sendable _ in
            started?.signal()
            let response = HTTPStubsResponse(
                data: body,
                statusCode: 200,
                headers: ["Content-Type": "application/json"]
            )
            if requestDelay > 0 {
                return response.requestTime(requestDelay, responseTime: 0)
            }
            return response
        }
    }

    func testVerifyingAnotherServerSendsLaterRequestsThereWithItsKey() async throws {
        try await configureVerifiedClient()
        stub(condition: isHost("other.example")
                && isPath("/api/info")
                && isMethodGET()
                && hasHeaderNamed("Authorization", value: "Bearer bmV3S2V5")) { _ in
            HTTPStubsResponse(
                    fileAtPath: OHPathForFile("ServerInfoResponse.json", type(of: self))!,
                    statusCode: 200, headers: ["Content-Type": "application/json"])
        }
        stub(condition: isHost("other.example")
                && isPath("/api/categories")
                && isMethodGET()
                && hasHeaderNamed("Authorization", value: "Bearer bmV3S2V5")) { _ in
            HTTPStubsResponse(data: Data("[]".utf8), statusCode: 200, headers: ["Content-Type": "application/json"])
        }

        _ = try await service.verifyClient(
            connection: ServerConnection(url: "https://other.example", apiKey: "newKey")
        )
        let categories = try await service.retrieveCategories()

        XCTAssertTrue(categories.isEmpty)
        // The service is shared, so point it back at the test server for later tests.
        try await configureVerifiedClient()
    }

    func testGetServerInfoUnauthorized() async throws {
        try await configureVerifiedClient()
        stub(condition: isHost("other.example")
                && isPath("/api/info")
                && isMethodGET()
                && hasHeaderNamed("Authorization", value: "Bearer d3JvbmdLZXk=")) { _ in
            HTTPStubsResponse(
                    fileAtPath: OHPathForFile("UnauthorizedResponse.json", type(of: self))!,
                    statusCode: 401, headers: ["Content-Type": "application/json"])
        }

        do {
            _ = try await service.verifyClient(
                connection: ServerConnection(url: "https://other.example", apiKey: "wrongKey")
            )
            XCTFail("Expected an unauthorized server to fail verification")
        } catch {
            guard case let .httpStatus(statusCode, _) = error as? LANraragiError else {
                XCTFail("Expected LANraragiError.httpStatus, got \(error)")
                return
            }
            XCTAssertEqual(statusCode, 401)
        }

        // A failed verification keeps using the server and key that already work.
        stub(condition: isHost("localhost")
                && isPath("/api/categories")
                && isMethodGET()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
            HTTPStubsResponse(data: Data("[]".utf8), statusCode: 200, headers: ["Content-Type": "application/json"])
        }
        let categories = try await service.retrieveCategories()
        XCTAssertTrue(categories.isEmpty)
    }

    func testStampSupportStartsWithServerVersionZeroNineEighty() async {
        await service.updateServerCapabilities(ServerCapabilities(serverVersion: "0.9.79"))
        let unsupported = await service.supportsStamps
        XCTAssertEqual(unsupported, false)

        await service.updateServerCapabilities(ServerCapabilities(serverVersion: "0.9.80"))
        let supported = await service.supportsStamps
        XCTAssertEqual(supported, true)
    }

    func testChapterMutationSupportStartsWithServerVersionZeroNineSeventy() async {
        await service.updateServerCapabilities(ServerCapabilities(serverVersion: "0.9.69"))
        let unsupported = await service.supportsChapterMutations
        XCTAssertEqual(unsupported, false)

        await service.updateServerCapabilities(ServerCapabilities(serverVersion: "0.9.70"))
        let supported = await service.supportsChapterMutations
        XCTAssertEqual(supported, true)
    }

    func testSearchArchiveDecodesArchiveWithoutTags() async throws {
        try await configureVerifiedClient()

        // Archives with no tags come back from the server without a `tags` key.
        stub(condition: isHost("localhost")
                && isPath("/api/search")
                && isMethodGET()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
            HTTPStubsResponse(
                jsonObject: [
                    "data": [[
                        "arcid": "abcd1234", "extension": "zip", "isnew": "false",
                        "title": "title", "pagecount": 18, "progress": 4
                    ]],
                    "draw": 0, "recordsFiltered": 1, "recordsTotal": 1
                ],
                statusCode: 200, headers: ["Content-Type": "application/json"])
        }

        let actual = try await service.searchArchive()
        XCTAssertEqual(actual.data.map(\.arcid), ["abcd1234"])
        XCTAssertNil(actual.data[0].tags)
        XCTAssertEqual(actual.data[0].title, "title")
    }

    func testSearchArchiveThrowsInitializingErrorOn204() async throws {
        try await configureVerifiedClient()

        stub(condition: isHost("localhost")
                && isPath("/api/search")
                && isMethodGET()) { _ in
            HTTPStubsResponse(data: Data(), statusCode: 204, headers: nil)
        }

        do {
            _ = try await service.searchArchive()
            XCTFail("Expected 204 response to throw searchEngineInitializing")
        } catch let error as LANraragiError {
            XCTAssertEqual(error, .searchEngineInitializing)
        }
    }

    func testRetrieveStampsUsesOneBasedPagePath() async throws {
        try await configureVerifiedClient()

        let response = Data("""
        {
          "result": [
            {
              "id": "STAMPS_3_1777224824662",
              "position": "12.5,34",
              "content": "Translation note"
            }
          ]
        }
        """.utf8)
        stub(condition: isHost("localhost")
                && isPath("/api/archives/\(archiveId)/stamps/3")
                && isMethodGET()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
            HTTPStubsResponse(data: response, statusCode: 200, headers: ["Content-Type": "application/json"])
        }

        let actual = try await service.retrieveStamps(id: archiveId, page: 3)

        XCTAssertEqual(
            actual.result,
            [
                ArchiveStamp(
                    id: "STAMPS_3_1777224824662",
                    position: "12.5,34",
                    content: "Translation note"
                )
            ]
        )
    }

    func testRetrieveStampedPagesDecodesPageNumbers() async throws {
        try await configureVerifiedClient()
        let response = Data(#"{"result":["1","3","5"]}"#.utf8)
        stub(condition: isHost("localhost")
                && isPath("/api/archives/\(archiveId)/stamps")
                && isMethodGET()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { @Sendable _ in
            HTTPStubsResponse(data: response, statusCode: 200, headers: ["Content-Type": "application/json"])
        }

        let actual = try await service.retrieveStampedPages(id: archiveId)
        XCTAssertEqual(actual.pages, [1, 3, 5])
    }

    func testRetrieveStampedPagesDecodesEmptyResult() async throws {
        try await configureVerifiedClient()
        let response = Data(#"{"result":[]}"#.utf8)
        stub(condition: isHost("localhost")
                && isPath("/api/archives/\(archiveId)/stamps")
                && isMethodGET()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { @Sendable _ in
            HTTPStubsResponse(data: response, statusCode: 200, headers: ["Content-Type": "application/json"])
        }

        let actual = try await service.retrieveStampedPages(id: archiveId)
        XCTAssertTrue(actual.pages.isEmpty)
    }

    func testAddStampUsesPutQueryContract() async throws {
        try await configureVerifiedClient()

        let response = Data("""
        {
          "operation": "add_stamp",
          "stamp_id": "STAMPS_3_1777224824662",
          "success": 1
        }
        """.utf8)
        stub(condition: isHost("localhost")
                && isPath("/api/archives/\(archiveId)/stamps/3")
                && containsQueryParams([
                    "content": "Translation note",
                    "position": "12.5,34.0"
                ])
                && isMethodPUT()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")
                && { $0.ohhttpStubs_httpBody == nil }) { _ in
            HTTPStubsResponse(data: response, statusCode: 200, headers: ["Content-Type": "application/json"])
        }

        let actual = try await service.addStamp(
            id: archiveId,
            page: 3,
            content: "Translation note",
            position: "12.5,34.0"
        )

        XCTAssertEqual(
            actual,
            AddStampResponse(
                stampId: "STAMPS_3_1777224824662",
                success: 1
            )
        )
    }

    func testAddArchiveChapterUsesPutQueryContract() async throws {
        try await configureVerifiedClient()

        stub(condition: isHost("localhost")
                && isPath("/api/archives/\(archiveId)/toc")
                && containsQueryParams([
                    "page": "3",
                    "title": "Chapter & notes"
                ])
                && isMethodPUT()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")
                && { $0.ohhttpStubs_httpBody == nil }) { _ in
            HTTPStubsResponse(
                data: Data("{\"operation\":\"update_toc\",\"success\":1}".utf8),
                statusCode: 200,
                headers: ["Content-Type": "application/json"]
            )
        }

        let actual = try await service.addArchiveChapter(
            id: archiveId,
            page: 3,
            title: "Chapter & notes"
        )

        XCTAssertEqual(actual.success, 1)
    }

    func testDeleteArchiveChapterUsesDeleteQueryContract() async throws {
        try await configureVerifiedClient()

        stub(condition: isHost("localhost")
                && isPath("/api/archives/\(archiveId)/toc")
                && containsQueryParams(["page": "3"])
                && isMethodDELETE()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")
                && { $0.ohhttpStubs_httpBody == nil }) { _ in
            HTTPStubsResponse(
                data: Data("{\"operation\":\"remove_toc\",\"success\":1}".utf8),
                statusCode: 200,
                headers: ["Content-Type": "application/json"]
            )
        }

        let actual = try await service.deleteArchiveChapter(id: archiveId, page: 3)

        XCTAssertEqual(actual.success, 1)
    }

    func testUpdateStampUsesPutQueryContract() async throws {
        try await configureVerifiedClient()

        let stampId = "STAMPS_3_1777224824662"
        stub(condition: isHost("localhost")
                && isPath("/api/stamps/\(stampId)")
                && containsQueryParams(["content": "Updated note & detail"])
                && isMethodPUT()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")
                && { $0.ohhttpStubs_httpBody == nil }) { _ in
            HTTPStubsResponse(
                data: Data("""
                {
                  "operation": "update_stamp",
                  "success": 1
                }
                """.utf8),
                statusCode: 200,
                headers: ["Content-Type": "application/json"]
            )
        }

        let actual = try await service.updateStamp(id: stampId, content: "Updated note & detail")

        XCTAssertEqual(actual.success, 1)
    }

    func testDeleteStampUsesDeleteContract() async throws {
        try await configureVerifiedClient()

        let stampId = "STAMPS_3_1777224824662"
        stub(condition: isHost("localhost")
                && isPath("/api/stamps/\(stampId)")
                && isMethodDELETE()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")
                && { $0.ohhttpStubs_httpBody == nil }) { _ in
            HTTPStubsResponse(
                data: Data("""
                {
                  "operation": "delete_stamp",
                  "success": 1
                }
                """.utf8),
                statusCode: 200,
                headers: ["Content-Type": "application/json"]
            )
        }

        let actual = try await service.deleteStamp(id: stampId)

        XCTAssertEqual(actual.success, 1)
    }

    func testRetrieveArchiveThumbnailReturnsImageData() async throws {
        try await configureVerifiedClient()

        let expected = Data([0xFF, 0xD8, 0xFF, 0xDB])
        stub(condition: isHost("localhost")
                && isPath("/api/archives/id/thumbnail")
                && containsQueryParams(["no_fallback": "true", "page": "3"])
                && isMethodGET()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
            HTTPStubsResponse(data: expected, statusCode: 200, headers: ["Content-Type": "image/jpeg"])
        }

        let actual = try await service.retrieveArchiveThumbnail(id: "id", page: 3)
        XCTAssertEqual(actual, expected)
    }

    func testRetrieveArchiveThumbnailReturnsNilWhenQueued() async throws {
        try await configureVerifiedClient()

        let queuedResponse = Data("""
        {
          "operation": "serve_thumbnail",
          "id": 42
        }
        """.utf8)
        stub(condition: isHost("localhost")
                && isPath("/api/archives/id/thumbnail")
                && containsQueryParams(["no_fallback": "true", "page": "0"])
                && isMethodGET()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
            HTTPStubsResponse(
                data: queuedResponse,
                statusCode: 202,
                headers: ["Content-Type": "application/json"]
            )
        }

        let actual = try await service.retrieveArchiveThumbnail(id: "id")
        XCTAssertNil(actual)
    }

    func testRetrieveGeneratedArchiveThumbnailReturnsImageData() async throws {
        try await configureVerifiedClient()

        let expected = Data([0x89, 0x50, 0x4E, 0x47])
        stub(condition: isHost("localhost")
                && isPath("/api/archives/id/thumbnail")
                && containsQueryParams([
                    "cachebust": "99",
                    "no_fallback": "true",
                    "page": "5"
                ])
                && isMethodGET()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
            HTTPStubsResponse(data: expected, statusCode: 200, headers: ["Content-Type": "image/png"])
        }

        let actual = try await service.retrieveGeneratedArchiveThumbnail(id: "id", page: 5, cacheBust: 99)
        XCTAssertEqual(actual, expected)
    }

    /// A download cancelled partway keeps its 200 status and part of the image. Returning those bytes
    /// saved slider previews that showed only the top of the page.
    func testCancelledThumbnailDownloadThrowsInsteadOfReturningPartOfTheImage() async throws {
        try await configureVerifiedClient()
        let imageData = Data(repeating: 0xAB, count: 200_000)
        stub(condition: isHost("localhost")
                && isPath("/api/archives/id/thumbnail")
                && isMethodGET()) { _ in
            // Headers arrive at once; the body takes three seconds.
            HTTPStubsResponse(data: imageData, statusCode: 200, headers: ["Content-Type": "image/jpeg"])
                .requestTime(0, responseTime: 3)
        }
        let service = try XCTUnwrap(service)

        let download = Task {
            try await service.retrieveGeneratedArchiveThumbnail(id: "id", page: 5, cacheBust: 99)
        }
        try await Task.sleep(for: .milliseconds(500))
        download.cancel()

        do {
            let data = try await download.value
            XCTFail("Expected the cancelled download to throw, got \(data?.count ?? 0) of \(imageData.count) bytes")
        } catch {}
    }

    /// Background preview downloads must not use the network in Low Data Mode.
    func testBackgroundThumbnailDownloadIsNotAllowedInLowDataMode() async throws {
        try await configureVerifiedClient()
        let requests = OSAllocatedUnfairLock(initialState: [Bool]())
        stub(condition: isHost("localhost")
                && isPath("/api/archives/id/thumbnail")
                && isMethodGET()) { request in
            requests.withLock { $0.append(request.allowsConstrainedNetworkAccess) }
            return HTTPStubsResponse(data: Data([0xFF]), statusCode: 200, headers: ["Content-Type": "image/jpeg"])
        }

        _ = try await service.retrieveGeneratedArchiveThumbnail(id: "id", page: 5, cacheBust: 99)
        _ = try await service.retrieveGeneratedArchiveThumbnail(id: "id", page: 5, cacheBust: 99, background: true)

        XCTAssertEqual(requests.withLock { $0 }, [true, false])
    }

    func testLowDataModeErrorMapsToBlockedByLowDataMode() async throws {
        try await configureVerifiedClient()
        stub(condition: isHost("localhost") && isPath("/api/archives/id/thumbnail")) { @Sendable _ in
            HTTPStubsResponse(error: URLError(
                .notConnectedToInternet,
                userInfo: [
                    NSURLErrorNetworkUnavailableReasonKey: URLError.NetworkUnavailableReason.constrained.rawValue
                ]
            ))
        }

        do {
            _ = try await service.retrieveGeneratedArchiveThumbnail(
                id: "id", page: 5, cacheBust: 99, background: true
            )
            XCTFail("Expected Low Data Mode error")
        } catch {
            XCTAssertEqual(error as? LANraragiError, .blockedByLowDataMode)
        }
    }

    func testFetchArchivePageStreamsCompletion() async throws {
        try await configureVerifiedClient()
        let expected = Data([0xFF, 0xD8, 0xFF, 0xE0])
        stub(condition: isHost("localhost")
                && isPath("/api/archives/id/page")
                && containsQueryParams(["path": "001.jpg"])
                && isMethodGET()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { @Sendable _ in
            HTTPStubsResponse(data: expected, statusCode: 200, headers: ["Content-Type": "image/jpeg"])
        }

        let stream = await service.fetchArchivePage(page: "./api/archives/id/page?path=001.jpg")
        var completedURL: URL?
        for try await event in stream {
            if case let .completed(url) = event {
                completedURL = url
            }
        }
        let downloadedURL = try XCTUnwrap(completedURL)
        defer { try? FileManager.default.removeItem(at: downloadedURL) }
        XCTAssertEqual(try Data(contentsOf: downloadedURL), expected)
    }

    func testFetchArchivePageMapsHTTP404ToLANraragiError() async throws {
        try await configureVerifiedClient()
        stub(condition: isHost("localhost")
                && isPath("/api/archives/id/page")
                && containsQueryParams(["path": "missing.jpg"])) { @Sendable _ in
            HTTPStubsResponse(data: Data(), statusCode: 404, headers: nil)
        }

        let stream = await service.fetchArchivePage(page: "./api/archives/id/page?path=missing.jpg")
        do {
            for try await _ in stream {}
            XCTFail("Expected 404 download error")
        } catch {
            guard case let .httpStatus(statusCode, _) = error as? LANraragiError else {
                XCTFail("Expected LANraragiError.httpStatus, got \(error)")
                return
            }
            XCTAssertEqual(statusCode, 404)
        }
    }

    func testFetchArchivePageCancellationCancelsDownload() async throws {
        try await configureVerifiedClient()
        let started = DispatchSemaphore(value: 0)
        stub(condition: isHost("localhost")
                && isPath("/api/archives/id/page")
                && containsQueryParams(["path": "slow.jpg"])) { @Sendable _ in
            started.signal()
            return HTTPStubsResponse(
                data: Data(repeating: 0xAA, count: 1024),
                statusCode: 200,
                headers: ["Content-Type": "image/jpeg"]
            ).requestTime(5, responseTime: 5)
        }

        let service = try XCTUnwrap(service)
        let startTime = ContinuousClock.now
        let downloadTask = Task {
            let stream = await service.fetchArchivePage(page: "./api/archives/id/page?path=slow.jpg")
            for try await _ in stream {}
            try Task.checkCancellation()
        }
        XCTAssertEqual(started.wait(timeout: .now() + 5), .success)
        downloadTask.cancel()

        do {
            try await downloadTask.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            XCTAssertLessThan(ContinuousClock.now - startTime, .seconds(3))
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    func testUpdateArchiveThumbnailSendsPageAsQueryParameter() async throws {
        try await configureVerifiedClient()

        let body = "{ \"operation\": \"update_thumbnail\", \"success\": 1 }"
        stub(condition: isHost("localhost")
                && isPath("/api/archives/id/thumbnail")
                && containsQueryParams(["page": "4"])
                && isMethodPUT()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
            HTTPStubsResponse(data: Data(body.utf8), statusCode: 200, headers: ["Content-Type": "application/json"])
        }

        let actual = try await service.updateArchiveThumbnail(id: "id", page: 4)
        XCTAssertEqual(actual, body)
    }

    func testQueuePageThumbnailsReturnsQueuedJob() async throws {
        try await configureVerifiedClient()

        let body = Data("""
        {
          "job": 42,
          "operation": "generate_page_thumbnails",
          "success": 1
        }
        """.utf8)
        stub(condition: isHost("localhost")
                && isPath("/api/archives/id/files/thumbnails")
                && isMethodPOST()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
            HTTPStubsResponse(
                data: body,
                statusCode: 202,
                headers: ["Content-Type": "application/json"]
            )
        }

        let actual = try await service.queuePageThumbnails(id: "id")
        XCTAssertEqual(actual.job, 42)
        XCTAssertNil(actual.message)
        XCTAssertEqual(actual.operation, "generate_page_thumbnails")
        XCTAssertEqual(actual.success, "1")
    }

    func testQueuePageThumbnailsReturnsAlreadyGeneratedMessage() async throws {
        try await configureVerifiedClient()

        let body = Data("""
        {
          "message": "No job queued, all thumbnails already exist.",
          "operation": "generate_page_thumbnails",
          "success": "1"
        }
        """.utf8)
        stub(condition: isHost("localhost")
                && isPath("/api/archives/id/files/thumbnails")
                && isMethodPOST()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
            HTTPStubsResponse(
                data: body,
                statusCode: 200,
                headers: ["Content-Type": "application/json"]
            )
        }

        let actual = try await service.queuePageThumbnails(id: "id")
        XCTAssertNil(actual.job)
        XCTAssertEqual(actual.message, "No job queued, all thumbnails already exist.")
        XCTAssertEqual(actual.operation, "generate_page_thumbnails")
        XCTAssertEqual(actual.success, "1")
    }

    func testQueueUrlDownloadSendsUrlAsQueryParameter() async throws {
        try await configureVerifiedClient()

        let downloadUrl = "https://example.com/archive.zip"
        let body = Data("""
        {
          "job": 86,
          "operation": "download_url",
          "success": 1,
          "url": "\(downloadUrl)"
        }
        """.utf8)
        stub(condition: isHost("localhost")
                && isPath("/api/download_url")
                && containsQueryParams(["url": downloadUrl])
                && isMethodPOST()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
            HTTPStubsResponse(
                data: body,
                statusCode: 200,
                headers: ["Content-Type": "application/json"]
            )
        }

        let actual = try await service.queueUrlDownload(downloadUrl: downloadUrl)
        XCTAssertEqual(actual.job, 86)
        XCTAssertEqual(actual.operation, "download_url")
        XCTAssertEqual(actual.success, 1)
        XCTAssertEqual(actual.url, downloadUrl)
    }

    func testSearchArchive() async throws {
        try await configureVerifiedClient()

        stub(condition: isHost("localhost")
                && isPath("/api/search")
                && hasExactQuery([
                    "category": "SET_12345678", "filter": "artist:test", "start": "100",
                    "sortby": "date_added", "order": "desc", "groupby_tanks": "true"
                ])
                && isMethodGET()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
            HTTPStubsResponse(
                    fileAtPath: OHPathForFile("ArchiveSearchResponse.json", type(of: self))!,
                    statusCode: 200, headers: ["Content-Type": "application/json"])
        }

        let actual = try await service.searchArchive(
            category: "SET_12345678", filter: "artist:test", start: "100",
            sortby: "date_added", order: "desc", groupByTanks: true
        )
        XCTAssertNotNil(actual)
        XCTAssertEqual(actual.data.count, 1)
        XCTAssertEqual(actual.draw, 0)
        XCTAssertEqual(actual.recordsFiltered, 1)
        XCTAssertEqual(actual.recordsTotal, 1234)
        XCTAssertEqual(
            actual.data[0].toc,
            [
                ArchiveChapter(name: "Chapter 1", page: 1),
                ArchiveChapter(name: "Chapter 2", page: 5)
            ]
        )
        XCTAssertEqual(actual.data[0].toArchiveItem().toc, actual.data[0].toc)
    }

    func testSearchArchiveDecodesTankResultAndCanDisableGrouping() async throws {
        try await configureVerifiedClient()

        let tankId = self.tankId
        let body = Data("""
        {
          "data": [{
            "archive_count": 2,
            "arcid": "\(tankId)",
            "extension": ".tank",
            "filename": "",
            "isnew": "false",
            "lastreadtime": 1783084725,
            "pagecount": 47,
            "progress": 1,
            "size": 77747883,
            "summary": "summary",
            "tags": "artist:test",
            "title": "test"
          }],
          "draw": 0,
          "recordsFiltered": 1,
          "recordsTotal": 1
        }
        """.utf8)

        stub(condition: isHost("localhost")
                && isPath("/api/search")
                && containsQueryParams(["category": "SET_12345678", "groupby_tanks": "false"])
                && isMethodGET()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
            HTTPStubsResponse(data: body, statusCode: 200, headers: ["Content-Type": "application/json"])
        }

        let actual = try await service.searchArchive(category: "SET_12345678", groupByTanks: false)
        XCTAssertEqual(actual.data[0].arcid, tankId)
        XCTAssertEqual(actual.data[0].archiveCount, 2)
        XCTAssertEqual(actual.data[0].extension, ".tank")
    }

    func testCreateTankoubonWithOrderedArchives() async throws {
        try await configureVerifiedClient()

        let tankId = self.tankId
        let archives = [archiveId, String(archiveId.reversed())]
        stub(condition: isHost("localhost")
                && isPath("/api/tankoubons")
                && isMethodPUT()) { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer YXBpS2V5")
            XCTAssertTrue(request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix(
                "application/x-www-form-urlencoded"
            ) == true)
            let body = request.ohhttpStubs_httpBody.flatMap { String(data: $0, encoding: .utf8) }
            let name = URLComponents(string: "?\(body ?? "")")?.queryItems?.first { $0.name == "name" }?.value
            XCTAssertEqual(name, "New Tank")
            return HTTPStubsResponse(
                data: Data("{\"operation\":\"create_tankoubon\",\"tankoubon_id\":\"\(tankId)\",\"success\":1}".utf8),
                statusCode: 200,
                headers: ["Content-Type": "application/json"]
            )
        }
        stub(condition: isHost("localhost")
                && isPath("/api/tankoubons/\(tankId)")
                && isMethodPUT()) { request in
            let body = request.ohhttpStubs_httpBody.flatMap {
                try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
            }
            XCTAssertEqual(body?["archives"] as? [String], archives)
            XCTAssertNil(body?["metadata"])
            return HTTPStubsResponse(
                data: Data("{\"success\":1}".utf8),
                statusCode: 200,
                headers: ["Content-Type": "application/json"]
            )
        }

        let created = try await service.createTankoubon(name: "New Tank")
        let updated = try await service.updateTankoubon(
            id: try XCTUnwrap(created.tankoubonId), archives: archives
        )

        XCTAssertEqual(created.success, 1)
        XCTAssertEqual(updated.success, 1)
    }

    func testRetrieveFullTankoubonAndThumbnail() async throws {
        try await configureVerifiedClient()

        let tankId = self.tankId
        let archiveId = self.archiveId
        let fullBody = Data("""
        {
          "result": {
            "id": "\(tankId)",
            "name": "Tank",
            "summary": "Summary",
            "tags": "artist:test",
            "progress": 3,
            "archives": ["\(archiveId)"],
            "full_data": [{
              "arcid": "\(archiveId)",
              "extension": "zip",
              "filename": "archive.zip",
              "isnew": false,
              "lastreadtime": 1,
              "pagecount": 10,
              "progress": 0,
              "size": 100,
              "tags": "artist:test",
              "title": "Archive"
            }]
          },
          "total": 1,
          "filtered": 1
        }
        """.utf8)
        let imageData = Data([0xFF, 0xD8, 0xFF, 0xDB])

        stub(condition: isHost("localhost")
                && isPath("/api/tankoubons/\(tankId)/full")
                && containsQueryParams(["page": "-1"])
                && isMethodGET()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
            HTTPStubsResponse(data: fullBody, statusCode: 200, headers: nil)
        }
        stub(condition: isHost("localhost")
                && isPath("/api/tankoubons/\(tankId)/thumbnail")
                && containsQueryParams(["no_fallback": "true"])
                && isMethodGET()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
            HTTPStubsResponse(data: imageData, statusCode: 200, headers: ["Content-Type": "image/jpeg"])
        }

        let full = try await service.retrieveFullTankoubon(id: tankId)
        let thumbnail = try await service.retrieveTankoubonThumbnail(id: tankId)

        XCTAssertEqual(full.result.fullData?.first?.arcid, archiveId)
        XCTAssertEqual(thumbnail, imageData)
    }

    func testUpdateAndDeleteTankoubon() async throws {
        try await configureVerifiedClient()

        let tankId = self.tankId
        let successBody = Data("{ \"success\": 1 }".utf8)

        stub(condition: isHost("localhost")
                && isPath("/api/tankoubons/\(tankId)")
                && isMethodPUT()
                && hasHeaderNamed("Content-Type", value: "application/json")
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")
                && hasJSONBody([
                    "metadata": ["name": "Tank", "summary": "Summary", "tags": "artist:test", "append": false]
                ])) { _ in
            HTTPStubsResponse(data: successBody, statusCode: 200, headers: nil)
        }
        stub(condition: isHost("localhost")
                && isPath("/api/tankoubons/\(tankId)")
                && isMethodDELETE()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
            HTTPStubsResponse(data: successBody, statusCode: 200, headers: nil)
        }

        let update = try await service.updateTankoubon(
            id: tankId,
            name: "Tank",
            summary: "Summary",
            tags: "artist:test",
            appendTags: false
        )
        let delete = try await service.deleteTankoubon(id: tankId)

        XCTAssertEqual(update.success, 1)
        XCTAssertEqual(delete.success, 1)
    }

    func testUpdateThumbnailAndProgress() async throws {
        try await configureVerifiedClient()

        let tankId = self.tankId
        stub(condition: isHost("localhost")
                && isPath("/api/tankoubons/\(tankId)/thumbnail")
                && containsQueryParams(["page": "4"])
                && isMethodPUT()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
            let body = Data("{ \"operation\": \"update_tankoubon_thumbnail\", \"success\": 1 }".utf8)
            return HTTPStubsResponse(data: body, statusCode: 200, headers: nil)
        }
        stub(condition: isHost("localhost")
                && isPath("/api/tankoubons/\(tankId)/progress/5")
                && isMethodPUT()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
            let body = Data("""
            { "id": "\(tankId)", "operation": "update_tank_progress",
              "page": 5, "lastreadtime": 123943543, "success": 1 }
            """.utf8)
            return HTTPStubsResponse(data: body, statusCode: 200, headers: nil)
        }

        let thumbnail = try await service.updateTankoubonThumbnail(id: tankId, page: 4)
        let progress = try await service.updateTankoubonReadProgress(id: tankId, progress: 5)

        XCTAssertEqual(thumbnail.success, 1)
        XCTAssertEqual(progress.page, 5)
    }

    func testUnifiedItemThumbnailAndMutationRouting() async throws {
        try await configureVerifiedClient()

        let arcId = "archive_unified_1"
        let tankId = self.tankId
        let arcThumb = Data([0x01, 0x02]), tankThumb = Data([0x03, 0x04])
        let okData = Data("ok".utf8), successData = Data("{ \"success\": 1 }".utf8)

        stub(condition: isHost("localhost") && isPath("/api/archives/\(arcId)/thumbnail") && isMethodGET()) { _ in
            HTTPStubsResponse(data: arcThumb, statusCode: 200, headers: nil)
        }
        stub(condition: isHost("localhost") && isPath("/api/tankoubons/\(tankId)/thumbnail") && isMethodGET()) { _ in
            HTTPStubsResponse(data: tankThumb, statusCode: 200, headers: nil)
        }
        stub(condition: isHost("localhost")
            && isPath("/api/archives/\(arcId)/thumbnail")
            && containsQueryParams(["page": "2"]) && isMethodPUT()) { _ in
            HTTPStubsResponse(data: okData, statusCode: 200, headers: nil)
        }
        stub(condition: isHost("localhost")
            && isPath("/api/tankoubons/\(tankId)/thumbnail")
            && containsQueryParams(["page": "3"]) && isMethodPUT()) { _ in
            let body = Data("{ \"operation\": \"ok\", \"success\": 1 }".utf8)
            return HTTPStubsResponse(data: body, statusCode: 200, headers: nil)
        }
        stub(condition: isHost("localhost") && isPath("/api/archives/\(arcId)/progress/4") && isMethodPUT()) { _ in
            HTTPStubsResponse(data: okData, statusCode: 200, headers: nil)
        }
        stub(condition: isHost("localhost") && isPath("/api/tankoubons/\(tankId)/progress/6") && isMethodPUT()) { _ in
            let json: [String: Any] = ["id": tankId, "operation": "ok", "page": 6, "lastreadtime": 1, "success": 1]
            return HTTPStubsResponse(jsonObject: json, statusCode: 200, headers: nil)
        }
        stub(condition: isHost("localhost") && isPath("/api/archives/\(arcId)") && isMethodDELETE()) { _ in
            HTTPStubsResponse(data: successData, statusCode: 200, headers: nil)
        }
        stub(condition: isHost("localhost") && isPath("/api/tankoubons/\(tankId)") && isMethodDELETE()) { _ in
            HTTPStubsResponse(data: successData, statusCode: 200, headers: nil)
        }

        let fetchedArcThumb = try await service.retrieveItemThumbnail(id: arcId)
        let fetchedTankThumb = try await service.retrieveItemThumbnail(id: tankId)
        XCTAssertEqual(fetchedArcThumb, arcThumb)
        XCTAssertEqual(fetchedTankThumb, tankThumb)

        try await service.updateItemThumbnail(id: arcId, page: 2)
        try await service.updateItemThumbnail(id: tankId, page: 3)
        try await service.updateItemReadProgress(id: arcId, progress: 4)
        try await service.updateItemReadProgress(id: tankId, progress: 6)

        let deletedArc = try await service.deleteItem(id: arcId)
        let deletedTank = try await service.deleteItem(id: tankId)
        XCTAssertEqual(deletedArc.success, 1)
        XCTAssertEqual(deletedTank.success, 1)
    }

    func testUnifiedItemMetadataRouting() async throws {
        try await configureVerifiedClient()

        let arcId = "archive_unified_2"
        let tankId = self.tankId
        stub(condition: isHost("localhost") && isPath("/api/archives/\(arcId)/metadata") && isMethodGET()) { _ in
            let body = Data("""
            { "arcid": "\(arcId)", "extension": "zip", "isnew": false, "pagecount": 12,
              "progress": 2, "tags": "artist:a", "title": "Single" }
            """.utf8)
            return HTTPStubsResponse(data: body, statusCode: 200, headers: ["Content-Type": "application/json"])
        }
        stub(condition: isHost("localhost")
            && isPath("/api/tankoubons/\(tankId)/full")
            && containsQueryParams(["page": "-1"])
            && isMethodGET()) { _ in
            let body = Data("""
            {
              "result": {
                "id": "\(tankId)", "name": "Tank", "tags": "series:b", "progress": 5,
                "archives": ["a1", "a2"],
                "full_data": [
                  { "arcid": "a1", "extension": "zip", "isnew": false, "pagecount": 10, "progress": 0, "title": "P1" },
                  { "arcid": "a2", "extension": "cbz", "isnew": false, "pagecount": 15, "progress": 0, "title": "P2" }
                ]
              },
              "total": 2, "filtered": 2
            }
            """.utf8)
            return HTTPStubsResponse(data: body, statusCode: 200, headers: ["Content-Type": "application/json"])
        }

        let arcMeta = try await service.retrieveItemMetadata(id: arcId)
        let tankMeta = try await service.retrieveItemMetadata(id: tankId)
        XCTAssertEqual(arcMeta.name, "Single")
        XCTAssertEqual(arcMeta.pagecount, 12)
        XCTAssertEqual(tankMeta.name, "Tank")
        XCTAssertEqual(tankMeta.pagecount, 25)
        XCTAssertEqual(tankMeta.progress, 5)
    }

    func testRetrieveCategories() async throws {
        try await configureVerifiedClient()

        stub(condition: isHost("localhost")
                && isPath("/api/categories")
                && isMethodGET()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
            HTTPStubsResponse(
                    fileAtPath: OHPathForFile("ArchiveCategoriesResponse.json", type(of: self))!,
                    statusCode: 200, headers: ["Content-Type": "application/json"])
        }

        let actual = try await service.retrieveCategories()
        XCTAssertNotNil(actual)
        XCTAssertEqual(actual.count, 2)
        XCTAssertEqual(actual[0].archives.count, 5)
        XCTAssertEqual(actual[0].id, "SET_1234567")
        XCTAssertEqual(actual[0].last_used, "12345678")
        XCTAssertEqual(actual[0].name, "static")
        XCTAssertEqual(actual[0].pinned, "0")
        XCTAssertEqual(actual[0].search, "")

        XCTAssertEqual(actual[1].archives.count, 0)
        XCTAssertEqual(actual[1].id, "SET_0987654")
        XCTAssertEqual(actual[1].last_used, "098765432")
        XCTAssertEqual(actual[1].name, "dynamic")
        XCTAssertEqual(actual[1].pinned, "0")
        XCTAssertEqual(actual[1].search, "keyword")
    }

    func testExtractArchive() async throws {
        try await configureVerifiedClient()

        stub(condition: isHost("localhost")
                && isPath("/api/archives/1/files")
                && isMethodGET()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
            HTTPStubsResponse(
                    fileAtPath: OHPathForFile("ArchiveExtractResponse.json", type(of: self))!, statusCode: 200,
                    headers: ["Content-Type": "application/json"])
        }

        let actual = try await service.extractArchive(id: "1")
        XCTAssertNotNil(actual)
        XCTAssertEqual(actual.pages.count, 1)
        XCTAssertEqual(actual.pages[0], "./api/archives/abc123/page?path=def456/001.jpg")
    }

    func testExtractArchiveUsesLegacyEndpointOnOldServers() async throws {
        try await configureTestServer(version: TestServer.legacyVersion)

        stub(condition: isHost("localhost")
                && isPath("/api/archives/1/extract")
                && isMethodPOST()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
            HTTPStubsResponse(
                    fileAtPath: OHPathForFile("ArchiveExtractResponse.json", type(of: self))!, statusCode: 200,
                    headers: ["Content-Type": "application/json"])
        }

        let actual = try await service.extractArchive(id: "1")
        XCTAssertEqual(actual.pages, ["./api/archives/abc123/page?path=def456/001.jpg"])
    }

    func testUpdateArchiveMetadata() async throws {
        try await configureVerifiedClient()

        stub(condition: isHost("localhost")
                && isPath("/api/archives/id/metadata")
                && containsQueryParams(["tags": "tags", "title": "name"])
                && isMethodPUT()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
            HTTPStubsResponse(
                    fileAtPath: OHPathForFile("SetArchiveMetadataResponse.json", type(of: self))!,
                    statusCode: 200, headers: ["Content-Type": "application/json"])
        }

        let metadata = ArchiveItem(id: "id", name: "name", extension: "zip",
                                   tags: "tags", isNew: true,
                                   progress: 0, pagecount: 10, dateAdded: 1234)
        let actual = try await service.updateArchive(archive: metadata)
        let expected = try FileUtils.readJsonFile(filename: "SetArchiveMetadataResponse")
        XCTAssertEqual(actual, expected)
    }

    func testUpdateArchiveMetadataUnauthorized() async throws {
        try await configureVerifiedClient()

        stub(condition: isHost("localhost")
                && isPath("/api/archives/id/metadata")
                && containsQueryParams(["tags": "tags", "title": "name"])
                && isMethodPUT()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
            HTTPStubsResponse(
                    fileAtPath: OHPathForFile("UnauthorizedResponse.json", type(of: self))!,
                    statusCode: 401, headers: ["Content-Type": "application/json"])
        }

        let metadata = ArchiveItem(id: "id", name: "name", extension: "zip",
                                   tags: "tags", isNew: true,
                                   progress: 0, pagecount: 10, dateAdded: 1234)
        let actual = try? await service.updateArchive(archive: metadata)
        XCTAssertNil(actual)
    }

    func testDatabaseStatsAllowsNullNamespace() async throws {
        try await configureVerifiedClient()

        let body = Data("""
        [
          {
            "namespace": null,
            "text": "artbook",
            "weight": 3
          }
        ]
        """.utf8)

        stub(condition: isHost("localhost")
                && isPath("/api/database/stats")
                && hasExactQuery(["hide_excluded_namespaces": "true"])
                && isMethodGET()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
            HTTPStubsResponse(
                data: body,
                statusCode: 200,
                headers: ["Content-Type": "application/json"]
            )
        }

        let actual = try await service.databaseStats()
        XCTAssertEqual(actual.count, 1)
        XCTAssertEqual(actual[0].namespace, "")
        XCTAssertEqual(actual[0].text, "artbook")
        XCTAssertEqual(actual[0].weight, "3")
    }

    func testDatabaseStatsOmitsHideExcludedNamespacesOnLegacyServer() async throws {
        try await configureTestServer(version: TestServer.legacyVersion)

        let body = Data("""
        [
          {
            "namespace": "source",
            "text": "https://example.com",
            "weight": 1
          }
        ]
        """.utf8)

        stub(condition: isHost("localhost")
                && isPath("/api/database/stats")
                && isMethodGET()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { request in
            XCTAssertNil(request.url?.query)
            return HTTPStubsResponse(
                data: body,
                statusCode: 200,
                headers: ["Content-Type": "application/json"]
            )
        }

        let actual = try await service.databaseStats()
        XCTAssertEqual(actual.count, 1)
        XCTAssertEqual(actual[0].namespace, "source")
    }

    func testArchiveExtractionExpandsTankoubonAndOffsetsChapters() async throws {
        let tankJson = """
        {
          "result": {
            "id": "TANK_1",
            "name": "Omnibus",
            "tags": "artist:test",
            "archives": ["A1", "A2"],
            "full_data": [
              {
                "arcid": "A1", "extension": "zip", "isnew": false, "tags": "page:one",
                "title": "Part 1", "pagecount": 2, "progress": 0,
                "toc": [{"name": "Intro", "page": 1}, {"name": "Invalid", "page": 99}]
              },
              {
                "arcid": "A2", "extension": "cbz", "isnew": false, "tags": "page:two",
                "title": "Part 2", "pagecount": 2, "progress": 0,
                "toc": [{"name": "Middle", "page": 2}]
              }
            ]
          },
          "total": 2,
          "filtered": 2
        }
        """
        let tankoubon = try JSONDecoder().decode(TankoubonFullResponse.self, from: Data(tankJson.utf8))
        let extraction = try await ArchiveExtraction.extractForReading(
            id: "TANK_1",
            extractArchive: { id in
                ArchiveExtractResponse(
                    pages: ["./api/archives/\(id)/page?path=1.jpg", "./api/archives/\(id)/page?path=2.jpg"]
                )
            },
            retrieveFullTankoubon: { _ in tankoubon }
        )

        XCTAssertEqual(extraction.pages, [
            ReaderExtractedPage(archiveId: "A1", path: "./api/archives/A1/page?path=1.jpg", archivePageNumber: 1),
            ReaderExtractedPage(archiveId: "A1", path: "./api/archives/A1/page?path=2.jpg", archivePageNumber: 2),
            ReaderExtractedPage(archiveId: "A2", path: "./api/archives/A2/page?path=1.jpg", archivePageNumber: 1),
            ReaderExtractedPage(archiveId: "A2", path: "./api/archives/A2/page?path=2.jpg", archivePageNumber: 2)
        ])
        XCTAssertEqual(extraction.tankoubonDetails?.toc, [
            ArchiveChapter(name: "Intro", page: 1),
            ArchiveChapter(name: "Part 2", page: 3),
            ArchiveChapter(name: "Middle", page: 4)
        ])
        XCTAssertEqual(extraction.tankoubonDetails?.automaticChapterPages, [3])
    }

    func testCheckJobStatusAllowsStringId() async throws {
        try await configureVerifiedClient()

        let body = Data("""
        {
          "id": "7",
          "state": "finished",
          "task": "download_url",
          "result": {
            "success": 1,
            "url": "https://example.com/archive.zip",
            "title": "Archive Title",
            "message": "Done"
          }
        }
        """.utf8)

        stub(condition: isHost("localhost")
                && isPath("/api/minion/7/detail")
                && isMethodGET()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
            HTTPStubsResponse(
                data: body,
                statusCode: 200,
                headers: ["Content-Type": "application/json"]
            )
        }

        let actual = try await service.checkJobStatus(id: 7)
        XCTAssertEqual(actual.id, 7)
        XCTAssertEqual(actual.state, "finished")
        XCTAssertEqual(actual.task, "download_url")
        XCTAssertEqual(actual.result?.title, "Archive Title")
        XCTAssertEqual(actual.result?.message, "Done")
    }

    func testCheckBasicJobStatusDecodesPageThumbnailProgress() async throws {
        try await configureVerifiedClient()

        let body = Data("""
        {
          "state": "active",
          "task": "generate_page_thumbnails",
          "notes": {
            "1": "processed",
            "3": "processed",
            "total_pages": 10
          },
          "error": ""
        }
        """.utf8)

        stub(condition: isHost("localhost")
                && isPath("/api/minion/9")
                && isMethodGET()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
            HTTPStubsResponse(
                data: body,
                statusCode: 200,
                headers: ["Content-Type": "application/json"]
            )
        }

        let actual = try await service.checkBasicJobStatus(id: 9)
        XCTAssertEqual(actual.state, "active")
        XCTAssertEqual(actual.task, "generate_page_thumbnails")
        XCTAssertEqual(actual.processedPages, Set([1, 3]))
        XCTAssertEqual(actual.error, "")
    }

    func testCheckJobStatusAllowsNumericId() async throws {
        try await configureVerifiedClient()

        let body = Data("""
        {
          "id": 7,
          "state": "finished",
          "task": "download_url",
          "result": {
            "success": 1,
            "url": "https://example.com/archive.zip",
            "title": "Archive Title",
            "message": "Done"
          }
        }
        """.utf8)

        stub(condition: isHost("localhost")
                && isPath("/api/minion/7/detail")
                && isMethodGET()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
            HTTPStubsResponse(
                data: body,
                statusCode: 200,
                headers: ["Content-Type": "application/json"]
            )
        }

        let actual = try await service.checkJobStatus(id: 7)
        XCTAssertEqual(actual.id, 7)
        XCTAssertEqual(actual.state, "finished")
        XCTAssertEqual(actual.task, "download_url")
        XCTAssertEqual(actual.result?.title, "Archive Title")
        XCTAssertEqual(actual.result?.message, "Done")
    }

    func testCheckJobStatusDecodesLargeIdAndFailureShapes() async throws {
        try await configureVerifiedClient()
        struct JobStatusCase {
            let id: Int
            let json: String
            let isError: Bool
            let message: String
        }
        let cases = [
            JobStatusCase(
                id: 1000, json: #"{"id":1000,"state":"failed","task":"download_url","result":"Worker died"}"#,
                isError: true, message: "Worker died"
            ),
            JobStatusCase(
                id: 1001, json: #"{"id":"1001","state":"failed","task":"download_url","result":null}"#,
                isError: true, message: ""
            ),
            JobStatusCase(
                id: 1002,
                json: #"{"id":1002,"state":"failed","task":"download_url","result":{"error":"Plugin crashed"}}"#,
                isError: true, message: "Plugin crashed"
            ),
            JobStatusCase(
                id: 1003, json: #"{"id":1003,"state":"inactive","task":"download_url","result":null}"#,
                isError: false, message: ""
            )
        ]

        for entry in cases {
            let urlPath = "/api/minion/\(entry.id)/detail"
            stub(condition: isHost("localhost") && isPath(urlPath) && isMethodGET()) { _ in
                HTTPStubsResponse(
                    data: Data(entry.json.utf8), statusCode: 200, headers: ["Content-Type": "application/json"]
                )
            }
            let job = try await service.checkJobStatus(id: entry.id)
                .toDownloadJob(url: "https://example.com/\(entry.id)")
            XCTAssertEqual(job.id, entry.id)
            XCTAssertFalse(job.isActive)
            XCTAssertFalse(job.isSuccess)
            XCTAssertEqual(job.isError, entry.isError)
            XCTAssertEqual(job.message, entry.message)
        }
    }

    private func configureVerifiedClient() async throws {
        stub(condition: isHost("localhost")
                && isPath("/api/info")
                && isMethodGET()
                && hasHeaderNamed("Authorization", value: "Bearer YXBpS2V5")) { _ in
            HTTPStubsResponse(
                    fileAtPath: OHPathForFile("ServerInfoResponse.json", type(of: self))!,
                    statusCode: 200, headers: ["Content-Type": "application/json"])
        }

        _ = try await service.verifyClient(connection: ServerConnection(url: url, apiKey: apiKey))
    }

}

/// Matches only when the query has exactly these items, so a missing or extra parameter fails.
private func hasExactQuery(_ expected: [String: String]) -> HTTPStubsTestBlock {
    { request in
        guard let url = request.url,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
            return expected.isEmpty
        }
        let actual = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        return items.count == expected.count && actual == expected
    }
}

/// Matches only when the JSON body equals `expected`, ignoring key order.
private func hasJSONBody(_ expected: [String: Any]) -> HTTPStubsTestBlock {
    { request in
        guard let body = request.ohhttpStubs_httpBody,
              let actual = try? JSONSerialization.jsonObject(with: body) as? NSDictionary else {
            return false
        }
        return actual.isEqual(to: expected)
    }
}
// swiftlint:enable type_body_length file_length
