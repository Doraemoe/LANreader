import ComposableArchitecture
import Foundation
import Logging

public struct ChapterMutationTarget: Equatable, Sendable {
    let readerArchiveId: String
    let readerPageNumber: Int
    let sourceArchiveId: String
    let sourcePageNumber: Int
}

@Reducer public struct ReaderChapterFeature: Sendable {
    private let logger = Logger(label: "ReaderChapterFeature")

    public enum MutationState: Equatable, Sendable {
        case idle
        case creating(target: ChapterMutationTarget, title: String)
        case editing(target: ChapterMutationTarget, title: String)
        case submitting

        var isDraftPresented: Bool {
            switch self {
            case .creating, .editing:
                return true
            case .idle, .submitting:
                return false
            }
        }

        var isEditing: Bool {
            if case .editing = self {
                return true
            }
            return false
        }

        var isSubmitting: Bool {
            self == .submitting
        }

        var title: String {
            switch self {
            case let .creating(_, title), let .editing(_, title):
                return title
            case .idle, .submitting:
                return ""
            }
        }

        var trimmedTitle: String {
            title.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    @ObservableState
    public struct State: Equatable, Sendable {
        var mutationsSupported: Bool?
        var mutation: MutationState = .idle

        public init() {}

        mutating func resetTransientState() {
            mutation = .idle
        }
    }

    public enum Action: Equatable {
        case mutationSupportResolved(Bool?)
        case creationRequested(target: ChapterMutationTarget)
        case editingRequested(target: ChapterMutationTarget, title: String)
        case titleChanged(String)
        case cancelMutation
        case confirmMutation
        case confirmDeletion
        case saved(target: ChapterMutationTarget, title: String)
        case saveFailed(target: ChapterMutationTarget, title: String, isEditing: Bool)
        case deleted(target: ChapterMutationTarget)
        case deleteFailed(target: ChapterMutationTarget, title: String)
        case delegate(Delegate)

        @CasePathable
        public enum Delegate: Equatable, Sendable {
            case saved(target: ChapterMutationTarget, title: String)
            case deleted(target: ChapterMutationTarget)
            case errorOccurred(String)
        }
    }

    @Dependency(\.lanraragiService) var service

    public enum CancelId: Sendable {
        case mutation
    }

    public static func cancelEffects<ParentAction>() -> Effect<ParentAction> {
        .cancel(id: CancelId.mutation)
    }

    static func editableChapterPages(
        archiveId: String,
        cached: Bool,
        mutationsSupported: Bool?,
        chapters: [ArchiveChapter],
        automaticChapterPages: Set<Int>?
    ) -> Set<Int> {
        guard !cached, mutationsSupported != false else { return [] }
        let chapterPages = Set(chapters.map(\.page))
        guard archiveId.isTankoubonArchiveId else { return chapterPages }
        guard let automaticChapterPages else { return [] }
        return chapterPages.subtracting(automaticChapterPages)
    }

    static func chaptersBySaving(
        _ title: String,
        at page: Int,
        in chapters: [ArchiveChapter]
    ) -> [ArchiveChapter] {
        var updated = chapters
        updated.removeAll { $0.page == page }
        updated.append(ArchiveChapter(name: title, page: page))
        updated.sort { $0.page < $1.page }
        return updated
    }

    static func applyChapterDeletion(
        at page: Int,
        chapters: [ArchiveChapter],
        defaultChapters: [ArchiveChapter]
    ) -> (chapters: [ArchiveChapter], restoredDefaultPage: Int?) {
        var updated = chapters
        updated.removeAll { $0.page == page }
        var restoredDefaultPage: Int?
        if let defaultChapter = defaultChapters.first(where: { $0.page == page }) {
            updated.append(defaultChapter)
            updated.sort { $0.page < $1.page }
            restoredDefaultPage = defaultChapter.page
        }
        return (updated, restoredDefaultPage)
    }

    public init() {}

    public var body: some ReducerOf<Self> {
        Reduce { state, action in
            reduce(state: &state, action: action)
        }
    }
}

private extension ReaderChapterFeature {
    func reduce(state: inout State, action: Action) -> Effect<Action> {
        switch action {
        case let .mutationSupportResolved(isSupported):
            state.mutationsSupported = isSupported
            guard isSupported == false else { return .none }
            state.resetTransientState()
            return Self.cancelEffects()
        case .creationRequested, .editingRequested, .titleChanged, .cancelMutation,
             .confirmMutation, .confirmDeletion:
            return reduceMutationDraft(state: &state, action: action)
        case .saved, .saveFailed, .deleted, .deleteFailed:
            return reduceMutationResult(state: &state, action: action)
        case .delegate:
            return .none
        }
    }

