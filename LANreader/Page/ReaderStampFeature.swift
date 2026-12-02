import ComposableArchitecture
import Foundation
import Logging

public struct StampCreationTarget: Equatable, Sendable {
    let sourceArchiveId: String
    let sourcePageNumber: Int
    let position: ArchiveStampPosition
}

public struct StampEditingTarget: Equatable, Sendable {
    let stampId: String
    let sourceArchiveId: String
    let sourcePageNumber: Int
}

private enum StampLoadOutcome {
    case loaded
    case failed
    case stopped
}

@Reducer public struct ReaderStampFeature: Sendable {
    private let logger = Logger(label: "ReaderStampFeature")

    @ObservableState
    public struct State: Equatable, Sendable {
        var creationTarget: StampCreationTarget?
        var comment = ""
        var editingTarget: StampEditingTarget?
        var editText = ""
        var requestInFlight = false
        var supported: Bool?
        var loading = false
        var loaded = false

        public init() {}

        mutating func resetTransientState() {
            creationTarget = nil
            comment = ""
            editingTarget = nil
            editText = ""
            requestInFlight = false
            loading = false
            loaded = false
        }
    }

    public enum Action: Equatable {
        case supportResolved(Bool?)
        case loadStamps([String])
        case pageStampsLoaded(sourceArchiveId: String, sourcePageNumber: Int, stamps: [ArchiveStamp])
        case stampsLoadFinished(succeeded: Bool)
        case creationRequested(target: StampCreationTarget)
        case commentChanged(String)
        case cancelCreation
        case confirmCreation
        case created(target: StampCreationTarget, stamp: ArchiveStamp, refreshedStamps: [ArchiveStamp]?)
        case creationFailed(target: StampCreationTarget, content: String)
        case editingRequested(target: StampEditingTarget, content: String)
        case editTextChanged(String)
        case cancelEditing
        case confirmEditing
        case confirmDeletion
        case updated(target: StampEditingTarget, content: String)
        case updateFailed(target: StampEditingTarget, content: String)
        case deleted(target: StampEditingTarget)
        case deleteFailed(target: StampEditingTarget, content: String)
        case delegate(Delegate)

        @CasePathable
        public enum Delegate: Equatable, Sendable {
            case pageStampsLoaded(sourceArchiveId: String, sourcePageNumber: Int, stamps: [ArchiveStamp])
            case created(target: StampCreationTarget, stamp: ArchiveStamp, refreshedStamps: [ArchiveStamp]?)
            case updated(target: StampEditingTarget, content: String)
            case deleted(target: StampEditingTarget)
            case errorOccurred(String)
        }
    }

    @Dependency(\.lanraragiService) var service

    public enum CancelId: Sendable {
        case loading
        case creation
        case mutation
    }

    public static func cancelEffects<ParentAction>() -> Effect<ParentAction> {
        .merge(
            .cancel(id: CancelId.loading),
            .cancel(id: CancelId.creation),
            .cancel(id: CancelId.mutation)
        )
    }

    public init() {}

    public var body: some ReducerOf<Self> {
        Reduce { state, action in
            reduce(state: &state, action: action)
        }
    }
}

private extension ReaderStampFeature {
    func reduce(state: inout State, action: Action) -> Effect<Action> {
        switch action {
        case let .supportResolved(isSupported):
            state.supported = isSupported
            guard isSupported == false else { return .none }
            state.resetTransientState()
            return Self.cancelEffects()
        case let .loadStamps(archiveIds):
            return handleLoadStamps(archiveIds: archiveIds, state: &state)
        case let .pageStampsLoaded(sourceArchiveId, sourcePageNumber, stamps):
            guard state.supported != false else { return .none }
            return .send(
                .delegate(
                    .pageStampsLoaded(
                        sourceArchiveId: sourceArchiveId,
                        sourcePageNumber: sourcePageNumber,
                        stamps: stamps
                    )
                )
            )
        case let .stampsLoadFinished(succeeded):
            state.loading = false
            state.loaded = succeeded
            return .none
        case .creationRequested, .commentChanged, .cancelCreation, .confirmCreation,
             .created, .creationFailed:
            return reduceCreation(state: &state, action: action)
        case .editingRequested, .editTextChanged, .cancelEditing, .confirmEditing,
             .confirmDeletion, .updated, .updateFailed, .deleted, .deleteFailed:
            return reduceEditing(state: &state, action: action)
        case .delegate:
            return .none
        }
    }

