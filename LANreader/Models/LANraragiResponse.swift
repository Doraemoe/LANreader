//  Created 22/8/20.

import Foundation

enum LANraragiError: LocalizedError, Equatable {
    case searchEngineInitializing
    case unsuccessfulResponse(operation: String, message: String?)

    var errorDescription: String? {
        switch self {
        case .searchEngineInitializing:
            return String(localized: "error.search.initializing")
        case let .unsuccessfulResponse(_, message):
            if let message, !message.isEmpty {
                return message
            }
            return String(localized: "error.operation.failed")
        }
    }
}

struct ArchiveIndexResponse: Decodable, Equatable {
    let arcid: String
    let `extension`: String
    let isnew: String
    let tags: String?
    let title: String
    let pagecount: Int
    let progress: Int
    let archiveCount: Int?
    let toc: [ArchiveChapter]?

    private enum CodingKeys: String, CodingKey {
        case arcid
        case `extension`
        case isnew
        case tags
        case title
        case pagecount
        case progress
        case archiveCount = "archive_count"
        case toc
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.arcid = try container.decode(String.self, forKey: .arcid)
        self.extension = try container.decode(String.self, forKey: .extension)
        self.isnew = try container.decodeBooleanString(forKey: .isnew)
        self.tags = try container.decodeIfPresent(String.self, forKey: .tags)
        self.title = try container.decode(String.self, forKey: .title)
        self.pagecount = try container.decode(Int.self, forKey: .pagecount)
        self.progress = try container.decode(Int.self, forKey: .progress)
        self.archiveCount = try container.decodeIfPresent(Int.self, forKey: .archiveCount)
        self.toc = try container.decodeIfPresent([ArchiveChapter].self, forKey: .toc)
    }
}

struct ArchiveExtractResponse: Decodable {
    let pages: [String]
}

struct ArchiveStampsResponse: Decodable, Equatable, Sendable {
    let result: [ArchiveStamp]
}

struct AddStampResponse: Decodable, Equatable, Sendable {
    let stampId: String?
    let success: Int

    private enum CodingKeys: String, CodingKey {
        case stampId = "stamp_id"
        case success
    }
}

public struct ArchiveStamp: Decodable, Equatable, Sendable {
    let id: String?
    let position: String
    let content: String

    var normalizedPosition: ArchiveStampPosition? {
        ArchiveStampPosition(rawValue: position)
    }
}

public struct ArchiveStampPosition: Equatable, Sendable {
    let horizontalPercentage: Double
    let verticalPercentage: Double

    init(horizontalPercentage: Double, verticalPercentage: Double) {
        self.horizontalPercentage = horizontalPercentage
        self.verticalPercentage = verticalPercentage
    }

    init?(rawValue: String) {
        let components = rawValue.split(separator: ",", omittingEmptySubsequences: false)
        guard components.count == 2,
              let horizontalPercentage = Double(components[0].trimmingCharacters(in: .whitespaces)),
              let verticalPercentage = Double(components[1].trimmingCharacters(in: .whitespaces)),
              horizontalPercentage.isFinite,
              verticalPercentage.isFinite,
              (0...100).contains(horizontalPercentage),
              (0...100).contains(verticalPercentage) else {
            return nil
        }
        self.init(
            horizontalPercentage: horizontalPercentage,
            verticalPercentage: verticalPercentage
        )
    }

    var rawValue: String {
        "\(horizontalPercentage),\(verticalPercentage)"
    }
}

struct ArchiveCategoriesResponse: Decodable {
    let archives: [String]
    let id: String
    // swiftlint:disable identifier_name
    let last_used: String?
    // swiftlint:enable identifier_name
    let name: String
    let pinned: String
    let search: String

    private enum CodingKeys: String, CodingKey {
        case archives
        case id
        // swiftlint:disable identifier_name
        case last_used
        // swiftlint:enable identifier_name
        case name
        case pinned
        case search
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.archives = try container.decodeIfPresent([String].self, forKey: .archives) ?? []
        self.id = try container.decode(String.self, forKey: .id)
        self.last_used = try container.decodeIfPresent(String.self, forKey: .last_used)
        self.name = try container.decode(String.self, forKey: .name)
        self.pinned = try container.decodePinnedString(forKey: .pinned)
        self.search = try container.decodeIfPresent(String.self, forKey: .search) ?? ""
    }
}

