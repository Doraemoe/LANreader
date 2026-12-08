import Dependencies
import NotificationBannerSwift
import UIKit

public struct NotificationBannerMessage: Equatable, Sendable {
    public enum Style: Equatable, Sendable {
        case success
        case warning
        case error

        var bannerStyle: BannerStyle {
            switch self {
            case .success:
                return .success
            case .warning:
                return .warning
            case .error:
                return .danger
            }
        }

        var defaultTitle: String {
            switch self {
            case .success:
                return String(localized: "success")
            case .warning:
                return String(localized: "warning")
            case .error:
                return String(localized: "error")
            }
        }
    }

    public let title: String
    public let subtitle: String
    public let style: Style

    public init(title: String, subtitle: String, style: Style) {
        self.title = title
        self.subtitle = subtitle
        self.style = style
    }
}

public struct NotificationBannerClient: Sendable {
    public var show: @Sendable (NotificationBannerMessage) async -> Void

    public init(show: @escaping @Sendable (NotificationBannerMessage) async -> Void) {
        self.show = show
    }

    public func show(
        title: String? = nil,
        subtitle: String,
        style: NotificationBannerMessage.Style
    ) async {
        guard !Task.isCancelled, !subtitle.isEmpty else { return }
        await show(
            NotificationBannerMessage(
                title: title ?? style.defaultTitle,
                subtitle: subtitle,
                style: style
            )
        )
    }

    public func showError(_ message: String) async {
        await show(subtitle: message, style: .error)
    }

    public func showSuccess(_ message: String) async {
        await show(subtitle: message, style: .success)
    }

    public func showWarning(_ message: String) async {
        await show(subtitle: message, style: .warning)
    }
}

extension NotificationBannerClient: DependencyKey {
    public static let liveValue = NotificationBannerClient { message in
        await MainActor.run {
            let banner = FloatingNotificationBanner(
                title: message.title,
                subtitle: message.subtitle,
                style: message.style.bannerStyle
            )
            banner.show(
                edgeInsets: notificationBannerEdgeInsets(safeAreaInsets: activeWindowSafeAreaInsets()),
                cornerRadius: 14
            )
        }
    }

    public static let testValue = NotificationBannerClient { _ in }
}

extension DependencyValues {
    public var notificationBanner: NotificationBannerClient {
        get { self[NotificationBannerClient.self] }
        set { self[NotificationBannerClient.self] = newValue }
    }
}

func notificationBannerEdgeInsets(safeAreaInsets: UIEdgeInsets) -> UIEdgeInsets {
    UIEdgeInsets(
        top: safeAreaInsets.top + 8,
        left: safeAreaInsets.left + 8,
        bottom: 8,
        right: safeAreaInsets.right + 8
    )
}

@MainActor
private func activeWindowSafeAreaInsets() -> UIEdgeInsets {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let activeScene = scenes.first {
        $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive
    }
    let window = activeScene?.windows.first(where: \.isKeyWindow)
        ?? activeScene?.windows.first
        ?? scenes.flatMap(\.windows).first(where: \.isKeyWindow)
    return window?.safeAreaInsets ?? .zero
}