    func reduceMutationDraft(state: inout State, action: Action) -> Effect<Action> {
        switch action {
        case let .creationRequested(target):
            guard state.mutationsSupported != false, state.mutation == .idle else { return .none }
            state.mutation = .creating(target: target, title: "")
            return .none
        case let .editingRequested(target, title):
            guard state.mutationsSupported != false, state.mutation == .idle else { return .none }
            state.mutation = .editing(target: target, title: title)
            return .none
        case let .titleChanged(title):
            switch state.mutation {
            case let .creating(target, _):
                state.mutation = .creating(target: target, title: title)
            case let .editing(target, _):
                state.mutation = .editing(target: target, title: title)
            case .idle, .submitting:
                break
            }
            return .none
        case .cancelMutation:
            if state.mutation.isDraftPresented {
                state.mutation = .idle
            }
            return .none
        case .confirmMutation:
            return handleConfirmMutation(state: &state)
        case .confirmDeletion:
            return handleConfirmDeletion(state: &state)
        default:
            return .none
        }
    }

    func reduceMutationResult(state: inout State, action: Action) -> Effect<Action> {
        switch action {
        case let .saved(target, title):
            state.mutation = .idle
            return .send(.delegate(.saved(target: target, title: title)))
        case let .saveFailed(target, title, isEditing):
            state.mutation = isEditing
                ? .editing(target: target, title: title)
                : .creating(target: target, title: title)
            let message = isEditing
                ? String(localized: "archive.reader.chapter.edit.failed")
                : String(localized: "archive.reader.chapter.add.failed")
            return .send(.delegate(.errorOccurred(message)))
        case let .deleted(target):
            state.mutation = .idle
            return .send(.delegate(.deleted(target: target)))
        case let .deleteFailed(target, title):
            state.mutation = .editing(target: target, title: title)
            return .send(.delegate(.errorOccurred(String(localized: "archive.reader.chapter.delete.failed"))))
        default:
            return .none
        }
    }

    func handleConfirmMutation(state: inout State) -> Effect<Action> {
        let title = state.mutation.trimmedTitle
        guard !title.isEmpty else { return .none }
        let target: ChapterMutationTarget
        let draft: String
        let isEditing: Bool
        switch state.mutation {
        case let .creating(creationTarget, creationDraft):
            target = creationTarget
            draft = creationDraft
            isEditing = false
        case let .editing(editingTarget, editingDraft):
            target = editingTarget
            draft = editingDraft
            isEditing = true
        case .idle, .submitting:
            return .none
        }
        state.mutation = .submitting
        return .run { send in
            await performChapterSave(target: target, draft: draft, title: title, isEditing: isEditing, send: send)
        }
        .cancellable(id: CancelId.mutation, cancelInFlight: true)
    }

    func performChapterSave(
        target: ChapterMutationTarget,
        draft: String,
        title: String,
        isEditing: Bool,
        send: Send<Action>
    ) async {
        do {
            let response = try await service.addArchiveChapter(
                id: target.sourceArchiveId,
                page: target.sourcePageNumber,
                title: title
            )
            guard response.success == 1 else {
                await send(.saveFailed(target: target, title: draft, isEditing: isEditing))
                return
            }
            await send(.saved(target: target, title: title))
        } catch {
            if error is CancellationError || Task.isCancelled { return }
            let source = "\(target.sourceArchiveId):\(target.sourcePageNumber)"
            logger.warning("failed to save chapter. source=\(source) \(error.localizedDescription)")
            await send(.saveFailed(target: target, title: draft, isEditing: isEditing))
        }
    }

    func handleConfirmDeletion(state: inout State) -> Effect<Action> {
        guard case let .editing(target, title) = state.mutation else { return .none }
        state.mutation = .submitting
        return .run { send in
            await performChapterDeletion(target: target, title: title, send: send)
        }
        .cancellable(id: CancelId.mutation, cancelInFlight: true)
    }

    func performChapterDeletion(
        target: ChapterMutationTarget,
        title: String,
        send: Send<Action>
    ) async {
        do {
            let response = try await service.deleteArchiveChapter(
                id: target.sourceArchiveId,
                page: target.sourcePageNumber
            )
            guard response.success == 1 else {
                await send(.deleteFailed(target: target, title: title))
                return
            }
            await send(.deleted(target: target))
        } catch {
            if error is CancellationError || Task.isCancelled { return }
            let source = "\(target.sourceArchiveId):\(target.sourcePageNumber)"
            logger.warning("failed to delete chapter. source=\(source) \(error.localizedDescription)")
            await send(.deleteFailed(target: target, title: title))
        }
    }
}
