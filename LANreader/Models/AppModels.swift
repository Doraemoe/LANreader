//
// Created on 10/9/20.
//

import Foundation
import Sharing
import IdentifiedCollections

public struct SearchFilter: Equatable, Sendable {
    let category: String?
    let filter: String?
}

public struct TagWithType: Equatable, Sendable {
    let tag: String
    let type: TagType
}

enum TagType: Sendable {
    case suggested
    case popular
}

public enum TabName: String, CaseIterable, Identifiable, Sendable {
    case library
    case category
    case search
    case settings
    public var id: String { self.rawValue }

    var tabIndex: Int {
        switch self {
        case .library: 0
        case .category: 1
        case .search: 2
        case .settings: 3
        }
    }

    init?(tabIndex: Int) {
        switch tabIndex {
        case 0: self = .library
        case 1: self = .category
        case 2: self = .search
        case 3: self = .settings
        default: return nil
        }
    }
}

enum PageControl: String, CaseIterable, Identifiable {
    case next
    case previous
    case navigation

    var id: String { self.rawValue }
}

enum ReadDirection: String, CaseIterable, Identifiable {
    case upDown
    case rightLeft
    case leftRight

    var id: String { self.rawValue }
}

public enum ReaderPageLayoutMode: String, CaseIterable, Sendable {
    case single
    case double
    case automatic

    init(automatic: Bool, double: Bool) {
        self = automatic ? .automatic : (double ? .double : .single)
    }

    /// Choosing single or double also becomes the manual preference that applies when automatic is off.
    func save(automatic: Shared<Bool>, double: Shared<Bool>) {
        automatic.withLock { $0 = self == .automatic }
        if self != .automatic {
            double.withLock { $0 = self == .double }
        }
    }

    var localizationKey: String { "settings.read.layout.\(rawValue)" }

    var systemImage: String {
        switch self {
        case .single: "rectangle.portrait.fill"
        case .double: "rectangle.split.2x1.fill"
        case .automatic: "rectangle.2.swap"
        }
    }
}

enum SearchSort: String, CaseIterable, Identifiable {
    case name = "title"
    case dateAdded = "date_added"
    case artist = "artist"
    case group = "group"
    case event = "event"
    case series = "series"
    case character = "character"
    case parody = "parody"
    case lastRead = "lastread"
    case custom = "custom"
    case random = "random"

    var id: String { self.rawValue }
}

enum SearchSortOrder: String, CaseIterable, Identifiable {
    case asc
    case desc

    var id: String { self.rawValue }
}

struct SettingsKey {
    static let lanraragiUrl = "settings:lanraragi:url"
    static let lanraragiApiKey = "settings:lanraragi:apiKey"
    static let serverProgress = "settings:lanraragi:serverProgress"

    static let tapLeftKey = "settings:read:tap:left"
    static let tapMiddleKey = "settings:read:tap:middle"
    static let tapRightKey = "settings:read:tap:right"
    static let readDirection = "settings:read:direction"
    static let disablePageFlipAnimation = "settings:read:disable:page:flip:animation"
    static let splitWideImage = "settings:read:split:Image"
    static let splitPiorityLeft = "settings:read:split:piorityLeft"
    static let autoPageInterval = "settings:read:auto:page:interval"
    static let doublePageLayout = "settings:read:double:page"
    static let automaticPageLayout = "settings:read:automatic:page:layout"
    static let fitPageWidth = "settings:read:fit:page:width"
    static let showStamps = "settings:read:show:stamps"
    static let restartFinished = "settings:read:restart:finished"

    static let searchSort = "settings:search:sort"
    static let searchSortCustom = "settings:search:sort:custom"
    static let searchSortOrder = "settings:search:sort:order"
    static let blurInterfaceWhenInactive = "settings:view:blur:inactive"
    static let passcode = "settings:view:passcode"
    static let hideRead = "settings:view:hideRead"
    static let paginateArchiveList = "settings:view:paginate"

    static let lastTagRefresh = "lastTagRefresh"

