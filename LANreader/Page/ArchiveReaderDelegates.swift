import ComposableArchitecture
import OrderedCollections

extension ArchiveReaderFeature {
    func loadStampsIfNeeded(state: State) -> Effect<Action> {
        guard state.shouldShowStamps,
              !state.stamp.loading,
              !state.stamp.loaded,
              !state.pages.isEmpty else {
            return .none
        }
        var ids = OrderedSet<String>()
        if let currentPage = state.currentPage, !currentPage.cached {
            ids.append(currentPage.sourceArchiveId)
        }
        for page in state.pages where !page.cached {
            ids.append(page.sourceArchiveId)
        }
        guard !ids.isEmpty else { return .none }
        return .send(.stamp(.loadStamps(Array(ids))))
    }

    func handleCreateStampRequested(
        pageId: String,
        position: ArchiveStampPosition,
        state: State
    ) -> Effect<Action> {
        guard state.canUseStamps,
              let page = state.pages[id: pageId],
              !page.cached,
              case .loaded(_, awaitingSiblingReload: false) = page.loadState else {
            return .none
        }
        let target = StampCreationTarget(
            sourceArchiveId: page.sourceArchiveId,
            sourcePageNumber: page.sourcePageNumber,
            position: position
        )
        return .send(.stamp(.creationRequested(target: target)))
    }

    func handleEditStampRequested(
        pageId: String,
        stamp: ArchiveStamp,
        state: State
    ) -> Effect<Action> {
        guard state.canUseStamps,
              let page = state.pages[id: pageId],
              !page.cached,
              let stampId = stamp.id,
              !stampId.isEmpty,
              page.stamps.contains(where: { $0.id == stampId }) else {
            return .none
        }
        let target = StampEditingTarget(
            stampId: stampId,
            sourceArchiveId: page.sourceArchiveId,
            sourcePageNumber: page.sourcePageNumber
        )
        return .send(.stamp(.editingRequested(target: target, content: stamp.content)))
    }

    func handleAddChapterTapped(state: State) -> Effect<Action> {
        guard state.canAddChapter, let page = state.currentPage else { return .none }
        let target = ChapterMutationTarget(
            readerArchiveId: state.currentArchiveId,
            readerPageNumber: page.pageNumber,
            sourceArchiveId: page.sourceArchiveId,
            sourcePageNumber: page.sourcePageNumber
        )
        return .send(.chapter(.creationRequested(target: target)))
    }

    func handleEditChapterTapped(_ pageNumber: Int, state: State) -> Effect<Action> {
        guard state.editableChapterPages.contains(pageNumber),
              let chapter = state.chapters.first(where: { $0.page == pageNumber }),
              let page = state.pages.first(where: { $0.pageNumber == pageNumber }) else {
            return .none
        }
        let target = ChapterMutationTarget(
            readerArchiveId: state.currentArchiveId,
            readerPageNumber: pageNumber,
            sourceArchiveId: page.sourceArchiveId,
            sourcePageNumber: page.sourcePageNumber
        )
        return .send(.chapter(.editingRequested(target: target, title: chapter.name)))
    }

    func handleStampDelegate(
        _ action: ReaderStampFeature.Action.Delegate,
        state: inout State
    ) -> Effect<Action> {
        switch action {
        case let .pageStampsLoaded(sourceArchiveId, sourcePageNumber, stamps):
            applyPageStamps(
                sourceArchiveId: sourceArchiveId,
                sourcePageNumber: sourcePageNumber,
                stamps: stamps,
                state: &state
            )
            return .none
        case let .created(target, stamp, refreshedStamps):
            return applyCreatedStamp(target: target, stamp: stamp, refreshedStamps: refreshedStamps, state: &state)
        case let .updated(target, content):
            applyUpdatedStamp(target: target, content: content, state: &state)
            return .none
        case let .deleted(target):
            applyDeletedStamp(target: target, state: &state)
            return .none
        case let .errorOccurred(message):
            return presentError(message, state: &state)
        }
    }