    func handleLoadStamps(archiveIds: [String], state: inout State) -> Effect<Action> {
        guard state.supported != false, !state.loading, !state.loaded else { return .none }
        var seenIds = Set<String>()
        let uniqueIds = archiveIds.filter { seenIds.insert($0).inserted }
        guard !uniqueIds.isEmpty else { return .none }
        state.loading = true
        return .run { send in
            await loadAllArchiveStamps(archiveIds: uniqueIds, send: send)
        }
        .cancellable(id: CancelId.loading, cancelInFlight: true)
    }

    func loadAllArchiveStamps(archiveIds: [String], send: Send<Action>) async {
        var allSucceeded = true
        for archiveId in archiveIds {
            switch await loadArchiveStamps(archiveId: archiveId, send: send) {
            case .loaded:
                break
            case .failed:
                allSucceeded = false
            case .stopped:
                return
            }
        }
        guard !Task.isCancelled else { return }
        await send(.stampsLoadFinished(succeeded: allSucceeded))
    }

    func loadArchiveStamps(archiveId: String, send: Send<Action>) async -> StampLoadOutcome {
        let pages: Set<Int>
        do {
            pages = try await service.retrieveStampedPages(id: archiveId).value.pages
        } catch {
            return await handleLoadError(error, context: "archive=\(archiveId)", send: send)
        }
        var outcome: StampLoadOutcome = .loaded
        for page in pages.sorted() {
            do {
                let stamps = try await service.retrieveStamps(id: archiveId, page: page).value.result
                await send(.pageStampsLoaded(sourceArchiveId: archiveId, sourcePageNumber: page, stamps: stamps))
            } catch {
                let pageOutcome = await handleLoadError(
                    error,
                    context: "archive=\(archiveId) page=\(page)",
                    send: send
                )
                if pageOutcome == .stopped { return .stopped }
                outcome = .failed
            }
        }
        return outcome
    }

    func handleLoadError(_ error: Error, context: String, send: Send<Action>) async -> StampLoadOutcome {
        if error is CancellationError || Task.isCancelled {
            return .stopped
        }
        if error.asAFError?.responseCode == 404 {
            logger.warning("stamps endpoint unavailable. \(context)")
            await send(.supportResolved(false))
            return .stopped
        }
        logger.warning("failed to load stamps. \(context) \(error.localizedDescription)")
        return .failed
    }

    func reduceCreation(state: inout State, action: Action) -> Effect<Action> {
        switch action {
        case let .creationRequested(target):
            return handleCreationRequested(target: target, state: &state)
        case let .commentChanged(comment):
            state.comment = comment
            return .none
        case .cancelCreation:
            state.creationTarget = nil
            state.comment = ""
            return .none
        case .confirmCreation:
            return handleConfirmCreation(state: &state)
        case let .created(target, stamp, refreshedStamps):
            state.requestInFlight = false
            return .send(.delegate(.created(target: target, stamp: stamp, refreshedStamps: refreshedStamps)))
        case let .creationFailed(target, content):
            state.requestInFlight = false
            state.creationTarget = target
            state.comment = content
            return .send(.delegate(.errorOccurred(String(localized: "archive.reader.stamp.add.failed"))))
        default:
            return .none
        }
    }

    func reduceEditing(state: inout State, action: Action) -> Effect<Action> {
        switch action {
        case let .editingRequested(target, content):
            return handleEditingRequested(target: target, content: content, state: &state)
        case let .editTextChanged(content):
            state.editText = content
            return .none
        case .cancelEditing:
            state.editingTarget = nil
            state.editText = ""
            return .none
        case .confirmEditing:
            return handleConfirmEditing(state: &state)
        case .confirmDeletion:
            return handleConfirmDeletion(state: &state)
        case let .updated(target, content):
            state.requestInFlight = false
            return .send(.delegate(.updated(target: target, content: content)))
        case let .updateFailed(target, content):
            state.requestInFlight = false
            state.editingTarget = target
            state.editText = content
            return .send(.delegate(.errorOccurred(String(localized: "archive.reader.stamp.update.failed"))))
        case let .deleted(target):
            state.requestInFlight = false
            return .send(.delegate(.deleted(target: target)))
        case let .deleteFailed(target, content):
            state.requestInFlight = false
            state.editingTarget = target
            state.editText = content
            return .send(.delegate(.errorOccurred(String(localized: "archive.reader.stamp.delete.failed"))))
        default:
            return .none
        }
    }