    static let translationUrl = "settings:advanced:translation:url"
    static let translationEnabled = "settings:advanced:translation:enabled"
    static let translationService = "settings:advanced:translation:service"
    static let translationTarget = "settings:advanced:translation:target"
    static let translationUnclipRatio = "settings:advanced:translation:unclipRatio"
    static let translationBoxThreshold = "settings:advanced:translation:boxThreshold"
    static let translationMaskDilationOffset = "settings:advanced:translation:maskDilationOffset"
    static let translationDetectionResolution = "settings:advanced:translation:detectionResolution"
    static let translationTextDetector = "settings:advanced:translation:textDetector"
    static let translationRenderTextDirection = "settings:advanced:translation:renderTextDirection"
    static let translationInpaintingSize = "settings:advanced:translation:inpaintingSize"
    static let translationInpainter = "settings:advanced:translation:inpainter"
}

extension SharedReaderKey where Self == InMemoryKey<IdentifiedArrayOf<CategoryItem>> {
  static var category: Self {
    inMemory("category")
  }
}

public struct ServerConnection: Equatable, Sendable {
    var url = ""
    var apiKey = ""

    var isConfigured: Bool {
        !url.isEmpty
    }

    var encodedApiKey: String {
        Data(apiKey.utf8).base64EncodedString()
    }

    func resolvePageURL(_ page: String) -> URL {
        URL(string: page, relativeTo: domainURL)!.absoluteURL
    }

    private var domainURL: URL? {
        guard let url = URL(string: url),
              let scheme = url.scheme,
              let host = url.host else {
            return nil
        }
        let portPart = url.port.map { ":\($0)" } ?? ""
        return URL(string: "\(scheme)://\(host)\(portPart)")
    }

    static func load(from storage: UserDefaults) -> ServerConnection {
        ServerConnection(
            url: storage.string(forKey: SettingsKey.lanraragiUrl) ?? "",
            apiKey: storage.string(forKey: SettingsKey.lanraragiApiKey) ?? ""
        )
    }
}

public struct ServerCapabilities: Equatable, Sendable {
    private static let newAPIMinVersion = "0.9.70"
    private static let stampsMinVersion = "0.9.80"

    // shortcut: Offline startup assumes the new API; revisit if legacy-server recovery is needed.
    static let offlineDefault = ServerCapabilities(
        serverVersion: nil,
        useNewAPI: true,
        supportsStamps: nil,
        supportsChapterMutations: nil,
        supportsServerProgress: nil
    )

    let serverVersion: String?
    let useNewAPI: Bool
    let supportsStamps: Bool?
    let supportsChapterMutations: Bool?
    let supportsServerProgress: Bool?

    static func compareVersions(_ version: String, isAtLeast minVersion: String) -> Bool {
        let versionComponents = version.split(separator: ".").compactMap { Int($0) }
        let minComponents = minVersion.split(separator: ".").compactMap { Int($0) }

        // Pad arrays to same length with zeros
        let maxLength = max(versionComponents.count, minComponents.count)
        let paddedVersion = versionComponents + Array(repeating: 0, count: maxLength - versionComponents.count)
        let paddedMin = minComponents + Array(repeating: 0, count: maxLength - minComponents.count)

        for (version, minVersion) in zip(paddedVersion, paddedMin) {
            if version > minVersion { return true }
            if version < minVersion { return false }
        }
        return true // versions are equal
    }
}

extension ServerCapabilities {
    init(serverVersion: String, supportsServerProgress: Bool? = nil) {
        let useNewAPI = Self.compareVersions(serverVersion, isAtLeast: Self.newAPIMinVersion)
        let supportsStamps = Self.compareVersions(serverVersion, isAtLeast: Self.stampsMinVersion)
        self.init(
            serverVersion: serverVersion,
            useNewAPI: useNewAPI,
            supportsStamps: supportsStamps,
            supportsChapterMutations: useNewAPI,
            supportsServerProgress: supportsServerProgress
        )
    }

    init(serverInfo: ServerInfo, apiKey: String) {
        self.init(
            serverVersion: serverInfo.version,
            supportsServerProgress: serverInfo.supportsServerProgress(apiKey: apiKey)
        )
    }
}

extension SharedReaderKey where Self == InMemoryKey<IdentifiedArrayOf<ArchiveItem>> {
  static var archive: Self {
    inMemory("archive")
  }
}

extension SharedReaderKey where Self == InMemoryKey<[String: Int]> {
    static var thumbnailRevisions: Self {
        inMemory("thumbnailRevisions")
    }
}
