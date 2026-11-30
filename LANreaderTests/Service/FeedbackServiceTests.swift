import CryptoKit
import DeviceCheck
import OHHTTPStubs
import OHHTTPStubsSwift
import XCTest
@testable import LANreader

final class FeedbackServiceTests: LANreaderTestCase {
    private let host = "feedback.example.test"
    private let baseURL = URL(string: "https://feedback.example.test")!

    func testFirstSubmissionAttestsKeyHashesExactRawBodyAndSubmitsIssue() async throws {
        let appAttest = MockAppAttestClient(
            isSupported: true,
            generatedKeys: ["generated-key-1"],
            attestationData: Data("attestation-blob".utf8),
            assertionData: Data("assertion-blob".utf8)
        )
        let keyStore = InMemoryFeedbackKeyStore()
        let service = FeedbackService(baseURL: baseURL, appAttest: appAttest, keyStore: keyStore)
        let tracker = StubCallTracker()

        stubChallengeByPurpose(tracker: tracker)
        stubAttestSuccess(keyId: "generated-key-1", tracker: tracker)
        stubFeedbackSuccess(issueNumber: 77, tracker: tracker)

        let draft = FeedbackDraft(
            category: .bug,
            title: "  Double page stalls  ",
            description: "  Swiping fast in RTL mode stalls rendering.  ",
            metadata: FeedbackMetadata(
                appVersion: "3.11.9",
                buildNumber: "303",
                osVersion: "iOS 18.2",
                deviceModel: "iPad14,3",
                serverVersion: "0.9.80",
                locale: "zh_Hans"
            )
        )

        let result = try await service.submit(draft)
        XCTAssertEqual(
            result,
            FeedbackSubmissionResult(
                issueNumber: 77,
                issueUrl: "https://github.com/Doraemoe/LANreader/issues/77"
            )
        )
        XCTAssertEqual(keyStore.loadKeyId(), "generated-key-1")
        XCTAssertEqual(tracker.challengePurposes, ["attest", "feedback"])
        try verifyFirstSubmissionPayloads(appAttest: appAttest, tracker: tracker)
    }

