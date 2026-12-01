import CryptoKit
import Dependencies
import DeviceCheck
import Foundation
import Logging
import UIKit

public enum FeedbackCategory: String, CaseIterable, Identifiable, Equatable, Sendable, Codable {
    case bug
    case feature

    public var id: Self { self }
}

public struct FeedbackMetadata: Equatable, Sendable, Codable {
    public var appVersion: String?
    public var buildNumber: String?
    public var osVersion: String?
    public var deviceModel: String?
    public var serverVersion: String?

    public init(
        appVersion: String? = nil,
        buildNumber: String? = nil,
        osVersion: String? = nil,
        deviceModel: String? = nil,
        serverVersion: String? = nil
    ) {
        self.appVersion = appVersion
        self.buildNumber = buildNumber
        self.osVersion = osVersion
        self.deviceModel = deviceModel
        self.serverVersion = serverVersion
    }
}

public struct FeedbackDraft: Equatable, Sendable {
    public var category: FeedbackCategory
    public var title: String
    public var description: String
    public var metadata: FeedbackMetadata

    public init(
        category: FeedbackCategory,
        title: String,
        description: String,
        metadata: FeedbackMetadata
    ) {
        self.category = category
        self.title = title
        self.description = description
        self.metadata = metadata
    }
}

public struct FeedbackSubmissionResult: Equatable, Sendable, Codable {
    public let issueNumber: Int
    public let issueUrl: String

    public init(issueNumber: Int, issueUrl: String) {
        self.issueNumber = issueNumber
        self.issueUrl = issueUrl
    }
}

public enum FeedbackError: Error, Equatable, Sendable {
    case unsupported
    case attestationUnavailable
    case invalidRequest(String?)
    case dailyLimitExceeded
    case rateLimited
    case serverUnavailable
    case networkError(String)

    public var localizedMessage: String {
        switch self {
        case .unsupported:
            return String(localized: "feedback.error.unsupported")
        case .attestationUnavailable:
            return String(localized: "feedback.error.attestationUnavailable")
        case let .invalidRequest(detail):
            if let detail, !detail.isEmpty {
                return detail
            }
            return String(localized: "feedback.error.invalidRequest")
        case .dailyLimitExceeded:
            return String(localized: "feedback.error.dailyLimit")
        case .rateLimited:
            return String(localized: "feedback.error.rateLimited")
        case .serverUnavailable:
            return String(localized: "feedback.error.serverUnavailable")
        case let .networkError(detail):
            return String(
                localized: "feedback.error.network \(detail)"
            )
        }
    }
}

protocol AppAttestClient: Sendable {
    var isSupported: Bool { get }
    func generateKey() async throws -> String
    func attestKey(_ keyId: String, clientDataHash: Data) async throws -> Data
    func generateAssertion(_ keyId: String, clientDataHash: Data) async throws -> Data
}

struct LiveAppAttestClient: AppAttestClient {
    var isSupported: Bool {
        DCAppAttestService.shared.isSupported
    }

    func generateKey() async throws -> String {
        try await DCAppAttestService.shared.generateKey()
    }

    func attestKey(_ keyId: String, clientDataHash: Data) async throws -> Data {
        try await DCAppAttestService.shared.attestKey(keyId, clientDataHash: clientDataHash)
    }

    func generateAssertion(_ keyId: String, clientDataHash: Data) async throws -> Data {
        try await DCAppAttestService.shared.generateAssertion(keyId, clientDataHash: clientDataHash)
    }
}

protocol FeedbackKeyStore: Sendable {
    func loadKeyId() -> String?
    func saveKeyId(_ keyId: String)
    func deleteKeyId()
}

// The key ID is not secret. UserDefaults is cleared on reinstall, like the App Attest key itself.
struct UserDefaultsFeedbackKeyStore: FeedbackKeyStore {
    private let defaultsKey = "feedbackAppAttestKeyId"

    func loadKeyId() -> String? {
        UserDefaults.standard.string(forKey: defaultsKey)
    }

    func saveKeyId(_ keyId: String) {
        UserDefaults.standard.set(keyId, forKey: defaultsKey)
    }

