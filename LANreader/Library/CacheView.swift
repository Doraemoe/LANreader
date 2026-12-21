import SwiftUI
import ComposableArchitecture
import Logging

@Reducer public struct CacheFeature: Sendable {
    private let logger = Logger(label: "CacheFeature")

    public struct DownloadState: Equatable, Sendable {
        public enum Phase: Equatable, Sendable {
            case downloading
            case failed
            case retrying
        }

        var current: Int
        let total: Int
        var phase: Phase = .downloading
    }

    @ObservableState
    public struct State: Equatable {
        var archives: IdentifiedArrayOf<GridFeature.State> = []
        var downloads: [String: DownloadState] = [:]
        var isSelecting = false
        var selected: Set<String> = []

        var pollableDownloads: [String: DownloadState] {
            downloads.filter { $0.value.phase == .downloading }
        }
    }

    public enum Action: Equatable {
        case grid(IdentifiedActionOf<GridFeature>)
        case load
        case removeItemFromDownloading(String)
        case updateProgressInDownloading(String, Int)
        case cacheDownloadFailed(String)
        case retryCache(String)
        case retryCacheFinished(String)
        case retryCacheFailed(String, String)
        case removeCache(String)
        case removeCacheSucceeded(String)
        case removeCacheFailed(String)
        case toggleSelectionMode
        case toggleSelection(String)
        case removeSelected
        case openReader(archiveId: String, fromStart: Bool)
    }

    private enum CancelID: Hashable, Sendable {
        case progressPolling
        case retry(String)
    }

    @Dependency(\.appDatabase) var database
    @Dependency(\.continuousClock) var clock
    @Dependency(\.lanraragiService) var service
    @Dependency(\.cacheDownloadService) var cacheDownloadService
    @Dependency(\.imageService) var imageService
    @Dependency(\.notificationBanner) var notificationBanner

    public var body: some ReducerOf<Self> {
        Reduce { state, action in
            switch action {
            case .toggleSelectionMode:
                state.isSelecting.toggle()
                state.selected.removeAll()
                return .none
            case let .toggleSelection(id):
                guard state.isSelecting, state.archives[id: id] != nil else { return .none }
                if !state.selected.insert(id).inserted {
                    state.selected.remove(id)
                }
                return .none
            case .removeSelected:
                let selected = state.selected.sorted()
                return .merge(
                    selected.map { .cancel(id: CancelID.retry($0)) } + [
                        .run { send in
                            for id in selected {
                                await removeCache(id: id, send: send)
                            }
                        }
                    ]
                )
            case .load:
                guard let allCaches = try? database.readAllCached() else {
                    return .cancel(id: CancelID.progressPolling)
                }
                let previousRetrying = state.downloads.filter { $0.value.phase == .retrying }
                var downloads: [String: DownloadState] = [:]
                var gridStates: [GridFeature.State] = []
                for cache in allCaches {
                    if !cache.cached {
                        if let existing = previousRetrying[cache.id] {
                            downloads[cache.id] = DownloadState(
                                current: min(existing.current, cache.totalPages),
                                total: cache.totalPages,
                                phase: .retrying
                            )
                        } else {
                            downloads[cache.id] = DownloadState(current: 0, total: cache.totalPages)
                        }
                    }
                    gridStates.append(
                        GridFeature.State(
                            archive: Shared(value: cache.toArchiveItem()),
                            cached: true
                        )
                    )
                }
                let staleRetryIDs = Set(previousRetrying.keys).subtracting(downloads.keys)
                state.archives = IdentifiedArray(uniqueElements: gridStates)
                state.selected.formIntersection(state.archives.ids)
                state.downloads = downloads
                let pollingEffect = progressPollingEffect(state.pollableDownloads)
                guard !staleRetryIDs.isEmpty else {
                    return pollingEffect
                }
                return .merge(
                    staleRetryIDs.sorted().map { .cancel(id: CancelID.retry($0)) } + [pollingEffect]
                )
            case let .removeItemFromDownloading(id):
                state.downloads.removeValue(forKey: id)
                return .none
            case let .updateProgressInDownloading(id, progress):
                state.downloads[id]?.current = progress
                return .none
            case let .cacheDownloadFailed(id):
                guard state.downloads[id]?.phase == .downloading else { return .none }
                state.downloads[id]?.phase = .failed
                return .none
            case let .retryCache(id):
                guard state.downloads[id]?.phase == .failed else {
                    return .none
                }
                state.downloads[id]?.phase = .retrying
                return .run { send in
                    let extraction = try await ArchiveExtraction.extractForReading(id: id, using: service)
                    guard !extraction.pages.isEmpty else {
                        await send(.retryCacheFailed(id, String(localized: "error.page.empty")))
                        return
                    }
                    guard try database.existCache(id) else {
                        return
                    }
                    try await cacheDownloadService.cachePages(archiveId: id, pages: extraction.pages)
                    await send(.retryCacheFinished(id))
                } catch: { error, send in
                    await send(.retryCacheFailed(id, error.localizedDescription))
                }
                .cancellable(id: CancelID.retry(id), cancelInFlight: true)
            case let .retryCacheFinished(id):
                guard state.downloads[id]?.phase == .retrying else { return .none }
                state.downloads[id]?.phase = .downloading
                return progressPollingEffect(state.pollableDownloads)
            case let .retryCacheFailed(id, message):
                guard state.downloads[id]?.phase == .retrying else { return .none }
                state.downloads[id]?.phase = .failed
                return .run { _ in
                    await notificationBanner.showError(message)
                }
            case let .removeCache(id):
                return .merge(
                    .cancel(id: CancelID.retry(id)),
                    .run { send in
                        await removeCache(id: id, send: send)
                    }
                )
            case let .removeCacheSucceeded(id):
                state.archives.remove(id: id)
                state.selected.remove(id)
                state.downloads.removeValue(forKey: id)
                return .merge(
                    .cancel(id: CancelID.retry(id)),
                    progressPollingEffect(state.pollableDownloads)
                )
            case let .removeCacheFailed(id):
                if state.downloads[id]?.phase == .retrying {
                    state.downloads[id]?.phase = .failed
                }
                return .none
            default:
                return .none
            }
        }
        .forEach(\.archives, action: \.grid) {
            GridFeature()
        }
    }