    private func verifyFirstSubmissionPayloads(
        appAttest: MockAppAttestClient,
        tracker: StubCallTracker
    ) throws {
        let expectedAttestHash = Data(SHA256.hash(data: Data("attest-challenge-1".utf8)))
        XCTAssertEqual(appAttest.attestClientDataHashes, [expectedAttestHash])

        let attestJSON = try XCTUnwrap(
            tracker.attestBodies.first
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] }
        )
        XCTAssertEqual(attestJSON["keyId"], "generated-key-1")
        XCTAssertEqual(attestJSON["challenge"], "attest-challenge-1")
        XCTAssertEqual(attestJSON["attestation"], Data("attestation-blob".utf8).base64EncodedString())

        let capturedFeedback = try XCTUnwrap(tracker.feedbackRequests.first)
        XCTAssertEqual(capturedFeedback.keyId, "generated-key-1")
        XCTAssertEqual(capturedFeedback.assertion, Data("assertion-blob".utf8).base64EncodedString())

        let rawSentBody = try XCTUnwrap(capturedFeedback.body)
        XCTAssertEqual(appAttest.assertionClientDataHashes, [Data(SHA256.hash(data: rawSentBody))])

        let sentJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: rawSentBody) as? [String: Any])
        XCTAssertEqual(sentJSON["challenge"] as? String, "feedback-challenge-1")
        XCTAssertEqual(sentJSON["category"] as? String, "bug")
        XCTAssertEqual(sentJSON["title"] as? String, "Double page stalls")
        XCTAssertEqual(sentJSON["description"] as? String, "Swiping fast in RTL mode stalls rendering.")
    }

    func testSecondSubmissionReusesStoredKeyWithoutReattesting() async throws {
        let appAttest = MockAppAttestClient(
            isSupported: true,
            generatedKeys: [],
            attestationData: Data(),
            assertionData: Data("assertion-2".utf8)
        )
        let keyStore = InMemoryFeedbackKeyStore(initialKeyId: "existing-key-1")
        let service = FeedbackService(baseURL: baseURL, appAttest: appAttest, keyStore: keyStore)
        let tracker = StubCallTracker()

        stubChallengeByPurpose(tracker: tracker)
        stubFeedbackSuccess(issueNumber: 88, tracker: tracker)

        let result = try await service.submit(makeSampleDraft())
        XCTAssertEqual(result.issueNumber, 88)
        XCTAssertEqual(tracker.challengePurposes, ["feedback"])
        XCTAssertEqual(appAttest.generateKeyCallCount, 0)
        XCTAssertEqual(tracker.feedbackRequests.first?.keyId, "existing-key-1")
    }

    func testUnknownKey401ResetsKeyAndRetriesOnce() async throws {
        let appAttest = MockAppAttestClient(
            isSupported: true,
            generatedKeys: ["fresh-key-2"],
            attestationData: Data("attest-2".utf8),
            assertionData: Data("assert-2".utf8)
        )
        let keyStore = InMemoryFeedbackKeyStore(initialKeyId: "stale-key-1")
        let service = FeedbackService(baseURL: baseURL, appAttest: appAttest, keyStore: keyStore)

        stubStaticChallenge("ch-retry")
        stubAttestSuccess(keyId: "fresh-key-2")
        stub(condition: isHost(host) && isPath("/v1/feedback")) { @Sendable request in
            if request.value(forHTTPHeaderField: "X-App-Attest-Key-Id") == "stale-key-1" {
                return Self.jsonResponse("{\"error\":\"unknown_key\"}", statusCode: 401)
            }
            return Self.issueResponse(number: 90)
        }

        let result = try await service.submit(makeSampleDraft())
        XCTAssertEqual(result.issueNumber, 90)
        XCTAssertEqual(keyStore.loadKeyId(), "fresh-key-2")
    }

    func testRepeatedUnknownKey401StopsAfterSingleRetry() async {
        let appAttest = MockAppAttestClient(
            isSupported: true,
            generatedKeys: ["key-a", "key-b"],
            attestationData: Data("att".utf8),
            assertionData: Data("asr".utf8)
        )
        let service = FeedbackService(
            baseURL: baseURL,
            appAttest: appAttest,
            keyStore: InMemoryFeedbackKeyStore(initialKeyId: "key-0")
        )

        stubStaticChallenge("ch-401")
        stubAttestSuccess(keyId: "key-a")
        stub(condition: isHost(host) && isPath("/v1/feedback")) { @Sendable _ in
            Self.jsonResponse("{\"error\":\"unknown_key\"}", statusCode: 401)
        }

        await assertThrowsFeedbackError(.attestationUnavailable) {
            try await service.submit(makeSampleDraft())
        }
        XCTAssertEqual(appAttest.generateKeyCallCount, 1)
    }

    func testInvalidKeyErrorFromAssertionResetsKeyAndRetriesOnce() async throws {
        let appAttest = MockAppAttestClient(
            isSupported: true,
            generatedKeys: ["recreated-key"],
            attestationData: Data("attest-recreated".utf8),
            assertionData: Data("assertion-recreated".utf8),
            assertionErrorsByKeyId: ["corrupt-key": DCError(.invalidKey)]
        )
        let keyStore = InMemoryFeedbackKeyStore(initialKeyId: "corrupt-key")
        let service = FeedbackService(baseURL: baseURL, appAttest: appAttest, keyStore: keyStore)

        stubStaticChallenge("ch-dc")
        stubAttestSuccess(keyId: "recreated-key")
        stub(condition: isHost(host) && isPath("/v1/feedback")) { @Sendable request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-App-Attest-Key-Id"), "recreated-key")
            return Self.issueResponse(number: 91)
        }

        let result = try await service.submit(makeSampleDraft())
        XCTAssertEqual(result.issueNumber, 91)
        XCTAssertEqual(keyStore.loadKeyId(), "recreated-key")
    }

    func testErrorMappingForUnsupportedDevices() async {
        let unsupportedService = FeedbackService(
            baseURL: baseURL,
            appAttest: MockAppAttestClient(isSupported: false),
            keyStore: InMemoryFeedbackKeyStore()
        )
        await assertThrowsFeedbackError(.unsupported) {
            try await unsupportedService.submit(makeSampleDraft())
        }

        let featureUnsupportedService = FeedbackService(
            baseURL: baseURL,
            appAttest: MockAppAttestClient(isSupported: true, generateKeyError: DCError(.featureUnsupported)),
            keyStore: InMemoryFeedbackKeyStore()
        )
        await assertThrowsFeedbackError(.unsupported) {
            try await featureUnsupportedService.submit(makeSampleDraft())
        }
    }

    func testErrorMappingForServerStatusCodes() async {
        let service = FeedbackService(
            baseURL: baseURL,
            appAttest: MockAppAttestClient(isSupported: true, assertionData: Data("asr".utf8)),
            keyStore: InMemoryFeedbackKeyStore(initialKeyId: "key-errors")
        )
        stubStaticChallenge("ch-err")

        let cases = [
            ErrorStatusCase(
                statusCode: 403,
                body: "{\"error\":\"assertion_failed\"}",
                expected: .attestationUnavailable
            ),
            ErrorStatusCase(
                statusCode: 429,
                body: "{\"error\":\"daily_limit_exceeded\"}",
                expected: .dailyLimitExceeded
            ),
            ErrorStatusCase(
                statusCode: 429,
                body: "{\"error\":\"rate_limit_exceeded\"}",
                expected: .rateLimited
            ),
            ErrorStatusCase(
                statusCode: 503,
                body: "{\"error\":\"service_not_configured\"}",
                expected: .serverUnavailable
            ),
            ErrorStatusCase(
                statusCode: 502,
                body: "{\"error\":\"github_error\"}",
                expected: .serverUnavailable
            )
        ]

        for errorCase in cases {
            stub(condition: isHost(host) && isPath("/v1/feedback")) { @Sendable _ in
                Self.jsonResponse(errorCase.body, statusCode: errorCase.statusCode)
            }
            await assertThrowsFeedbackError(errorCase.expected) {
                try await service.submit(makeSampleDraft())
            }
        }
    }

    func testGitHubFallbackURLPreservesDraftAndEnvironment() throws {
        let metadata = FeedbackMetadata(
            appVersion: "3.11.9",
            buildNumber: "303",
            osVersion: "iOS 18.2",
            deviceModel: "iPad14,3",
            serverVersion: "0.9.80",
            locale: "zh_Hans"
        )
        let url = FeedbackEnvironment.makeGitHubIssueURL(
            category: .feature,
            title: "Add chapter bookmarks",
            description: "Allow bookmarking chapters locally.",
            metadata: metadata
        )
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.host, "github.com")
        XCTAssertEqual(components.path, "/Doraemoe/LANreader/issues/new")
        let items = Dictionary(
            uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") }
        )
        XCTAssertEqual(items["labels"], "enhancement")
        XCTAssertEqual(items["title"], "[Feature] Add chapter bookmarks")
        let body = try XCTUnwrap(items["body"])
        XCTAssertTrue(body.contains("Allow bookmarking chapters locally."))
        XCTAssertTrue(body.contains("3.11.9 (303)"))
        XCTAssertTrue(body.contains("LANraragi Server: 0.9.80"))

        let uncategorizedURL = FeedbackEnvironment.makeGitHubIssueURL(
            category: nil,
            title: "Plain title",
            description: "",
            metadata: metadata
        )
        let uncategorizedComponents = try XCTUnwrap(
            URLComponents(url: uncategorizedURL, resolvingAgainstBaseURL: false)
        )
        let uncategorizedItems = Dictionary(
            uniqueKeysWithValues: (uncategorizedComponents.queryItems ?? []).map { ($0.name, $0.value ?? "") }
        )
        XCTAssertNil(uncategorizedItems["labels"])
        XCTAssertEqual(uncategorizedItems["title"], "Plain title")
        XCTAssertTrue(uncategorizedItems["body"]?.contains("3.11.9 (303)") ?? false)
    }

    func testGitHubFallbackURLCapsLengthForLongCJKDescriptionAndPreservesEnvironment() throws {
        let metadata = FeedbackMetadata(
            appVersion: "3.11.9",
            buildNumber: "305",
            osVersion: "iOS 18.2",
            deviceModel: "iPad14,3",
            serverVersion: "0.9.82",
            locale: "zh_Hans"
        )
        let longDescription = String(repeating: "测", count: 4000)
        let url = FeedbackEnvironment.makeGitHubIssueURL(
            category: .bug,
            title: "Long report",
            description: longDescription,
            metadata: metadata
        )

        XCTAssertLessThanOrEqual(url.absoluteString.utf8.count, FeedbackEnvironment.maxGitHubIssueURLLength)
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let items = Dictionary(
            uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") }
        )
        XCTAssertEqual(items["labels"], "bug")
        XCTAssertEqual(items["title"], "[Bug] Long report")
        let body = try XCTUnwrap(items["body"])
        XCTAssertLessThan(body.count, longDescription.count)
        let ellipsisRange = try XCTUnwrap(body.range(of: "..."))
        let envRange = try XCTUnwrap(body.range(of: "### Environment"))
        XCTAssertLessThan(ellipsisRange.upperBound, envRange.lowerBound)
        XCTAssertTrue(body.contains("3.11.9 (305)"))
        XCTAssertTrue(body.contains("LANraragi Server: 0.9.82"))
    }

    func testGitHubFallbackURLCapsLengthForOverlongTitleAndPreservesEnvironment() throws {
        let metadata = FeedbackMetadata(
            appVersion: "3.11.9",
            buildNumber: "305",
            osVersion: "iOS 18.2",
            deviceModel: "iPad14,3",
            serverVersion: "0.9.82",
            locale: "ja_JP"
        )
        let longTitle = String(repeating: "あ", count: 2000)
        let shortDescURL = FeedbackEnvironment.makeGitHubIssueURL(
            category: .feature,
            title: longTitle,
            description: "Extra context",
            metadata: metadata
        )

        XCTAssertLessThanOrEqual(shortDescURL.absoluteString.utf8.count, FeedbackEnvironment.maxGitHubIssueURLLength)
        let shortItems = try queryItems(from: shortDescURL)
        let title = try XCTUnwrap(shortItems["title"])
        XCTAssertLessThanOrEqual(title.count, FeedbackEnvironment.maxGitHubIssueTitleLength)
        XCTAssertTrue(title.hasPrefix("[Feature] "))
        XCTAssertTrue(title.hasSuffix("..."))
        let body = try XCTUnwrap(shortItems["body"])
        XCTAssertTrue(body.contains("Extra context"))
        XCTAssertTrue(body.contains("### Environment"))
        XCTAssertTrue(body.contains("3.11.9 (305)"))

        let longDescURL = FeedbackEnvironment.makeGitHubIssueURL(
            category: .feature,
            title: longTitle,
            description: String(repeating: "测", count: 4000),
            metadata: metadata
        )
        XCTAssertLessThanOrEqual(longDescURL.absoluteString.utf8.count, FeedbackEnvironment.maxGitHubIssueURLLength)
        let longItems = try queryItems(from: longDescURL)
        XCTAssertLessThanOrEqual(try XCTUnwrap(longItems["title"]).count, FeedbackEnvironment.maxGitHubIssueTitleLength)
        let longBody = try XCTUnwrap(longItems["body"])
        let ellipsisRange = try XCTUnwrap(longBody.range(of: "..."))
        let envRange = try XCTUnwrap(longBody.range(of: "### Environment"))
        XCTAssertLessThan(ellipsisRange.upperBound, envRange.lowerBound)
    }

    private func queryItems(from url: URL) throws -> [String: String] {
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        return Dictionary(
            uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") }
        )
    }

    func testLANraragiServiceVerifyClientStoresServerVersion() async throws {
        stub(
            condition: isHost("localhost")
                && isPath("/api/info")
                && isMethodGET()
        ) { @Sendable _ in
            HTTPStubsResponse(
                fileAtPath: OHPathForFile("ServerInfoResponse.json", FeedbackServiceTests.self)!,
                statusCode: 200,
                headers: ["Content-Type": "application/json"]
            )
        }

        let info = try await LANraragiService.shared.verifyClient(url: "https://localhost", apiKey: "apiKey")
        let storedVersion = await LANraragiService.shared.serverVersion
        XCTAssertEqual(storedVersion, info.version)
    }

    private func stubChallengeByPurpose(tracker: StubCallTracker) {
        stub(condition: isHost(host) && isPath("/v1/challenge") && isMethodPOST()) { @Sendable request in
            let body = request.ohhttpStubs_httpBody
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] }
            let purpose = body?["purpose"] ?? ""
            tracker.recordChallengePurpose(purpose)
            let challenge = purpose == "attest" ? "attest-challenge-1" : "feedback-challenge-1"
            return Self.jsonResponse("{\"challenge\":\"\(challenge)\",\"expiresInSeconds\":180}", statusCode: 200)
        }
    }

    private func stubStaticChallenge(_ challenge: String) {
        stub(condition: isHost(host) && isPath("/v1/challenge")) { @Sendable _ in
            Self.jsonResponse("{\"challenge\":\"\(challenge)\",\"expiresInSeconds\":180}", statusCode: 200)
        }
    }

    private func stubAttestSuccess(keyId: String, tracker: StubCallTracker? = nil) {
        stub(condition: isHost(host) && isPath("/v1/attest") && isMethodPOST()) { @Sendable request in
            tracker?.recordAttestBody(request.ohhttpStubs_httpBody)
            return Self.jsonResponse("{\"status\":\"attested\",\"keyId\":\"\(keyId)\"}", statusCode: 200)
        }
    }

    private func stubFeedbackSuccess(issueNumber: Int, tracker: StubCallTracker) {
        stub(condition: isHost(host) && isPath("/v1/feedback") && isMethodPOST()) { @Sendable request in
            tracker.recordFeedbackRequest(
                keyId: request.value(forHTTPHeaderField: "X-App-Attest-Key-Id"),
                assertion: request.value(forHTTPHeaderField: "X-App-Attest-Assertion"),
                body: request.ohhttpStubs_httpBody
            )
            return Self.issueResponse(number: issueNumber)
        }
    }

    private static func issueResponse(number: Int) -> HTTPStubsResponse {
        let url = "https://github.com/Doraemoe/LANreader/issues/\(number)"
        return jsonResponse("{\"issueNumber\":\(number),\"issueUrl\":\"\(url)\"}", statusCode: 201)
    }

    private static func jsonResponse(_ json: String, statusCode: Int32) -> HTTPStubsResponse {
        HTTPStubsResponse(
            data: Data(json.utf8),
            statusCode: statusCode,
            headers: ["Content-Type": "application/json"]
        )
    }

    private func makeSampleDraft() -> FeedbackDraft {
        FeedbackDraft(
            category: .bug,
            title: "Sample issue title",
            description: "Detailed steps to reproduce the issue.",
            metadata: FeedbackMetadata(appVersion: "3.11.9", buildNumber: "303")
        )
    }

    private func assertThrowsFeedbackError(
        _ expected: FeedbackError,
        file: StaticString = #filePath,
        line: UInt = #line,
        operation: () async throws -> FeedbackSubmissionResult
    ) async {
        do {
            _ = try await operation()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch let error as FeedbackError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("Unexpected error \(error)", file: file, line: line)
        }
    }
}

