import Foundation

struct TranslationSettings: Equatable, Sendable {
    static let `default` = TranslationSettings()

    var url = ""
    var service: TranslatorModel = .none
    var targetLang: TargetLang = .CHS
    var unclipRatio = 2.3
    var boxThreshold = 0.7
    var maskDilationOffset = 30
    var detectionResolution: DetectionResolution = .res1536
    var textDetector: TextDetector = .default
    var renderTextDirection: TextDirection = .auto
    var inpaintingSize: InpainterSize = .size2048
    var inpainter: Inpainter = .lama_large

    static func load(from storage: UserDefaults) -> TranslationSettings {
        let defaults = Self.default
        let url = storage.string(forKey: SettingsKey.translationUrl) ?? defaults.url
        let service = storage.string(forKey: SettingsKey.translationService)
            .flatMap(TranslatorModel.init(rawValue:)) ?? defaults.service
        let targetLang = storage.string(forKey: SettingsKey.translationTarget)
            .flatMap(TargetLang.init(rawValue:)) ?? defaults.targetLang
        let unclipRatio = storage.object(forKey: SettingsKey.translationUnclipRatio) as? Double
            ?? defaults.unclipRatio
        let boxThreshold = storage.object(forKey: SettingsKey.translationBoxThreshold) as? Double
            ?? defaults.boxThreshold
        let maskDilationOffset = storage.object(forKey: SettingsKey.translationMaskDilationOffset) as? Int
            ?? defaults.maskDilationOffset
        let detectionResolution = (storage.object(forKey: SettingsKey.translationDetectionResolution) as? Int)
            .flatMap(DetectionResolution.init(rawValue:)) ?? defaults.detectionResolution
        let textDetector = storage.string(forKey: SettingsKey.translationTextDetector)
            .flatMap(TextDetector.init(rawValue:)) ?? defaults.textDetector
        let renderTextDirection = storage.string(forKey: SettingsKey.translationRenderTextDirection)
            .flatMap(TextDirection.init(rawValue:)) ?? defaults.renderTextDirection
        let inpaintingSize = (storage.object(forKey: SettingsKey.translationInpaintingSize) as? Int)
            .flatMap(InpainterSize.init(rawValue:)) ?? defaults.inpaintingSize
        let inpainter = storage.string(forKey: SettingsKey.translationInpainter)
            .flatMap(Inpainter.init(rawValue:)) ?? defaults.inpainter

        return TranslationSettings(
            url: url,
            service: service,
            targetLang: targetLang,
            unclipRatio: unclipRatio,
            boxThreshold: boxThreshold,
            maskDilationOffset: maskDilationOffset,
            detectionResolution: detectionResolution,
            textDetector: textDetector,
            renderTextDirection: renderTextDirection,
            inpaintingSize: inpaintingSize,
            inpainter: inpainter
        )
    }

    func toTranslatorConfig() -> TranslatorConfig {
        TranslatorConfig(
            detector: Detector(
                detector: textDetector,
                detectionSize: detectionResolution,
                boxThreshold: boxThreshold,
                unclipRatio: unclipRatio
            ),
            render: Render(direction: renderTextDirection),
            translator: Translator(
                translator: service,
                targetLang: targetLang
            ),
            inpainter: InpainterConfig(
                inpainter: inpainter,
                inpaintingSize: inpaintingSize
            ),
            maskDilationOffset: maskDilationOffset
        )
    }
}

struct TranslatorConfig: Encodable, Equatable, Sendable {
    let detector: Detector
    let render: Render
    let translator: Translator
    let inpainter: InpainterConfig
    let maskDilationOffset: Int
}

struct Translator: Encodable, Equatable, Sendable {
    let translator: TranslatorModel
    let targetLang: TargetLang
}

struct Detector: Encodable, Equatable, Sendable {
    let detector: TextDetector
    let detectionSize: DetectionResolution
    let boxThreshold: Double
    let unclipRatio: Double
}

struct InpainterConfig: Encodable, Equatable, Sendable {
    let inpainter: Inpainter
    let inpaintingSize: InpainterSize
}

struct Render: Encodable, Equatable, Sendable {
    let direction: TextDirection
}

enum TextDetector: String, CaseIterable, Encodable, Sendable {
    case `default`
    case ctd
    case paddle
}

enum DetectionResolution: Int, CaseIterable, Encodable, Sendable {
    case res1024 = 1024
    case res1536 = 1536
    case res2048 = 2048
    case res2560 = 2560
}

enum TextDirection: String, CaseIterable, Encodable, Sendable {
    case auto
    case horizontal
    case vertical
}

// swiftlint:disable identifier_name
enum Inpainter: String, CaseIterable, Encodable, Sendable {
    case `default`
    case lama_large
    case lama_mpe
    case sd
    case none
    case original
}

enum InpainterSize: Int, CaseIterable, Encodable, Sendable {
    case size516 = 516
    case size1024 = 1024
    case size2048 = 2048
    case size2560 = 2560
}

enum TranslatorModel: String, CaseIterable, Encodable, Sendable {
    case none
    case sakura
    case sugoi
    case chatgpt
    case deepseek
    case deepl
    case custom_openai
    case youdao
    case baidu
    case papago
    case caiyun
    case original
    case groq
    case offline
    case nllb
    case nllb_big
    case jparacrawl
    case jparacrawl_big
    case m2m100
    case m2m100_big
    case mbart50
    case qwen2
    case qwen2_big
}
// swiftlint:enable identifier_name

enum TargetLang: String, CaseIterable, Codable, Sendable {
    case CHS = "简体中文"                // Simplified Chinese
    case CHT = "繁體中文"                // Traditional Chinese
    case ENG = "English"               // English
    case CSY = "Čeština"               // Czech
    case NLD = "Nederlands"            // Dutch
    case FRA = "Français"              // French
    case DEU = "Deutsch"               // German
    case HUN = "Magyar"                // Hungarian
    case ITA = "Italiano"              // Italian
    case JPN = "日本語"                  // Japanese
    case KOR = "한국어"                   // Korean
    case PLK = "Polski"                // Polish
    case PTB = "Português (Brasil)"    // Portuguese (Brazilian)
    case ROM = "Română"                // Romanian
    case RUS = "Русский"               // Russian
    case ESP = "Español"               // Spanish
    case TRK = "Türkçe"                // Turkish
    case UKR = "Українська"             // Ukrainian
    case VIN = "Tiếng Việt"            // Vietnamese
    case ARA = "العربية"                // Arabic
    case SRP = "Српски"                // Serbian
    case HRV = "Hrvatski"              // Croatian
    case THA = "ไทย"                     // Thai
    case IND = "Bahasa Indonesia"      // Indonesian
    case FIL = "Filipino (Tagalog)"    // Filipino (Tagalog)

    // Custom encoding implementation
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(String(describing: self))
    }
}
