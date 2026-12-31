import Foundation

public enum WhisperModelOption: String, CaseIterable, Identifiable, Codable, Sendable {
    case largeV3Turbo = "large-v3-v20240930_turbo"
    case largeV3TurboCompact = "large-v3-v20240930_626MB"
    case smallEnglish = "small.en"
    case baseEnglish = "base.en"
    case tinyEnglish = "tiny.en"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .largeV3Turbo:
            return "Large v3 Turbo"
        case .largeV3TurboCompact:
            return "Large v3 Turbo (Compact)"
        case .smallEnglish:
            return "Small (English)"
        case .baseEnglish:
            return "Base (English · Fast)"
        case .tinyEnglish:
            return "Tiny (English · Fastest)"
        }
    }

    public var subtitle: String {
        switch self {
        case .largeV3Turbo:
            return "Best accuracy & speed on Apple Silicon (~1.5 GB)"
        case .largeV3TurboCompact:
            return "High accuracy, smaller download (~626 MB)"
        case .smallEnglish:
            return "Lightweight English-only model (~240 MB)"
        case .baseEnglish:
            return "Low-latency English commands (~140 MB)"
        case .tinyEnglish:
            return "Instant English commands (~75 MB)"
        }
    }

    public var isEnglishOnly: Bool {
        rawValue.hasSuffix(".en")
    }

    public static let defaultOption: WhisperModelOption = .largeV3Turbo
    public static let defaultControlOption: WhisperModelOption = .baseEnglish

    public static var fastControlOptions: [WhisperModelOption] {
        [.tinyEnglish, .baseEnglish, .smallEnglish, .largeV3TurboCompact, .largeV3Turbo]
    }
}

public enum WhisperLanguageOption: String, CaseIterable, Identifiable, Codable, Sendable {
    case english = "en"
    case auto = "auto"
    case spanish = "es"
    case portuguese = "pt"

    public var id: String { rawValue }

    public var languageCode: String? {
        self == .auto ? nil : rawValue
    }

    public var displayName: String {
        switch self {
        case .english:
            return "English (Fast)"
        case .auto:
            return "Auto-detect"
        case .spanish:
            return "Spanish"
        case .portuguese:
            return "Portuguese"
        }
    }

    public static let defaultOption: WhisperLanguageOption = .english
}
