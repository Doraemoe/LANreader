import ComposableArchitecture
import SwiftUI
import UIKit

@Reducer public struct FeedbackFeature: Sendable {
    @ObservableState
    public struct State: Equatable, Sendable {
        var category: FeedbackCategory = .bug
        var title = ""
        var description = ""
        var metadata = FeedbackMetadata()
        var isAppAttestSupported = false
        var hasLoadedEnvironment = false
        var isSubmitting = false
        var errorMessage = ""
        var submittedResult: FeedbackSubmissionResult?
        var copiedIssueLink = false

        static let titleLengthRange = 3...120
        static let descriptionLengthRange = 5...4000

        var trimmedTitle: String {
            title.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var trimmedDescription: String {
            description.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var canSubmit: Bool {
            !isSubmitting
                && Self.titleLengthRange.contains(trimmedTitle.count)
                && Self.descriptionLengthRange.contains(trimmedDescription.count)
        }
    }

    public enum Action: Equatable, BindableAction {
        case binding(BindingAction<State>)
        case onAppear
        case environmentLoaded(isSupported: Bool, metadata: FeedbackMetadata)
        case submitTapped
        case submitSucceeded(FeedbackSubmissionResult)
        case submitFailed(String)
        case openGitHubFallbackTapped
        case openSubmittedIssueTapped
        case copyIssueLinkTapped
        case doneTapped
    }

    @Dependency(\.feedbackService) var feedbackService
    @Dependency(\.feedbackEnvironment) var feedbackEnvironment
    @Dependency(\.lanraragiService) var lanraragiService
    @Dependency(\.openURL) var openURL
    @Dependency(\.dismiss) var dismiss

    public var body: some ReducerOf<Self> {
        BindingReducer()

        Reduce { state, action in
            switch action {
            case .onAppear:
                let isSupported = feedbackService.isSupported
                return .run { send in
                    let serverVersion = await lanraragiService.serverVersion
                    let metadata = await feedbackEnvironment.load(serverVersion)
                    await send(.environmentLoaded(isSupported: isSupported, metadata: metadata))
                }
            case let .environmentLoaded(isSupported, metadata):
                state.isAppAttestSupported = isSupported
                state.metadata = metadata
                state.hasLoadedEnvironment = true
                return .none
            case .submitTapped:
                guard state.canSubmit else {
                    return .none
                }
                state.isSubmitting = true
                state.errorMessage = ""
                let draft = FeedbackDraft(
                    category: state.category,
                    title: state.trimmedTitle,
                    description: state.trimmedDescription,
                    metadata: state.metadata
                )
                return .run { send in
                    do {
                        let result = try await feedbackService.submit(draft)
                        await send(.submitSucceeded(result))
                    } catch let error as FeedbackError {
                        await send(.submitFailed(error.localizedMessage))
                    } catch {
                        await send(.submitFailed(error.localizedDescription))
                    }
                }
            case let .submitSucceeded(result):
                state.isSubmitting = false
                state.submittedResult = result
                state.errorMessage = ""
                return .none
            case let .submitFailed(message):
                state.isSubmitting = false
                state.errorMessage = message
                return .none
            case .openGitHubFallbackTapped:
                let url = FeedbackEnvironment.makeGitHubIssueURL(
                    category: state.isAppAttestSupported ? state.category : nil,
                    title: state.title,
                    description: state.description,
                    metadata: state.metadata
                )
                return .run { _ in
                    await openURL(url)
                }
            case .openSubmittedIssueTapped:
                guard let urlString = state.submittedResult?.issueUrl,
                      let url = URL(string: urlString) else {
                    return .none
                }
                return .run { _ in
                    await openURL(url)
                }
            case .copyIssueLinkTapped:
                guard let urlString = state.submittedResult?.issueUrl else {
                    return .none
                }
                state.copiedIssueLink = true
                return .run { _ in
                    await MainActor.run {
                        UIPasteboard.general.string = urlString
                    }
                }
            case .doneTapped:
                return .run { _ in
                    await dismiss()
                }
            case .binding:
                return .none
            }
        }
    }
}

struct FeedbackView: View {
    @Bindable var store: StoreOf<FeedbackFeature>

    var body: some View {
        Form {
            if let result = store.submittedResult {
                submittedSection(result)
            } else if !store.hasLoadedEnvironment {
                Section {
                    HStack {
                        Spacer()
                        ProgressView()
                        Spacer()
                    }
                }
            } else if store.isAppAttestSupported {
                supportedFormSections
            } else {
                unsupportedSections
            }
        }
        .task {
            store.send(.onAppear)
        }
    }