private struct ErrorStatusCase {
    let statusCode: Int32
    let body: String
    let expected: FeedbackError
}

final class MockAppAttestClient: AppAttestClient, @unchecked Sendable {
    private let lock = NSLock()
    let isSupported: Bool
    private var generatedKeys: [String]
    private let attestationData: Data
    private let assertionData: Data
    private let generateKeyError: Error?
    private let assertionErrorsByKeyId: [String: Error]
    private(set) var generateKeyCallCount = 0
    private(set) var attestClientDataHashes: [Data] = []
    private(set) var assertionClientDataHashes: [Data] = []

    init(
        isSupported: Bool,
        generatedKeys: [String] = [],
        attestationData: Data = Data(),
        assertionData: Data = Data(),
        generateKeyError: Error? = nil,
        assertionErrorsByKeyId: [String: Error] = [:]
    ) {
        self.isSupported = isSupported
        self.generatedKeys = generatedKeys
        self.attestationData = attestationData
        self.assertionData = assertionData
        self.generateKeyError = generateKeyError
        self.assertionErrorsByKeyId = assertionErrorsByKeyId
    }

    func generateKey() async throws -> String {
        try lock.withLock {
            generateKeyCallCount += 1
            if let generateKeyError {
                throw generateKeyError
            }
            return generatedKeys.removeFirst()
        }
    }

