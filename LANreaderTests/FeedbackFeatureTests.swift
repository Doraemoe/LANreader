import ComposableArchitecture
import OHHTTPStubs
import OHHTTPStubsSwift
import XCTest
@testable import LANreader

@MainActor
final class FeedbackFeatureTests: LANreaderTestCase {
    private let testHost = "feedback-feature.example.test"

    func testSettingsFeedbackTappedPushesFeedbackFeature() async {
        let store = TestStore(initialState: SettingsFeature.State()) {
            SettingsFeature()
        }

        await store.send(.feedbackTapped) {
            $0.path.append(.feedback(FeedbackFeature.State()))
        }
    }

    func testUnsupportedDeviceLoadsEnvironmentAndOpensPrefilledGitHubFallback() async {
        let openedURLs = LockedURLCollector()
        let service = makeService(isSupported: false)
        let metadata = FeedbackMetadata(
            appVersion: "3.11.9",
            buildNumber: "303",
            osVersion: "macOS 15.2",
            deviceModel: "Mac15,3",
            serverVersion: nil
        )

        let store = makeStore(service: service, metadata: metadata, openedURLs: openedURLs)
        await store.send(.onAppear)
        await store.receive(.environmentLoaded(isSupported: false, metadata: metadata)) {
            $0.isAppAttestSupported = false
            $0.metadata = metadata
            $0.hasLoadedEnvironment = true
        }

        await store.send(.openGitHubFallbackTapped)
        XCTAssertEqual(openedURLs.urls.count, 1)
        let url = try? XCTUnwrap(openedURLs.urls.first)
        XCTAssertEqual(url?.host, "github.com")
        XCTAssertEqual(url?.path, "/Doraemoe/LANreader/issues/new")
        let components = url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        let query = Dictionary(
            uniqueKeysWithValues: (components?.queryItems ?? []).map { ($0.name, $0.value ?? "") }
        )
        XCTAssertNil(query["labels"])
        XCTAssertTrue(query["body"]?.contains("Mac15,3") ?? false)
    }

    func testValidationRejectsTitleAndDescriptionOutsideLengthLimits() async {
        var state = FeedbackFeature.State()
        state.isAppAttestSupported = true
        state.hasLoadedEnvironment = true
        state.title = "ab"
        state.description = "12345"
        XCTAssertFalse(state.canSubmit)

        state.title = "abc"
        state.description = "1234"
        XCTAssertFalse(state.canSubmit)

        state.description = "12345"
        XCTAssertTrue(state.canSubmit)

        state.title = String(repeating: "a", count: 121)
        XCTAssertFalse(state.canSubmit)

        state.title = "abc"
        state.description = String(repeating: "a", count: 4001)
        XCTAssertFalse(state.canSubmit)

        let store = TestStore(initialState: state) {
            FeedbackFeature()
        }
        await store.send(.submitTapped)
    }

    func testSupportedDeviceSubmitsFeedbackAndOpensSubmittedIssue() async {
        let openedURLs = LockedURLCollector()
        let service = makeService(isSupported: true, initialKeyId: "feature-key-1")
        let metadata = FeedbackMetadata(
            appVersion: "3.11.9",
            buildNumber: "303",
            osVersion: "iOS 18.2",
            deviceModel: "iPad14,3",
            serverVersion: "0.9.80"
        )

        stubChallenge("feat-ch")
        stubFeedbackSuccess(issueNumber: 321)

        var initialState = FeedbackFeature.State()
        initialState.title = "Reader page jump"
        initialState.description = "Slider jumps one page off in RTL mode."

        let store = makeStore(
            initialState: initialState,
            service: service,
            metadata: metadata,
            openedURLs: openedURLs
        )

        await store.send(.onAppear)
        await store.receive(.environmentLoaded(isSupported: true, metadata: metadata)) {
            $0.isAppAttestSupported = true
            $0.metadata = metadata
            $0.hasLoadedEnvironment = true
        }

        await store.send(.submitTapped) { $0.isSubmitting = true }
        let expectedResult = FeedbackSubmissionResult(
            issueNumber: 321,
            issueUrl: "https://github.com/Doraemoe/LANreader/issues/321"
        )
        await store.receive(.submitSucceeded(expectedResult)) {
            $0.isSubmitting = false
            $0.submittedResult = expectedResult
        }

        await store.send(.openSubmittedIssueTapped)
        XCTAssertEqual(openedURLs.urls, [URL(string: "https://github.com/Doraemoe/LANreader/issues/321")!])
    }