    @ViewBuilder
    private func submittedSection(_ result: FeedbackSubmissionResult) -> some View {
        Section {
            VStack(spacing: 12) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.largeTitle)
                    .foregroundStyle(.green)
                Text("feedback.submitted.title")
                    .font(.title3)
                    .bold()
                Text("feedback.submitted.issueNumber \(result.issueNumber)")
                    .foregroundStyle(.secondary)
                Text("feedback.submitted.subtitle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }

        submittedActionsSection

        Section {
            Button("feedback.submitted.done") {
                store.send(.doneTapped)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var submittedActionsSection: some View {
        Section {
            Button {
                store.send(.openSubmittedIssueTapped)
            } label: {
                HStack {
                    Text("feedback.submitted.viewOnGitHub")
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .foregroundStyle(.secondary)
                        .font(.footnote)
                }
            }

            Button {
                store.send(.copyIssueLinkTapped)
            } label: {
                HStack {
                    Text(
                        store.copiedIssueLink
                            ? "feedback.submitted.copied"
                            : "feedback.submitted.copyLink"
                    )
                    Spacer()
                    Image(systemName: store.copiedIssueLink ? "checkmark" : "doc.on.doc")
                        .foregroundStyle(store.copiedIssueLink ? .green : .secondary)
                        .font(.footnote)
                }
            }
        }
    }

    @ViewBuilder
    private var supportedFormSections: some View {
        Section(header: Text("feedback.category")) {
            Picker("feedback.category", selection: $store.category) {
                Text("feedback.category.bug")
                    .tag(FeedbackCategory.bug)
                Text("feedback.category.feature")
                    .tag(FeedbackCategory.feature)
            }
            .pickerStyle(.segmented)
        }

        Section(
            header: Text("feedback.details"),
            footer: Text("feedback.privacy.notice")
        ) {
            HStack {
                TextField(titlePlaceholder, text: $store.title)
                if store.trimmedTitle.count > FeedbackFeature.State.titleLengthRange.upperBound {
                    characterCount(store.trimmedTitle.count, limit: FeedbackFeature.State.titleLengthRange.upperBound)
                }
            }
            VStack(alignment: .trailing, spacing: 4) {
                ZStack(alignment: .topLeading) {
                    if store.description.isEmpty {
                        Text(descriptionPlaceholder)
                            .foregroundStyle(Color(.placeholderText))
                            .padding(.top, 8)
                            .padding(.leading, 4)
                            .allowsHitTesting(false)
                    }
                    TextEditor(text: $store.description)
                        .frame(minHeight: 140)
                }
                characterCount(
                    store.trimmedDescription.count,
                    limit: FeedbackFeature.State.descriptionLengthRange.upperBound
                )
            }
        }

        environmentSection

        if !store.errorMessage.isEmpty {
            errorSection
        }

        submitSection

        Section {
            Button {
                store.send(.openGitHubFallbackTapped)
            } label: {
                HStack {
                    Text("feedback.github.instead")
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .foregroundStyle(.secondary)
                        .font(.footnote)
                }
            }
        }
    }

    private var titlePlaceholder: LocalizedStringKey {
        store.category == .bug
            ? "feedback.title.bug.placeholder"
            : "feedback.title.feature.placeholder"
    }

    private var descriptionPlaceholder: LocalizedStringKey {
        store.category == .bug
            ? "feedback.description.bug.placeholder"
            : "feedback.description.feature.placeholder"
    }

    private func characterCount(_ count: Int, limit: Int) -> some View {
        Text(verbatim: "\(count)/\(limit)")
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(count > limit ? .red : .secondary)
    }

    private var errorSection: some View {
        Section {
            Text(store.errorMessage)
                .foregroundStyle(.red)
                .font(.footnote)
        }
    }

    private var submitSection: some View {
        Section {
            Button {
                store.send(.submitTapped)
            } label: {
                HStack {
                    Spacer()
                    if store.isSubmitting {
                        ProgressView()
                    } else {
                        Text("feedback.submit")
                            .font(.headline)
                    }
                    Spacer()
                }
            }
            .disabled(!store.canSubmit)
        }
    }

    @ViewBuilder
    private var unsupportedSections: some View {
        Section(
            header: Text("feedback.unsupported.title"),
            footer: Text("feedback.privacy.notice")
        ) {
            Text("feedback.unsupported.message")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }

        environmentSection

        Section {
            Button {
                store.send(.openGitHubFallbackTapped)
            } label: {
                HStack {
                    Text("feedback.github.open")
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .foregroundStyle(.secondary)
                        .font(.footnote)
                }
            }
        }
    }

    private var environmentSection: some View {
        Section(
            header: Text("feedback.environment"),
            footer: Text("feedback.environment.footer")
        ) {
            if let appVersion = store.metadata.appVersion, !appVersion.isEmpty {
                let displayVersion = if let build = store.metadata.buildNumber, !build.isEmpty {
                    "\(appVersion) (\(build))"
                } else {
                    appVersion
                }
                LabeledContent("feedback.environment.appVersion", value: displayVersion)
            }
            if let osVersion = store.metadata.osVersion, !osVersion.isEmpty {
                LabeledContent("feedback.environment.os", value: osVersion)
            }
            if let deviceModel = store.metadata.deviceModel, !deviceModel.isEmpty {
                LabeledContent("feedback.environment.device", value: deviceModel)
            }
            if let serverVersion = store.metadata.serverVersion, !serverVersion.isEmpty {
                LabeledContent("feedback.environment.server", value: serverVersion)
            }
        }
    }
}