    func attestKey(_ keyId: String, clientDataHash: Data) async throws -> Data {
        lock.withLock {
            attestClientDataHashes.append(clientDataHash)
            return attestationData
        }
    }

    func generateAssertion(_ keyId: String, clientDataHash: Data) async throws -> Data {
        try lock.withLock {
            if let error = assertionErrorsByKeyId[keyId] {
                throw error
            }
            assertionClientDataHashes.append(clientDataHash)
            return assertionData
        }
    }
}

final class InMemoryFeedbackKeyStore: FeedbackKeyStore, @unchecked Sendable {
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

private final class StubCallTracker: @unchecked Sendable {
    struct CapturedFeedbackRequest {
        let keyId: String?
        let assertion: String?
        let body: Data?
    }

    private let lock = NSLock()
    private var purposes: [String] = []
    private var attestRequests: [Data] = []
    private var feedbacks: [CapturedFeedbackRequest] = []

    var challengePurposes: [String] {
        lock.withLock { purposes }
    }

    var attestBodies: [Data] {
        lock.withLock { attestRequests }
    }

    var feedbackRequests: [CapturedFeedbackRequest] {
        lock.withLock { feedbacks }
    }

    func recordChallengePurpose(_ purpose: String) {
        lock.withLock { purposes.append(purpose) }
    }

    func recordAttestBody(_ body: Data?) {
        guard let body else { return }
        lock.withLock { attestRequests.append(body) }
    }

    func recordFeedbackRequest(keyId: String?, assertion: String?, body: Data?) {
        lock.withLock {
            feedbacks.append(CapturedFeedbackRequest(keyId: keyId, assertion: assertion, body: body))
        }
    }
}