struct ArchiveSearchResponse: Decodable {
    let data: [ArchiveIndexResponse]
    let draw: Int?
    let recordsFiltered: Int
    let recordsTotal: Int
}

struct ArchiveRandomResponse: Decodable {
    let data: [ArchiveIndexResponse]
}

struct TankoubonMetadataResponse: Decodable, Equatable {
    let id: String
    let name: String?
    let summary: String?
    let tags: String?
    let archives: [String]?
    let progress: Int?
}

struct TankoubonFullResponse: Decodable, Equatable {
    let result: TankoubonFullMetadataResponse
    let total: Int
    let filtered: Int
}

struct TankoubonFullMetadataResponse: Decodable, Equatable {
    let id: String
    let name: String?
    let summary: String?
    let tags: String?
    let progress: Int?
    let archives: [String]?
    let fullData: [ArchiveIndexResponse]?

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case summary
        case tags
        case progress
        case archives
        case fullData = "full_data"
    }
}

struct TankoubonThumbnailUpdateResponse: Decodable, Equatable {
    let operation: String
    let success: Int
    let newThumbnail: String?

    private enum CodingKeys: String, CodingKey {
        case operation
        case success
        case newThumbnail = "new_thumbnail"
    }
}

struct TankoubonProgressResponse: Decodable, Equatable {
    let id: String
    let operation: String
    let page: Int
    let lastReadTime: Int
    let success: Int

    private enum CodingKeys: String, CodingKey {
        case id
        case operation
        case page
        case lastReadTime = "lastreadtime"
        case success
    }
}

struct TankoubonUpdateRequest: Encodable {
    let archives: [String]?
    let metadata: TankoubonMetadataUpdateRequest?
}

struct TankoubonCreateResponse: Decodable, Equatable {
    let operation: String?
    let tankoubonId: String?
    let success: Int

    private enum CodingKeys: String, CodingKey {
        case operation
        case tankoubonId = "tankoubon_id"
        case success
    }
}

struct TankoubonMetadataUpdateRequest: Encodable {
    let name: String?
    let summary: String?
    let tags: String?
    let appendTags: Bool?

    private enum CodingKeys: String, CodingKey {
        case name
        case summary
        case tags
        case appendTags = "append"
    }
}

struct StatsResponse: Decodable {
    let namespace: String
    let text: String
    let weight: String

    private enum CodingKeys: String, CodingKey {
        case namespace
        case text
        case weight
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.namespace = try container.decodeIfPresent(String.self, forKey: .namespace) ?? ""
        self.text = try container.decode(String.self, forKey: .text)
        self.weight = try container.decodeNumericString(forKey: .weight)
    }
}

struct GenericSuccessResponse: Decodable {
    let success: Int
}

struct QueueUrlDownloadResponse: Decodable {
    let job: Int
    let operation: String
    let success: Int
    let url: String
}

public struct PageThumbnailQueueResponse: Decodable, Equatable, Sendable {
    let job: Int?
    let message: String?
    let operation: String
    let success: String

    private enum CodingKeys: String, CodingKey {
        case job
        case message
        case operation
        case success
    }

    init(job: Int?, message: String?, operation: String, success: String) {
        self.job = job
        self.message = message
        self.operation = operation
        self.success = success
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.job = try container.decodeIfPresent(Int.self, forKey: .job)
        self.message = try container.decodeIfPresent(String.self, forKey: .message)
        self.operation = try container.decode(String.self, forKey: .operation)
        self.success = try container.decodeNumericString(forKey: .success)
    }
}

public enum MinionNoteValue: Decodable, Equatable, Sendable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case null

    public init(from decoder: Decoder) throws {
        let singleValueContainer = try decoder.singleValueContainer()
        if singleValueContainer.decodeNil() {
            self = .null
        } else if let intValue = try? singleValueContainer.decode(Int.self) {
            self = .int(intValue)
        } else if let doubleValue = try? singleValueContainer.decode(Double.self) {
            self = .double(doubleValue)
        } else if let boolValue = try? singleValueContainer.decode(Bool.self) {
            self = .bool(boolValue)
        } else {
            self = .string(try singleValueContainer.decode(String.self))
        }
    }

    var stringValue: String? {
        if case let .string(value) = self {
            return value
        }
        return nil
    }
}

public struct BasicJobStatus: Decodable, Equatable, Sendable {
    let task: String?
    let state: String
    let notes: [String: MinionNoteValue]?
    let error: String?

