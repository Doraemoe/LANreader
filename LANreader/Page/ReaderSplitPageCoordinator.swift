import ComposableArchitecture
import Foundation

enum ReaderSplitPageCoordinator {
    static func preparePendingSplitMode(
        state: inout ArchiveReaderFeature.State,
        pageIndex: Int
    ) {
        guard state.splitImage,
              state.pages.indices.contains(pageIndex) else {
            return
        }
        let page = state.pages[pageIndex]
        guard page.pageMode == .normal else { return }
        if case .loaded = page.loadState { return }

        state.pages[pageIndex].pendingSplitMode = if pageIndex < state.currentPageIndex {
            PageMode.trailingSplitMode(priorityLeft: state.piorityLeft)
        } else {
            PageMode.preferredSplitMode(priorityLeft: state.piorityLeft)
        }
    }

    static func handleSplitResolution(
        id: PageFeature.State.ID,
        shouldDisplayAsSplitPages: Bool,
        state: inout ArchiveReaderFeature.State
    ) {
        guard state.pages[id: id] != nil else { return }
        if state.collectionScrolling {
            state.pendingSplitResolutions[id] = shouldDisplayAsSplitPages
            return
        }

        applySplitResolution(
            id: id,
            shouldDisplayAsSplitPages: shouldDisplayAsSplitPages,
            state: &state
        )
    }

    static func applyPendingSplitResolutions(state: inout ArchiveReaderFeature.State) {
        let pending = state.pendingSplitResolutions
        state.pendingSplitResolutions = [:]

        for pageId in state.pages.map(\.id) where pending[pageId] != nil {
            applySplitResolution(
                id: pageId,
                shouldDisplayAsSplitPages: pending[pageId] ?? false,
                state: &state
            )
        }
    }

    static func setSplitSiblingsAwaitingReload(
        _ awaiting: Bool,
        id: PageFeature.State.ID,
        state: inout ArchiveReaderFeature.State
    ) {
        guard let page = state.pages[id: id] else { return }
        let siblingIds = state.pages
            .filter { $0.pageId == page.pageId && $0.id != id && $0.pageMode.isSplitMode }
            .map(\.id)
        for siblingId in siblingIds {
            if case let .loaded(url, _) = state.pages[id: siblingId]?.loadState {
                state.pages[id: siblingId]?.loadState = .loaded(url, awaitingSiblingReload: awaiting)
            }
        }
    }

    private static func applySplitResolution(
        id: PageFeature.State.ID,
        shouldDisplayAsSplitPages: Bool,
        state: inout ArchiveReaderFeature.State
    ) {
        let visiblePageId = state.currentPage?.id

        guard shouldDisplayAsSplitPages,
              state.splitImage else {
            normalizePageDisplay(id: id, state: &state)
            preserveVisiblePage(id: visiblePageId, state: &state)
            return
        }

        applySplitPageDisplay(id: id, state: &state)
        preserveVisiblePage(id: visiblePageId, state: &state)
    }

    private static func applySplitPageDisplay(
        id: PageFeature.State.ID,
        state: inout ArchiveReaderFeature.State
    ) {
        guard var current = state.pages[id: id],
              let sourcePageIndex = state.pages.index(id: id) else {
            return
        }

        let splitMode = current.pageMode.isSplitMode
            ? current.pageMode
            : current.pendingSplitMode ?? PageMode.preferredSplitMode(priorityLeft: state.piorityLeft)
        let resolvedURL: URL? = if case let .loaded(url, _) = current.loadState { url } else { nil }
        current.pageMode = splitMode
        current.pendingSplitMode = nil
        current.loadState = .loaded(resolvedURL)
        state.pages[id: id] = current

        insertSplitSibling(
            for: current,
            sourceId: id,
            sourcePageIndex: sourcePageIndex,
            splitMode: splitMode,
            state: &state
        )
    }

    private static func insertSplitSibling(
        for current: PageFeature.State,
        sourceId: PageFeature.State.ID,
        sourcePageIndex: Int,
        splitMode: PageMode,
        state: inout ArchiveReaderFeature.State
    ) {
        guard let siblingMode = splitMode.splitSiblingMode else { return }
        if let existingSiblingId = state.pages.first(where: {
            $0.pageId == current.pageId && $0.id != sourceId
        })?.id,
           var sibling = state.pages[id: existingSiblingId] {
            sibling.pageMode = siblingMode
            sibling.pendingSplitMode = nil
            sibling.loadState = current.loadState
            sibling.imageAspectRatio = current.imageAspectRatio
            state.pages[id: existingSiblingId] = sibling
            return
        }

        var insertedPage = PageFeature.State(
            archiveId: state.currentArchiveId,
            pageId: current.pageId,
            pageNumber: current.pageNumber,
            sourceArchiveId: current.sourceArchiveId,
            sourcePageNumber: current.sourcePageNumber,
            pageMode: siblingMode,
            loadState: current.loadState,
            cached: current.cached
        )
        insertedPage.imageAspectRatio = current.imageAspectRatio
        insertedPage.stamps = current.stamps
        guard state.pages[id: insertedPage.id] == nil else { return }

        let leadingSplitMode = PageMode.preferredSplitMode(priorityLeft: state.piorityLeft)
        let insertAfterCurrent = splitMode == leadingSplitMode
        let insertedIndex = insertAfterCurrent ? sourcePageIndex + 1 : sourcePageIndex
        state.pages.insert(insertedPage, at: insertedIndex)
    }

    private static func normalizePageDisplay(
        id: PageFeature.State.ID,
        state: inout ArchiveReaderFeature.State
    ) {
        guard let current = state.pages[id: id] else { return }
        let canonicalId = "\(current.pageId)-\(PageMode.normal.identitySuffix)"
        let keepId = state.pages[id: canonicalId] == nil ? id : canonicalId
        let currentURL: URL? = if case let .loaded(url, _) = current.loadState { url } else { nil }
        let existingURL: URL? = if case let .loaded(url, _) = state.pages[id: keepId]?.loadState {
            url
        } else {
            nil
        }

        state.pages[id: keepId]?.pageMode = .normal
        state.pages[id: keepId]?.pendingSplitMode = nil
        state.pages[id: keepId]?.loadState = .loaded(currentURL ?? existingURL)
        if let imageAspectRatio = current.imageAspectRatio {
            state.pages[id: keepId]?.imageAspectRatio = imageAspectRatio
        }

        state.pages.removeAll {
            $0.pageId == current.pageId && $0.id != keepId
        }
    }

    private static func preserveVisiblePage(
        id visiblePageId: PageFeature.State.ID?,
        state: inout ArchiveReaderFeature.State
    ) {
        if let visiblePageId,
           let preservedIndex = state.pages.index(id: visiblePageId) {
            state.currentPageIndex = preservedIndex
        } else {
            state.currentPageIndex = ReaderPositioning.clampedPageIndex(
                state.currentPageIndex,
                pageCount: state.pages.count
            )
        }
    }
}