    func testAttestationFailureShowsFallbackAndPreservesDraftText() async throws {
        let openedURLs = LockedURLCollector()
        let service = makeService(isSupported: true)
        let metadata = FeedbackMetadata(appVersion: "3.11.9", buildNumber: "303")

        stubChallenge("sideload-ch")
        stubAttestFailure()

        var initialState = FeedbackFeature.State()
        initialState.category = .feature
        initialState.title = "Custom theme"
        initialState.description = "Support sepia background in reader."

        let store = makeStore(
            initialState: initialState,
            service: service,
            metadata: metadata,
            openedURLs: openedURLs
        )

        await store.send(.onAppear)
        await store.receive(.environmentLoaded(isSupported: true, metadata: metadata)) {
            $0.isAppAttestSupported = true
            $0.metadata = metadata
            $0.hasLoadedEnvironment = true
        }

        await store.send(.submitTapped) { $0.isSubmitting = true }
        await store.receive(.submitFailed(FeedbackError.attestationUnavailable.localizedMessage)) {
            $0.isSubmitting = false
            $0.errorMessage = FeedbackError.attestationUnavailable.localizedMessage
            $0.title = "Custom theme"
            $0.description = "Support sepia background in reader."
        }

        await store.send(.openGitHubFallbackTapped)
        let opened = try XCTUnwrap(openedURLs.urls.first)
        let components = try XCTUnwrap(URLComponents(url: opened, resolvingAgainstBaseURL: false))
        let query = Dictionary(
            uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") }
        )
        XCTAssertEqual(query["title"], "[Feature] Custom theme")
        XCTAssertTrue(query["body"]?.contains("Support sepia background in reader.") ?? false)
    }

    private func makeService(isSupported: Bool, initialKeyId: String? = nil) -> FeedbackService {
        FeedbackService(
            baseURL: URL(string: "https://\(testHost)")!,
            appAttest: FeatureMockAppAttestClient(isSupported: isSupported),
            keyStore: FeatureKeyStore(initialKeyId: initialKeyId)
        )
    }

    private func makeStore(
        initialState: FeedbackFeature.State = FeedbackFeature.State(),
        service: FeedbackService,
        metadata: FeedbackMetadata,
        openedURLs: LockedURLCollector
    ) -> TestStoreOf<FeedbackFeature> {
        let store = TestStore(initialState: initialState) {
            FeedbackFeature()
        } withDependencies: {
            $0.feedbackService = service
            $0.feedbackEnvironment = FeedbackEnvironmentClient { _ in metadata }
            $0.openURL = OpenUREffectStub(collector: openedURLs).openURL
        }
        store.timeout = .seconds(5)
        return store
    }

    private func stubChallenge(_ challenge: String) {
        stub(condition: isHost(testHost) && isPath("/v1/challenge")) { @Sendable _ in
            HTTPStubsResponse(
                data: Data("{\"challenge\":\"\(challenge)\",\"expiresInSeconds\":180}".utf8),
                statusCode: 200,
                headers: ["Content-Type": "application/json"]
            )
        }
    }

    private func stubFeedbackSuccess(issueNumber: Int) {
        stub(condition: isHost(testHost) && isPath("/v1/feedback")) { @Sendable _ in
            let url = "https://github.com/Doraemoe/LANreader/issues/\(issueNumber)"
            return HTTPStubsResponse(
                data: Data("{\"issueNumber\":\(issueNumber),\"issueUrl\":\"\(url)\"}".utf8),
                statusCode: 201,
                headers: ["Content-Type": "application/json"]
            )
        }
    }

    private func stubAttestFailure() {
        stub(condition: isHost(testHost) && isPath("/v1/attest")) { @Sendable _ in
            HTTPStubsResponse(
                data: Data("{\"error\":\"attestation_failed\"}".utf8),
                statusCode: 403,
                headers: ["Content-Type": "application/json"]
            )
        }
    }
}

private final class FeatureMockAppAttestClient: AppAttestClient, @unchecked Sendable {
    let isSupported: Bool

    init(isSupported: Bool) {
        self.isSupported = isSupported
    }

    func generateKey() async throws -> String {
        "mock-key"
    }

    func attestKey(_ keyId: String, clientDataHash: Data) async throws -> Data {
        Data("mock-attestation".utf8)
    }

    func generateAssertion(_ keyId: String, clientDataHash: Data) async throws -> Data {
        Data("mock-assertion".utf8)
    }
}

private final class FeatureKeyStore: FeedbackKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storedKeyId: String?

    init(initialKeyId: String? = nil) {
        self.storedKeyId = initialKeyId
    }

    func loadKeyId() -> String? {
        lock.withLock { storedKeyId }
    }

    func saveKeyId(_ keyId: String) {
        lock.withLock { storedKeyId = keyId }
    }

    func deleteKeyId() {
        lock.withLock { storedKeyId = nil }
    }
}

private final class LockedURLCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [URL] = []

    var urls: [URL] {
        lock.withLock { recorded }
    }

    func append(_ url: URL) {
        lock.withLock { recorded.append(url) }
    }
}

private struct OpenUREffectStub {
    let collector: LockedURLCollector

    var openURL: OpenURLEffect {
        OpenURLEffect { url in
            collector.append(url)
            return true
        }
    }
}