    var processedPages: Set<Int> {
        Set(
            (notes ?? [:]).compactMap { key, value in
                guard value.stringValue == "processed", let pageNumber = Int(key) else {
                    return nil
                }
                return pageNumber
            }
        )
    }
}

struct JobStatus: Decodable {
    let id: Int
    let state: String
    let task: String
    let result: JobResult?

    private enum CodingKeys: String, CodingKey {
        case id
        case state
        case task
        case result
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeFlexibleInt(forKey: .id)
        self.state = try container.decode(String.self, forKey: .state)
        self.task = try container.decode(String.self, forKey: .task)
        if !container.contains(.result) || (try container.decodeNil(forKey: .result)) {
            self.result = nil
        } else if let resultObject = try? container.decode(JobResult.self, forKey: .result) {
            self.result = resultObject
        } else if let errorMessage = try? container.decode(String.self, forKey: .result) {
            self.result = JobResult(message: errorMessage, success: 0, title: nil, url: nil)
        } else {
            self.result = nil
        }
    }
}

struct JobResult: Decodable {
    let message: String?
    let success: Int?
    let title: String?
    let url: String?

    private enum CodingKeys: String, CodingKey {
        case message
        case error
        case success
        case title
        case url
    }

    init(message: String?, success: Int?, title: String?, url: String?) {
        self.message = message
        self.success = success
        self.title = title
        self.url = url
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let message = try container.decodeIfPresent(String.self, forKey: .message)
        let error = try container.decodeIfPresent(String.self, forKey: .error)
        self.message = message ?? error
        self.success = try container.decodeFlexibleIntIfPresent(forKey: .success)
        self.title = try container.decodeIfPresent(String.self, forKey: .title)
        self.url = try container.decodeIfPresent(String.self, forKey: .url)
    }
}

struct ServerInfo: Decodable {
    let archivesPerPage: Int
    let authenticatedProgress: Bool?
    let debugMode: Bool
    let hasPassword: Bool
    let motd: String
    let name: String
    let nofunMode: Bool
    let serverTracksProgress: Bool
    let version: String
    let versionName: String

    private enum CodingKeys: String, CodingKey {
        case archivesPerPage
        case authenticatedProgress
        case debugMode
        case hasPassword
        case motd
        case name
        case nofunMode
        case serverTracksProgress
        case version
        case versionName
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.archivesPerPage = try container.decodeFlexibleInt(forKey: .archivesPerPage)
        self.authenticatedProgress = try container.decodeFlexibleBoolIfPresent(forKey: .authenticatedProgress)
        self.debugMode = try container.decodeFlexibleBool(forKey: .debugMode)
        self.hasPassword = try container.decodeFlexibleBool(forKey: .hasPassword)
        self.motd = try container.decode(String.self, forKey: .motd)
        self.name = try container.decode(String.self, forKey: .name)
        self.nofunMode = try container.decodeFlexibleBool(forKey: .nofunMode)
        self.serverTracksProgress = try container.decodeFlexibleBool(forKey: .serverTracksProgress)
        self.version = try container.decode(String.self, forKey: .version)
        self.versionName = try container.decode(String.self, forKey: .versionName)
    }