    private func progressPollingEffect(_ downloads: [String: DownloadState]) -> Effect<Action> {
        guard !downloads.isEmpty else {
            return .cancel(id: CancelID.progressPolling)
        }
        return .run { send in
            var inProgress = downloads
            while !inProgress.isEmpty {
                let activeIDs = await cacheDownloadService.activeCacheDownloadIDs()
                for (id, download) in inProgress {
                    if let updated = try await pollDownload(
                        id: id,
                        download: download,
                        isActive: activeIDs.contains(id),
                        send: send
                    ) {
                        inProgress[id] = updated
                    } else {
                        inProgress.removeValue(forKey: id)
                    }
                }
                guard !inProgress.isEmpty else {
                    return
                }
                try await clock.sleep(for: .seconds(2))
            }
        }
        .cancellable(id: CancelID.progressPolling, cancelInFlight: true)
    }

    private func pollDownload(
        id: String,
        download: DownloadState,
        isActive: Bool,
        send: Send<Action>
    ) async throws -> DownloadState? {
        let cacheFolder = PageStorage.cachePath!
            .appendingPathComponent(id, conformingTo: .folder)
        let downloadedPages = imageService.storedPageNumbers(
            folderUrl: cacheFolder, totalPages: download.total
        ).count
        if !isActive {
            try await finalizeSettledDownload(
                id: id,
                download: download,
                cacheFolder: cacheFolder,
                downloadedPages: downloadedPages,
                send: send
            )
            return nil
        }

        // Cap active progress below total so retrying over a corrupt file does not jump to N/N before settling.
        let activeProgress = min(downloadedPages, max(download.total - 1, 0))
        var updated = download
        if activeProgress != download.current {
            updated.current = activeProgress
            await send(.updateProgressInDownloading(id, activeProgress))
        }
        return updated
    }

    private func finalizeSettledDownload(
        id: String,
        download: DownloadState,
        cacheFolder: URL,
        downloadedPages: Int,
        send: Send<Action>
    ) async throws {
        var resolvedPages = downloadedPages
        if downloadedPages == download.total && download.total > 0 {
            resolvedPages = imageService.validStoredPageNumbers(
                folderUrl: cacheFolder, totalPages: download.total
            ).count
            try Task.checkCancellation()
            if resolvedPages == download.total {
                do {
                    _ = try database.updateCached(id)
                    await send(.removeItemFromDownloading(id))
                } catch {
                    await send(.cacheDownloadFailed(id))
                    await notificationBanner.showError(error.localizedDescription)
                }
                return
            }
        }
        if resolvedPages != download.current {
            await send(.updateProgressInDownloading(id, resolvedPages))
        }
        await send(.cacheDownloadFailed(id))
    }