    private func applyPageStamps(
        sourceArchiveId: String,
        sourcePageNumber: Int,
        stamps: [ArchiveStamp],
        state: inout State
    ) {
        for pageId in state.pages.ids {
            guard let page = state.pages[id: pageId],
                  page.sourceArchiveId == sourceArchiveId,
                  page.sourcePageNumber == sourcePageNumber else {
                continue
            }
            state.pages[id: pageId]?.stamps = stamps
        }
    }

    private func applyCreatedStamp(
        target: StampCreationTarget,
        stamp: ArchiveStamp,
        refreshedStamps: [ArchiveStamp]?,
        state: inout State
    ) -> Effect<Action> {
        let matchingPageIds = state.pages.compactMap { page in
            page.sourceArchiveId == target.sourceArchiveId
                && page.sourcePageNumber == target.sourcePageNumber
                ? page.id
                : nil
        }
        guard !matchingPageIds.isEmpty else { return .none }
        for pageId in matchingPageIds {
            if let refreshedStamps {
                state.pages[id: pageId]?.stamps = refreshedStamps
            } else if state.pages[id: pageId]?.stamps.contains(stamp) == false {
                state.pages[id: pageId]?.stamps.append(stamp)
            }
        }
        state.$showStamps.withLock { $0 = true }
        return loadStampsIfNeeded(state: state)
    }

    private func applyUpdatedStamp(
        target: StampEditingTarget,
        content: String,
        state: inout State
    ) {
        for pageId in state.pages.ids {
            guard let page = state.pages[id: pageId],
                  page.sourceArchiveId == target.sourceArchiveId,
                  page.sourcePageNumber == target.sourcePageNumber,
                  let index = page.stamps.firstIndex(where: { $0.id == target.stampId }) else {
                continue
            }
            let stamp = page.stamps[index]
            state.pages[id: pageId]?.stamps[index] = ArchiveStamp(
                id: stamp.id,
                position: stamp.position,
                content: content
            )
        }
    }

    private func applyDeletedStamp(
        target: StampEditingTarget,
        state: inout State
    ) {
        for pageId in state.pages.ids {
            guard let page = state.pages[id: pageId],
                  page.sourceArchiveId == target.sourceArchiveId,
                  page.sourcePageNumber == target.sourcePageNumber else {
                continue
            }
            state.pages[id: pageId]?.stamps.removeAll { $0.id == target.stampId }
        }
    }

    func handleChapterDelegate(
        _ action: ReaderChapterFeature.Action.Delegate,
        state: inout State
    ) -> Effect<Action> {
        switch action {
        case let .saved(target, title):
            applySavedChapter(target: target, title: title, state: &state)
            return .none
        case let .deleted(target):
            applyDeletedChapter(target: target, state: &state)
            return .none
        case let .errorOccurred(message):
            return presentError(message, state: &state)
        }
    }

    private func applySavedChapter(
        target: ChapterMutationTarget,
        title: String,
        state: inout State
    ) {
        guard let archive = state.allArchives[id: target.readerArchiveId] else { return }
        let chapters = ReaderChapterFeature.chaptersBySaving(
            title,
            at: target.readerPageNumber,
            in: archive.wrappedValue.toc ?? []
        )
        archive.withLock { $0.toc = chapters }
        if state.currentTankoubonDetails?.id == target.readerArchiveId {
            state.currentTankoubonDetails?.toc = chapters
            state.currentTankoubonDetails?.automaticChapterPages.remove(target.readerPageNumber)
        }
    }

    private func applyDeletedChapter(
        target: ChapterMutationTarget,
        state: inout State
    ) {
        guard let archive = state.allArchives[id: target.readerArchiveId] else { return }
        let result = ReaderChapterFeature.applyChapterDeletion(
            at: target.readerPageNumber,
            chapters: archive.wrappedValue.toc ?? [],
            defaultChapters: state.currentTankoubonDetails?.defaultChapters ?? []
        )
        if state.currentTankoubonDetails?.id == target.readerArchiveId {
            if let restoredPage = result.restoredDefaultPage {
                state.currentTankoubonDetails?.automaticChapterPages.insert(restoredPage)
            }
            state.currentTankoubonDetails?.toc = result.chapters.isEmpty ? nil : result.chapters
        }
        archive.withLock { $0.toc = result.chapters.isEmpty ? nil : result.chapters }
    }
}
