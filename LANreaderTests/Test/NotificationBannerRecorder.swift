import Foundation
import os
@testable import LANreader

final class NotificationBannerRecorder: Sendable {
    private let storage = OSAllocatedUnfairLock(initialState: [NotificationBannerMessage]())

    var client: NotificationBannerClient {
        NotificationBannerClient { [storage] message in
            storage.withLock { $0.append(message) }
        }
    }

    var messages: [NotificationBannerMessage] {
        storage.withLock { $0 }
    }

    var errorMessages: [String] {
        messages.filter { $0.style == .error }.map(\.subtitle)
    }

    var successMessages: [String] {
        messages.filter { $0.style == .success }.map(\.subtitle)
    }

    var warningMessages: [String] {
        messages.filter { $0.style == .warning }.map(\.subtitle)
    }
}