    func handleCreationRequested(
        target: StampCreationTarget,
        state: inout State
    ) -> Effect<Action> {
        guard state.supported != false,
              !state.requestInFlight,
              state.editingTarget == nil else {
            return .none
        }
        state.creationTarget = target
        state.comment = ""
        return .none
    }

    func handleConfirmCreation(state: inout State) -> Effect<Action> {
        guard let target = state.creationTarget else { return .none }
        let draft = state.comment
        let content = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { return .none }
        state.creationTarget = nil
        state.comment = ""
        state.requestInFlight = true
        return .run { send in
            await performStampCreation(target: target, draft: draft, content: content, send: send)
        }
        .cancellable(id: CancelId.creation, cancelInFlight: true)
    }

    func performStampCreation(
        target: StampCreationTarget,
        draft: String,
        content: String,
        send: Send<Action>
    ) async {
        let logContext = "archive=\(target.sourceArchiveId) page=\(target.sourcePageNumber)"
        do {
            let response = try await service.addStamp(
                id: target.sourceArchiveId,
                page: target.sourcePageNumber,
                content: content,
                position: target.position.rawValue
            ).value
            guard response.success == 1 else {
                logger.warning("server rejected stamp creation. \(logContext)")
                await send(.creationFailed(target: target, content: draft))
                return
            }
            let stamp = ArchiveStamp(id: response.stampId, position: target.position.rawValue, content: content)
            let refreshedStamps = await fetchRefreshedStamps(target: target, logContext: logContext)
            await send(.created(target: target, stamp: stamp, refreshedStamps: refreshedStamps))
        } catch {
            if error is CancellationError || Task.isCancelled { return }
            logger.warning("failed to create stamp. \(logContext) \(error.localizedDescription)")
            await send(.creationFailed(target: target, content: draft))
        }
    }

    func fetchRefreshedStamps(target: StampCreationTarget, logContext: String) async -> [ArchiveStamp]? {
        do {
            return try await service.retrieveStamps(
                id: target.sourceArchiveId,
                page: target.sourcePageNumber
            ).value.result
        } catch {
            if error is CancellationError || Task.isCancelled { return nil }
            logger.warning("failed to refresh stamps after creation. \(logContext) \(error.localizedDescription)")
            return nil
        }
    }

    func handleEditingRequested(
        target: StampEditingTarget,
        content: String,
        state: inout State
    ) -> Effect<Action> {
        guard state.supported != false,
              !state.requestInFlight,
              state.creationTarget == nil else {
            return .none
        }
        state.editingTarget = target
        state.editText = content
        return .none
    }

    func handleConfirmEditing(state: inout State) -> Effect<Action> {
        guard let target = state.editingTarget else { return .none }
        let draft = state.editText
        let content = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { return .none }
        state.editingTarget = nil
        state.editText = ""
        state.requestInFlight = true
        return .run { send in
            do {
                let response = try await service.updateStamp(id: target.stampId, content: content).value
                guard response.success == 1 else {
                    logger.warning("server rejected stamp update. stamp=\(target.stampId)")
                    await send(.updateFailed(target: target, content: draft))
                    return
                }
                await send(.updated(target: target, content: content))
            } catch {
                if error is CancellationError || Task.isCancelled { return }
                logger.warning("failed to update stamp. stamp=\(target.stampId) \(error.localizedDescription)")
                await send(.updateFailed(target: target, content: draft))
            }
        }
        .cancellable(id: CancelId.mutation, cancelInFlight: true)
    }

    func handleConfirmDeletion(state: inout State) -> Effect<Action> {
        guard let target = state.editingTarget else { return .none }
        let content = state.editText
        state.editingTarget = nil
        state.editText = ""
        state.requestInFlight = true
        return .run { send in
            do {
                let response = try await service.deleteStamp(id: target.stampId).value
                guard response.success == 1 else {
                    logger.warning("server rejected stamp deletion. stamp=\(target.stampId)")
                    await send(.deleteFailed(target: target, content: content))
                    return
                }
                await send(.deleted(target: target))
            } catch {
                if error is CancellationError || Task.isCancelled { return }
                logger.warning("failed to delete stamp. stamp=\(target.stampId) \(error.localizedDescription)")
                await send(.deleteFailed(target: target, content: content))
            }
        }
        .cancellable(id: CancelId.mutation, cancelInFlight: true)
    }
}
