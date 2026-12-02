import XCTest
import Alamofire
import ComposableArchitecture
import OHHTTPStubs
import OHHTTPStubsSwift
@testable import LANreader

@MainActor
final class LANraragiConfigFeatureTests: LANreaderTestCase {

    func testInsecureConnectionAlertExplainsTheFailureAndEndsVerifying() async {
        stub(condition: isHost("100.64.0.1") && isPath("/api/info")) { @Sendable _ in
            HTTPStubsResponse(error: URLError(.appTransportSecurityRequiresSecureConnection))
        }
        var state = LANraragiConfigFeature.State()
        state.formUrl = "http://100.64.0.1:3000"
        state.formKey = "apiKey"

        let store = TestStore(initialState: state) {
            LANraragiConfigFeature()
        }
        store.timeout = .seconds(5)

        await store.send(.verifyServer) {
            $0.isVerifying = true
        }
        await store.receive(.showInsecureConnectionAlert) {
            $0.isVerifying = false
            $0.alert = AlertState {
                TextState("lanraragi.config.error.insecure.title")
            } message: {
                TextState("lanraragi.config.error.insecure.message")
            }
        }
    }

    // iOS rejects a plain HTTP Tailscale address before any connection is attempted, so this
    // exercises the real error the reducer branches on without contacting a server.
    func testRecognisesTheRealAppTransportSecurityRejection() async {
        allowRequestsWithoutStubs()
        do {
            _ = try await LANraragiService.shared.verifyClient(
                url: "http://100.64.0.1:3000",
                apiKey: "apiKey"
            )
            XCTFail("expected App Transport Security to reject a plain HTTP Tailscale address")
        } catch {
            XCTAssertTrue(
                LANraragiConfigFeature.isInsecureConnectionFailure(error),
                "the real rejection must be recognised, got \(error)"
            )
        }
    }

    func testTreatsOtherConnectionFailuresAsOrdinaryErrors() {
        let unreachable = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost)

        XCTAssertFalse(LANraragiConfigFeature.isInsecureConnectionFailure(unreachable))
        XCTAssertFalse(
            LANraragiConfigFeature.isInsecureConnectionFailure(
                AFError.sessionTaskFailed(error: unreachable)
            )
        )
    }

    func testVerifyServerEnablesServerProgressWhenAuthProgressHasApiKey() async {
        stubInfoResponse(
            serverTracksProgress: false,
            authenticatedProgress: true,
            hasPassword: true
        )
        var state = LANraragiConfigFeature.State()
        state.formUrl = "https://localhost"
        state.formKey = "secret"
        let dismissed = expectation(description: "dismissed")

        let store = TestStore(initialState: state) {
            LANraragiConfigFeature()
        } withDependencies: {
            $0.dismiss = DismissEffect { dismissed.fulfill() }
        }
        store.timeout = .seconds(5)

        await store.send(.verifyServer) {
            $0.isVerifying = true
        }
        await store.receive(.setServerProgress(true)) {
            $0.$serverProgress.withLock { $0 = true }
        }
        await store.receive(.setLanraragiApiKey("secret")) {
            $0.$apiKey.withLock { $0 = "secret" }
        }
        await store.receive(.setLanraragiUrl("https://localhost")) {
            $0.$url.withLock { $0 = "https://localhost" }
        }
        await store.receive(.saveComplate) {
            $0.isVerifying = false
        }
        await fulfillment(of: [dismissed], timeout: 5)
    }

    func testVerifyServerDisablesServerProgressWhenAuthProgressLacksApiKey() async {
        stubInfoResponse(
            serverTracksProgress: true,
            authenticatedProgress: true,
            hasPassword: true
        )
        var state = LANraragiConfigFeature.State()
        state.formUrl = "https://localhost"
        state.formKey = ""
        state.$serverProgress.withLock { $0 = true }
        let dismissed = expectation(description: "dismissed")

        let store = TestStore(initialState: state) {
            LANraragiConfigFeature()
        } withDependencies: {
            $0.dismiss = DismissEffect { dismissed.fulfill() }
        }
        store.timeout = .seconds(5)

        await store.send(.verifyServer) {
            $0.isVerifying = true
        }
        await store.receive(.setServerProgress(false)) {
            $0.$serverProgress.withLock { $0 = false }
        }
        await store.receive(.setLanraragiApiKey(""))
        await store.receive(.setLanraragiUrl("https://localhost")) {
            $0.$url.withLock { $0 = "https://localhost" }
        }
        await store.receive(.saveComplate) {
            $0.isVerifying = false
        }
        await fulfillment(of: [dismissed], timeout: 5)
    }

    func testVerifyServerEnablesServerProgressWhenAuthProgressServerHasNoPassword() async {
        stubInfoResponse(
            serverTracksProgress: false,
            authenticatedProgress: true,
            hasPassword: false
        )
        var state = LANraragiConfigFeature.State()
        state.formUrl = "https://localhost"
        state.formKey = ""
        let dismissed = expectation(description: "dismissed")

        let store = TestStore(initialState: state) {
            LANraragiConfigFeature()
        } withDependencies: {
            $0.dismiss = DismissEffect { dismissed.fulfill() }
        }
        store.timeout = .seconds(5)

        await store.send(.verifyServer) {
            $0.isVerifying = true
        }
        await store.receive(.setServerProgress(true)) {
            $0.$serverProgress.withLock { $0 = true }
        }
        await store.receive(.setLanraragiApiKey(""))
        await store.receive(.setLanraragiUrl("https://localhost")) {
            $0.$url.withLock { $0 = "https://localhost" }
        }
        await store.receive(.saveComplate) {
            $0.isVerifying = false
        }
        await fulfillment(of: [dismissed], timeout: 5)
    }

    private func stubInfoResponse(
        serverTracksProgress: Bool,
        authenticatedProgress: Bool,
        hasPassword: Bool
    ) {
        let body = Data("""
        {
          "archives_per_page": 100,
          "authenticated_progress": \(authenticatedProgress),
          "debug_mode": false,
          "has_password": \(hasPassword),
          "motd": "",
          "name": "LANraragi",
          "nofun_mode": false,
          "server_tracks_progress": \(serverTracksProgress),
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
}