    func supportsServerProgress(apiKey: String) -> Bool {
        if authenticatedProgress == true {
            return !hasPassword || !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return serverTracksProgress
    }
}

extension QueueUrlDownloadResponse {
    func toQueuedDownloadJob(lastUpdate: Date) -> DownloadJob? {
        guard success == 1 else { return nil }
        return DownloadJob(
            id: job,
            url: url,
            title: "",
            isActive: true,
            isSuccess: false,
            isError: false,
            message: "",
            lastUpdate: lastUpdate
        )
    }
}

extension JobStatus {
    func toDownloadJob(url: String) -> DownloadJob {
        let isSuccess = state == "finished" && result?.success == 1
        let isError = state == "failed" || result?.success == 0 || (state == "finished" && result?.success != 1)
        return DownloadJob(
            id: id,
            url: url,
            title: result?.title ?? "",
            isActive: state == "active",
            isSuccess: isSuccess,
            isError: isError,
            message: result?.message ?? "",
            lastUpdate: Date()
        )
    }
}

extension ArchiveIndexResponse {
    func toArchiveItem() -> ArchiveItem {
        ArchiveItem(id: arcid,
                name: title,
                extension: `extension`,
                tags: tags ?? "",
                isNew: isnew == "true",
                progress: progress,
                pagecount: pagecount,
                dateAdded: extractDateAdded(tags: tags ?? ""),
                toc: toc)
    }
}

extension ArchiveCategoriesResponse {
    func toCategoryItem() -> CategoryItem {
        CategoryItem(id: id, name: name, archives: archives, search: search, pinned: pinned)
    }
}

func extractDateAdded(tags: String) -> Int? {
    let dateString = tags.split(separator: ",")
            .map({ $0.trimmingCharacters(in: .whitespaces) })
            .first(where: { $0.starts(with: "date_added") })?
            .split(separator: ":")
            .last
    if let date = dateString {
        return Int(date)
    } else {
        return nil
    }
}

private extension KeyedDecodingContainer {
    func decodeBooleanString(forKey key: Key) throws -> String {
        if let stringValue = try? decodeIfPresent(String.self, forKey: key) {
            return stringValue
        }

        if let boolValue = try? decodeIfPresent(Bool.self, forKey: key) {
            return boolValue ? "true" : "false"
        }

        if try decodeNil(forKey: key) {
            return "false"
        }

        throw DecodingError.typeMismatch(
            String.self,
            .init(
                codingPath: codingPath + [key],
                debugDescription: "Expected String, Bool, or null for boolean-like field"
            )
        )
    }

    func decodePinnedString(forKey key: Key) throws -> String {
        if let stringValue = try? decodeIfPresent(String.self, forKey: key) {
            return stringValue
        }

        if let intValue = try? decodeIfPresent(Int.self, forKey: key) {
            return String(intValue)
        }

        throw DecodingError.typeMismatch(
            String.self,
            .init(codingPath: codingPath + [key], debugDescription: "Expected String or Int for pinned field")
        )
    }

    func decodeFlexibleBool(forKey key: Key) throws -> Bool {
        if let value = try decodeFlexibleBoolIfPresent(forKey: key) {
            return value
        }

        throw DecodingError.typeMismatch(
            Bool.self,
            .init(codingPath: codingPath + [key], debugDescription: "Expected Bool, Int, or boolean String")
        )
    }

    func decodeFlexibleBoolIfPresent(forKey key: Key) throws -> Bool? {
        guard contains(key), !(try decodeNil(forKey: key)) else {
            return nil
        }

        if let boolValue = try? decode(Bool.self, forKey: key) {
            return boolValue
        }

        if let intValue = try? decode(Int.self, forKey: key) {
            return intValue != 0
        }

        if let stringValue = try? decode(String.self, forKey: key) {
            switch stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1":
                return true
            case "false", "0":
                return false
            default:
                break
            }
        }

        throw DecodingError.typeMismatch(
            Bool.self,
            .init(codingPath: codingPath + [key], debugDescription: "Expected Bool, Int, or boolean String")
        )
    }

    func decodeFlexibleInt(forKey key: Key) throws -> Int {
        if let value = try decodeFlexibleIntIfPresent(forKey: key) {
            return value
        }

        throw DecodingError.typeMismatch(
            Int.self,
            .init(codingPath: codingPath + [key], debugDescription: "Expected Int or numeric String")
        )
    }

    func decodeFlexibleIntIfPresent(forKey key: Key) throws -> Int? {
        guard contains(key), !(try decodeNil(forKey: key)) else {
            return nil
        }

        if let intValue = try? decode(Int.self, forKey: key) {
            return intValue
        }

        if let stringValue = try? decode(String.self, forKey: key),
           let intValue = Int(stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return intValue
        }

        throw DecodingError.typeMismatch(
            Int.self,
            .init(codingPath: codingPath + [key], debugDescription: "Expected Int or numeric String")
        )
    }

    func decodeNumericString(forKey key: Key) throws -> String {
        if let stringValue = try? decodeIfPresent(String.self, forKey: key) {
            return stringValue
        }

        if let intValue = try? decodeIfPresent(Int.self, forKey: key) {
            return String(intValue)
        }

        if let doubleValue = try? decodeIfPresent(Double.self, forKey: key) {
            return doubleValue.formatted(.number.grouping(.never).precision(.fractionLength(0...16)))
        }

        throw DecodingError.typeMismatch(
            String.self,
            .init(codingPath: codingPath + [key], debugDescription: "Expected String, Int, or Double for numeric field")
        )
    }
}