    private func removeCache(id: String, send: Send<Action>) async {
        do {
            let deleted = try await cacheDownloadService.removeCachedArchive(
                archiveId: id,
                database: database
            )
            guard deleted else {
                await send(.removeCacheFailed(id))
                await notificationBanner.showError(String(localized: "archive.cache.remove.failed"))
                return
            }
            await send(.removeCacheSucceeded(id))
        } catch {
            logger.error("failed to remove archive cache, id=\(id) \(error)")
            await send(.removeCacheFailed(id))
            await notificationBanner.showError(error.localizedDescription)
        }
    }
}

struct CacheView: View {
    let store: StoreOf<CacheFeature>

    let columns = [
        GridItem(.adaptive(minimum: 160), spacing: 20, alignment: .top)
    ]

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns) {
                ForEach(
                    store.scope(\.archives, action: \.grid),
                    id: \.state.id
                ) { gridStore in
                    let inProgress = store.downloads[gridStore.id] != nil
                    grid(gridStore: gridStore, inProgress: inProgress)
                }
            }
            .padding(.horizontal)
        }
    }

    private func contextMenu(
        gridStore: StoreOf<GridFeature>,
        inProgress: Bool
    ) -> some View {
        Group {
            Button {
                openReader(gridStore: gridStore, fromStart: true)
            } label: {
                Label("archive.read.fromStart", systemImage: "arrow.left.to.line.compact")
            }
            .disabled(inProgress)
            Button {
                store.send(.removeCache(gridStore.state.id))
            } label: {
                Label("archive.cache.remove", systemImage: "trash")
            }
        }
    }

    private func openReader(gridStore: StoreOf<GridFeature>, fromStart: Bool = false) {
        store.send(.openReader(archiveId: gridStore.archive.id, fromStart: fromStart))
    }

    private func grid(
        gridStore: StoreOf<GridFeature>,
        inProgress: Bool
    ) -> some View {
        return ArchiveGridV2(store: gridStore)
            .overlay {
                inProgress ?
                RoundedRectangle(cornerRadius: 8)
                    .foregroundStyle(Color.black.opacity(0.5))
                    .overlay {
                        downloadProgress(id: gridStore.id)
                        .progressViewStyle(.linear)
                        .padding(.horizontal, 10)
                    }
                : nil
            }
            .contextMenu {
                if !store.isSelecting {
                    contextMenu(gridStore: gridStore, inProgress: inProgress)
                }
            }
            .overlay(alignment: .topTrailing) {
                if store.isSelecting {
                    Image(systemName: store.selected.contains(gridStore.id) ? "checkmark.circle.fill" : "circle")
                        .font(.largeTitle)
                        .foregroundStyle(.white, Color.accentColor)
                        .padding(8)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityAddTraits(store.selected.contains(gridStore.id) ? [.isSelected, .isButton] : .isButton)
            .onTapGesture {
                if store.isSelecting {
                    store.send(.toggleSelection(gridStore.id))
                } else if !inProgress {
                    openReader(gridStore: gridStore)
                }
            }
    }
    @ViewBuilder
    private func downloadProgress(id: String) -> some View {
        if let download = store.downloads[id] {
            VStack(spacing: 8) {
                ProgressView(value: download.total > 0 ? Double(download.current) / Double(download.total) : 0) {
                    EmptyView()
                } currentValueLabel: {
                    Text(String(format: "%d / %d", download.current, download.total))
                        .fontWeight(.bold)
                        .font(.caption)
                }
                .tint(.white)
                switch download.phase {
                case .downloading:
                    EmptyView()
                case .failed:
                    Text("archive.cache.download.failed")
                        .font(.caption)
                    Button("settings.host.upload.retry") {
                        store.send(.retryCache(id))
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.isSelecting)
                case .retrying:
                    Text("archive.cache.retrying")
                        .font(.caption)
                }
            }
            .foregroundStyle(.white)
        }
    }

}