    func deleteKeyId() {
        UserDefaults.standard.removeObject(forKey: defaultsKey)
    }
}

public enum FeedbackEnvironment {
    private static let repositoryIssuesURL = "https://github.com/Doraemoe/LANreader/issues/new"
    static let maxGitHubIssueURLLength = 6_000
    // Short enough that a fully percent-encoded CJK title still leaves room for the body.
    static let maxGitHubIssueTitleLength = 120

    @MainActor
    public static func current(serverVersion: String?) -> FeedbackMetadata {
        let info = Bundle.main.infoDictionary
        let appVersion = info?["CFBundleShortVersionString"] as? String
        let buildNumber = info?["CFBundleVersion"] as? String
        let device = UIDevice.current
        let osVersion = "\(device.systemName) \(device.systemVersion)"

        var systemInfo = utsname()
        uname(&systemInfo)
        let machine = withUnsafePointer(to: &systemInfo.machine) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: 1) { cStr in
                String(cString: cStr)
            }
        }

        return FeedbackMetadata(
            appVersion: appVersion,
            buildNumber: buildNumber,
            osVersion: osVersion,
            deviceModel: machine.isEmpty ? device.model : machine,
            serverVersion: serverVersion
        )
    }

    public static func makeGitHubIssueURL(
        category: FeedbackCategory?,
        title: String,
        description: String,
        metadata: FeedbackMetadata
    ) -> URL {
        var title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.count > maxGitHubIssueTitleLength {
            title = String(title.prefix(maxGitHubIssueTitleLength)) + "..."
        }
        if !title.isEmpty, let category {
            title = "\(category == .bug ? "[Bug]" : "[Feature]") \(title)"
        }
        let description = description.trimmingCharacters(in: .whitespacesAndNewlines)
        let environmentLines = formattedEnvironmentLines(from: metadata)
        let environment = environmentLines.isEmpty
            ? ""
            : (["### Environment"] + environmentLines).joined(separator: "\n")

        func build(_ description: String) -> URL {
            let body = [description, environment].filter { !$0.isEmpty }.joined(separator: "\n\n")
            return buildGitHubIssueURL(category: category, title: title, body: body)
        }
        func fits(_ url: URL) -> Bool {
            url.absoluteString.utf8.count <= maxGitHubIssueURLLength
        }

        let fullURL = build(description)
        if fits(fullURL) {
            return fullURL
        }

        // Percent-encoding can grow CJK text 9x, so find the longest description prefix that fits.
        let characters = Array(description)
        var low = 1
        var high = characters.count - 1
        var bestURL = build("")
        while low <= high {
            let mid = (low + high) / 2
            let url = build(String(characters[..<mid]) + "...")
            if fits(url) {
                bestURL = url
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return bestURL
    }

    private static func buildGitHubIssueURL(category: FeedbackCategory?, title: String, body: String) -> URL {
        var components = URLComponents(string: repositoryIssuesURL)!
        var queryItems: [URLQueryItem] = []
        if let category {
            queryItems.append(URLQueryItem(name: "labels", value: category == .bug ? "bug" : "enhancement"))
        }
        if !title.isEmpty {
            queryItems.append(URLQueryItem(name: "title", value: title))
        }
        if !body.isEmpty {
            queryItems.append(URLQueryItem(name: "body", value: body))
        }
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        return components.url!
    }

    private static func formattedEnvironmentLines(from metadata: FeedbackMetadata) -> [String] {
        var lines: [String] = []
        if let appVersion = metadata.appVersion, !appVersion.isEmpty {
            if let buildNumber = metadata.buildNumber, !buildNumber.isEmpty {
                lines.append("- App Version: \(appVersion) (\(buildNumber))")
            } else {
                lines.append("- App Version: \(appVersion)")
            }
        }
        if let osVersion = metadata.osVersion, !osVersion.isEmpty {
            lines.append("- OS: \(osVersion)")
        }
        if let deviceModel = metadata.deviceModel, !deviceModel.isEmpty {
            lines.append("- Device: \(deviceModel)")
        }
        if let serverVersion = metadata.serverVersion, !serverVersion.isEmpty {
            lines.append("- LANraragi Server: \(serverVersion)")
        }
        return lines
    }
}

public struct FeedbackEnvironmentClient: Sendable {
    public var load: @Sendable (String?) async -> FeedbackMetadata

    public init(load: @escaping @Sendable (String?) async -> FeedbackMetadata) {
        self.load = load
    }
}

extension FeedbackEnvironmentClient: DependencyKey {
    public static let liveValue = FeedbackEnvironmentClient { serverVersion in
        await MainActor.run {
            FeedbackEnvironment.current(serverVersion: serverVersion)
        }
    }

    public static let testValue = FeedbackEnvironmentClient { serverVersion in
        FeedbackMetadata(
            appVersion: "3.11.9",
            buildNumber: "303",
            osVersion: "iOS 18.0",
            deviceModel: "iPad14,3",
            serverVersion: serverVersion
        )
    }
}

extension DependencyValues {
    public var feedbackEnvironment: FeedbackEnvironmentClient {
        get { self[FeedbackEnvironmentClient.self] }
        set { self[FeedbackEnvironmentClient.self] = newValue }
    }
}

public actor FeedbackService {
    public static let defaultBaseURL = URL(string: "https://lanreader.tuidao.me")!
    public static let shared = FeedbackService()

    private static let logger = Logger(label: "FeedbackService")

    private let baseURL: URL
    private let appAttest: any AppAttestClient
    private let keyStore: any FeedbackKeyStore
    private let session: URLSession

    init(
        baseURL: URL = FeedbackService.defaultBaseURL,
        appAttest: any AppAttestClient = LiveAppAttestClient(),
        keyStore: any FeedbackKeyStore = UserDefaultsFeedbackKeyStore(),
        session: URLSession = FeedbackService.makeDefaultSession()
    ) {
        self.baseURL = baseURL
        self.appAttest = appAttest
        self.keyStore = keyStore
        self.session = session
    }

    private static func makeDefaultSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }

    public nonisolated var isSupported: Bool {
        appAttest.isSupported
    }

    public func submit(_ draft: FeedbackDraft) async throws -> FeedbackSubmissionResult {
        guard appAttest.isSupported else {
            throw FeedbackError.unsupported
        }
        return try await submitAttempt(draft, allowKeyResetRetry: true)
    }

    private func submitAttempt(
        _ draft: FeedbackDraft,
        allowKeyResetRetry: Bool
    ) async throws -> FeedbackSubmissionResult {
        let keyId = try await ensureAttestedKey()
        let challenge = try await requestChallenge(purpose: "feedback")

        let payload = FeedbackSubmissionBody(
            challenge: challenge,
            category: draft.category,
            title: draft.title.trimmingCharacters(in: .whitespacesAndNewlines),
            description: draft.description.trimmingCharacters(in: .whitespacesAndNewlines),
            metadata: draft.metadata
        )

        let rawBodyData = try JSONEncoder().encode(payload)
        let clientDataHash = Data(SHA256.hash(data: rawBodyData))
        let assertion: Data
        do {
            assertion = try await appAttest.generateAssertion(keyId, clientDataHash: clientDataHash)
        } catch let dcError as DCError where dcError.code == .invalidKey && allowKeyResetRetry {
            Self.logger.warning("App Attest key became invalid; resetting key and retrying")
            keyStore.deleteKeyId()
            return try await submitAttempt(draft, allowKeyResetRetry: false)
        } catch {
            throw mapDeviceCheckError(error)
        }

        var request = URLRequest(url: baseURL.appendingPathComponent("v1/feedback"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(keyId, forHTTPHeaderField: "X-App-Attest-Key-Id")
        request.setValue(assertion.base64EncodedString(), forHTTPHeaderField: "X-App-Attest-Assertion")
        request.httpBody = rawBodyData

        let (data, httpResponse) = try await performRequest(request)
        if httpResponse.statusCode == 201 {
            do {
                return try JSONDecoder().decode(FeedbackSubmissionResult.self, from: data)
            } catch {
                Self.logger.error("Failed to decode feedback response: \(error)")
                throw FeedbackError.serverUnavailable
            }
        }

        let errorBody = try? JSONDecoder().decode(ServerErrorResponse.self, from: data)
        if httpResponse.statusCode == 401, errorBody?.error == "unknown_key", allowKeyResetRetry {
            Self.logger.warning("Server rejected unknown App Attest key; resetting key and retrying")
            keyStore.deleteKeyId()
            return try await submitAttempt(draft, allowKeyResetRetry: false)
        }

        throw mapHTTPError(statusCode: httpResponse.statusCode, errorBody: errorBody)
    }

    private func ensureAttestedKey() async throws -> String {
        if let existingKeyId = keyStore.loadKeyId() {
            return existingKeyId
        }

        let keyId: String
        do {
            keyId = try await appAttest.generateKey()
        } catch {
            throw mapDeviceCheckError(error)
        }

        let challenge = try await requestChallenge(purpose: "attest")
        let challengeHash = Data(SHA256.hash(data: Data(challenge.utf8)))

        let attestation: Data
        do {
            attestation = try await appAttest.attestKey(keyId, clientDataHash: challengeHash)
        } catch {
            throw mapDeviceCheckError(error)
        }

        let body = AttestRequestBody(
            keyId: keyId,
            challenge: challenge,
            attestation: attestation.base64EncodedString()
        )

        var request = URLRequest(url: baseURL.appendingPathComponent("v1/attest"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)

        let (data, httpResponse) = try await performRequest(request)
        if httpResponse.statusCode == 200 || httpResponse.statusCode == 409 {
            keyStore.saveKeyId(keyId)
            return keyId
        }

        let errorBody = try? JSONDecoder().decode(ServerErrorResponse.self, from: data)
        throw mapHTTPError(statusCode: httpResponse.statusCode, errorBody: errorBody)
    }

    private func requestChallenge(purpose: String) async throws -> String {
        var request = URLRequest(url: baseURL.appendingPathComponent("v1/challenge"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(ChallengeRequestBody(purpose: purpose))

        let (data, httpResponse) = try await performRequest(request)
        guard httpResponse.statusCode == 200 else {
            let errorBody = try? JSONDecoder().decode(ServerErrorResponse.self, from: data)
            throw mapHTTPError(statusCode: httpResponse.statusCode, errorBody: errorBody)
        }

        do {
            let decoded = try JSONDecoder().decode(ChallengeResponseBody.self, from: data)
            return decoded.challenge
        } catch {
            Self.logger.error("Failed to decode challenge response: \(error)")
            throw FeedbackError.serverUnavailable
        }
    }

    private func performRequest(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            Self.logger.error("Feedback request failed: \(error.localizedDescription)")
            throw FeedbackError.networkError(error.localizedDescription)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw FeedbackError.serverUnavailable
        }
        return (data, httpResponse)
    }

    private func mapDeviceCheckError(_ error: Error) -> FeedbackError {
        if (error as? DCError)?.code == .featureUnsupported {
            return .unsupported
        }
        Self.logger.error("App Attest error: \(error.localizedDescription)")
        return .attestationUnavailable
    }

    private func mapHTTPError(statusCode: Int, errorBody: ServerErrorResponse?) -> FeedbackError {
        switch statusCode {
        case 400:
            return .invalidRequest(errorBody?.message)
        case 401, 403:
            return .attestationUnavailable
        case 429:
            return errorBody?.error == "daily_limit_exceeded" ? .dailyLimitExceeded : .rateLimited
        default:
            return .serverUnavailable
        }
    }
}

private struct ChallengeRequestBody: Encodable {
    let purpose: String
}

private struct ChallengeResponseBody: Decodable {
    let challenge: String
}

private struct AttestRequestBody: Encodable {
    let keyId: String
    let challenge: String
    let attestation: String
}

private struct FeedbackSubmissionBody: Encodable {
    let challenge: String
    let category: FeedbackCategory
    let title: String
    let description: String
    let metadata: FeedbackMetadata
}

private struct ServerErrorResponse: Decodable {
    let error: String?
    let message: String?
}

extension FeedbackService: DependencyKey {
    public static let liveValue = FeedbackService.shared
    public static let testValue = FeedbackService.shared
}

extension DependencyValues {
    public var feedbackService: FeedbackService {
        get { self[FeedbackService.self] }
        set { self[FeedbackService.self] = newValue }
    }
}
