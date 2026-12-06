import ComposableArchitecture
import SwiftUI

@Reducer public struct TranslationConfigFeature {
    @ObservableState
    public struct State: Equatable {
        @Shared(.appStorage(SettingsKey.translationEnabled)) var translationEnabled = false
        @Shared(.appStorage(SettingsKey.translationUrl))
        var translationUrl = TranslationSettings.default.url
        @Shared(.appStorage(SettingsKey.translationService))
        var translationService: TranslatorModel = TranslationSettings.default.service
        @Shared(.appStorage(SettingsKey.translationTarget))
        var translationLanguage: TargetLang = TranslationSettings.default.targetLang
        @Shared(.appStorage(SettingsKey.translationUnclipRatio))
        var unclipRatio = TranslationSettings.default.unclipRatio
        @Shared(.appStorage(SettingsKey.translationBoxThreshold))
        var boxThreshold = TranslationSettings.default.boxThreshold
        @Shared(.appStorage(SettingsKey.translationMaskDilationOffset))
        var maskDilationOffset = TranslationSettings.default.maskDilationOffset
        @Shared(.appStorage(SettingsKey.translationDetectionResolution))
        var detectionResolution: DetectionResolution = TranslationSettings.default.detectionResolution
        @Shared(.appStorage(SettingsKey.translationTextDetector))
        var textDetector: TextDetector = TranslationSettings.default.textDetector
        @Shared(.appStorage(SettingsKey.translationRenderTextDirection))
        var renderTextDirection: TextDirection = TranslationSettings.default.renderTextDirection
        @Shared(.appStorage(SettingsKey.translationInpaintingSize))
        var inpaintingSize: InpainterSize = TranslationSettings.default.inpaintingSize
        @Shared(.appStorage(SettingsKey.translationInpainter))
        var inpainter: Inpainter = TranslationSettings.default.inpainter
    }
    public enum Action: BindableAction {
        case binding(BindingAction<State>)
    }

    public var body: some ReducerOf<Self> {
        BindingReducer()
    }
}

struct TranslationConfigView: View {
    @Bindable var store: StoreOf<TranslationConfigFeature>

    var body: some View {
        Form {
            Section {
                Text("settings.advanced.translation.intro")
                    .multilineTextAlignment(.leading)
                    .padding()
            }
            Section {
                Toggle("settings.advantaged.translation.enabled", isOn: Binding(store.$translationEnabled))
                    .padding()

                if store.translationEnabled {
                    TextField("settings.advantaged.translation.url", text: Binding(store.$translationUrl))
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .padding()

                    Picker("settings.advantaged.translation.service", selection: Binding(store.$translationService)) {
                        ForEach(TranslatorModel.allCases, id: \.self) { model in
                            Text(model.rawValue).tag(model)
                        }
                    }
                    .padding()

                    Picker("settings.advantaged.translation.language", selection: Binding(store.$translationLanguage)) {
                        ForEach(TargetLang.allCases, id: \.self) { language in
                            Text(language.rawValue).tag(language)
                        }
                    }
                    .padding()

                    Picker(
                        "settings.advantaged.translation.detectionResolution",
                        selection: Binding(store.$detectionResolution)
                    ) {
                        ForEach(DetectionResolution.allCases, id: \.self) { resolution in
                            Text("\(resolution.rawValue)").tag(resolution)
                        }
                    }
                    .padding()

                    Picker("settings.advantaged.translation.textDetector", selection: Binding(store.$textDetector)) {
                        ForEach(TextDetector.allCases, id: \.self) { detector in
                            Text(detector.rawValue).tag(detector)
                        }
                    }
                    .padding()

                    Picker(
                        "settings.advantaged.translation.renderTextDirection",
                        selection: Binding(store.$renderTextDirection)
                    ) {
                        ForEach(TextDirection.allCases, id: \.self) { direction in
                            Text(direction.rawValue).tag(direction)
                        }
                    }
                    .padding()

                    Picker(
                        "settings.advantaged.translation.inpaintingSize",
                        selection: Binding(store.$inpaintingSize)
                    ) {
                        ForEach(InpainterSize.allCases, id: \.self) { size in
                            Text("\(size.rawValue)").tag(size)
                        }
                    }
                    .padding()

                    Picker("settings.advantaged.translation.inpainter", selection: Binding(store.$inpainter)) {
                        ForEach(Inpainter.allCases, id: \.self) { inpainter in
                            Text(inpainter.rawValue).tag(inpainter)
                        }
                    }
                    .padding()

                    LabeledContent {
                        TextField(
                            "settings.advantaged.translation.unclipRatio",
                            value: Binding(store.$unclipRatio),
                            format: .number
                        )
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                    } label: {
                        Text("settings.advantaged.translation.unclipRatio")
                    }
                    .padding()

                    LabeledContent {
                        TextField(
                            "settings.advantaged.translation.boxThreshold",
                            value: Binding(store.$boxThreshold),
                            format: .number
                        )
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                    } label: {
                        Text("settings.advantaged.translation.boxThreshold")
                    }
                    .padding()

                    LabeledContent {
                        TextField(
                            "settings.advantaged.translation.maskDilationOffset",
                            value: Binding(store.$maskDilationOffset),
                            format: .number
                        )
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                    } label: {
                        Text("settings.advantaged.translation.maskDilationOffset")
                    }
                    .padding()
                }
            }
        }
    }
}
