import Foundation
import Observation

enum AudioSourceMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case system
    case microphone
    case both

    var id: String { rawValue }

    var includesSystemAudio: Bool {
        self == .system || self == .both
    }

    var includesMicrophone: Bool {
        self == .microphone || self == .both
    }

    var localizedLabel: String {
        switch self {
        case .system: String(localized: "System Audio")
        case .microphone: String(localized: "Microphone")
        case .both: String(localized: "System + Microphone")
        }
    }
}

enum FinalTranslationMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case `continue`
    case refine

    var id: String { rawValue }

    var localizedLabel: String {
        switch self {
        case .continue: String(localized: "Continue (Keep Confirmed Text)")
        case .refine: String(localized: "Refine (Re-translate Full Sentence)")
        }
    }
}

enum OverlayLayout: String, CaseIterable, Codable, Identifiable, Sendable {
    case stacked
    case sideBySide

    var id: String { rawValue }

    var localizedLabel: String {
        switch self {
        case .stacked: String(localized: "Stacked")
        case .sideBySide: String(localized: "Side-by-Side")
        }
    }
}

struct AcousticParagraphConfig: Equatable, Sendable {
    var pauseSeconds: Double = 1.2
    var splitOnSpeaker: Bool = true
}

/// Auto-saving preferences for the local 5-model speech, diarization, translation,
/// and floating subtitle pipeline.
@MainActor
@Observable
final class EngineSettings {
    private let defaults: UserDefaults

    nonisolated static var defaultModelsDirectoryURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "SameWave/Models", directoryHint: .isDirectory)
    }

    nonisolated static var defaultLogsDirectoryURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "SameWave/Logs", directoryHint: .isDirectory)
    }

    // MARK: - General (Audio & Power)

    var audioSource: AudioSourceMode {
        didSet { defaults.set(audioSource.rawValue, forKey: Keys.audioSource) }
    }

    /// CoreAudio device UID; empty string follows the macOS default input device.
    var microphoneDeviceUID: String {
        didSet { defaults.set(microphoneDeviceUID, forKey: Keys.microphoneDeviceUID) }
    }

    var powerSavingMode: Bool {
        didSet { defaults.set(powerSavingMode, forKey: Keys.powerSavingMode) }
    }

    // MARK: - Subtitles, Diarization, Paragraphing & ASR

    var translateToChinese: Bool {
        didSet { defaults.set(translateToChinese, forKey: Keys.translateToChinese) }
    }

    var speakerLabelsEnabled: Bool {
        didSet { defaults.set(speakerLabelsEnabled, forKey: Keys.speakerLabelsEnabled) }
    }

    /// 0 means unlimited speakers.
    var maxSpeakers: Int {
        didSet {
            let clamped = max(0, min(16, maxSpeakers))
            if clamped != maxSpeakers { maxSpeakers = clamped; return }
            defaults.set(clamped, forKey: Keys.maxSpeakers)
        }
    }

    var newSpeakerThreshold: Double {
        didSet {
            let clamped = min(0.85, max(0.20, newSpeakerThreshold))
            if clamped != newSpeakerThreshold { newSpeakerThreshold = clamped; return }
            defaults.set(clamped, forKey: Keys.newSpeakerThreshold)
        }
    }

    var paragraphPauseSeconds: Double {
        didSet {
            let clamped = min(5.0, max(0.3, paragraphPauseSeconds))
            if clamped != paragraphPauseSeconds { paragraphPauseSeconds = clamped; return }
            defaults.set(clamped, forKey: Keys.paragraphPauseSeconds)
        }
    }

    var splitParagraphOnSpeakerChange: Bool {
        didSet { defaults.set(splitParagraphOnSpeakerChange, forKey: Keys.splitParagraphOnSpeakerChange) }
    }

    var asrDecodeIntervalSeconds: Double {
        didSet {
            let clamped = min(2.0, max(0.2, asrDecodeIntervalSeconds))
            if clamped != asrDecodeIntervalSeconds { asrDecodeIntervalSeconds = clamped; return }
            defaults.set(clamped, forKey: Keys.asrDecodeIntervalSeconds)
        }
    }

    var asrMinSilenceSeconds: Double {
        didSet {
            let clamped = min(2.0, max(0.2, asrMinSilenceSeconds))
            if clamped != asrMinSilenceSeconds { asrMinSilenceSeconds = clamped; return }
            defaults.set(clamped, forKey: Keys.asrMinSilenceSeconds)
        }
    }

    var latencyEventLogEnabled: Bool {
        didSet { defaults.set(latencyEventLogEnabled, forKey: Keys.latencyEventLogEnabled) }
    }

    // MARK: - Models & Translation Engine

    var modelsDirectoryPath: String {
        didSet { defaults.set(modelsDirectoryPath, forKey: Keys.modelsDirectoryPath) }
    }

    var draftTranslationEnabled: Bool {
        didSet { defaults.set(draftTranslationEnabled, forKey: Keys.draftTranslationEnabled) }
    }

    var commitModelFilename: String {
        didSet { defaults.set(commitModelFilename, forKey: Keys.commitModelFilename) }
    }

    var finalTranslationMode: FinalTranslationMode {
        didSet { defaults.set(finalTranslationMode.rawValue, forKey: Keys.finalTranslationMode) }
    }

    // MARK: - Floating Subtitle Overlay

    var overlayLayout: OverlayLayout {
        didSet { defaults.set(overlayLayout.rawValue, forKey: Keys.overlayLayout) }
    }

    var overlayShowEnglish: Bool {
        didSet { defaults.set(overlayShowEnglish, forKey: Keys.overlayShowEnglish) }
    }

    var overlayChineseFontSize: Double {
        didSet {
            let clamped = min(40, max(14, overlayChineseFontSize))
            if clamped != overlayChineseFontSize { overlayChineseFontSize = clamped; return }
            defaults.set(clamped, forKey: Keys.overlayChineseFontSize)
        }
    }

    var overlayEnglishFontSize: Double {
        didSet {
            let clamped = min(32, max(11, overlayEnglishFontSize))
            if clamped != overlayEnglishFontSize { overlayEnglishFontSize = clamped; return }
            defaults.set(clamped, forKey: Keys.overlayEnglishFontSize)
        }
    }

    var overlayOpacity: Double {
        didSet {
            let clamped = min(1.0, max(0.0, overlayOpacity))
            if clamped != overlayOpacity { overlayOpacity = clamped; return }
            defaults.set(clamped, forKey: Keys.overlayOpacity)
        }
    }

    var overlayShowSpeakerLabels: Bool {
        didSet { defaults.set(overlayShowSpeakerLabels, forKey: Keys.overlayShowSpeakerLabels) }
    }

    var overlayClickThrough: Bool {
        didSet { defaults.set(overlayClickThrough, forKey: Keys.overlayClickThrough) }
    }

    var overlayAllSpaces: Bool {
        didSet { defaults.set(overlayAllSpaces, forKey: Keys.overlayAllSpaces) }
    }

    // MARK: - Init

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let vadDefaults = VadChunkedConfig()
        let speakerDefaults = SpeakerTrackerConfig()
        let paragraphDefaults = AcousticParagraphConfig()

        audioSource = defaults.string(forKey: Keys.audioSource)
            .flatMap(AudioSourceMode.init(rawValue:)) ?? .both
        microphoneDeviceUID = defaults.string(forKey: Keys.microphoneDeviceUID) ?? ""
        powerSavingMode = defaults.object(forKey: Keys.powerSavingMode) as? Bool ?? false

        translateToChinese = defaults.object(forKey: Keys.translateToChinese) as? Bool ?? true
        speakerLabelsEnabled = defaults.object(forKey: Keys.speakerLabelsEnabled) as? Bool ?? true
        maxSpeakers = defaults.object(forKey: Keys.maxSpeakers) as? Int ?? speakerDefaults.maxSpeakers
        newSpeakerThreshold = defaults.object(forKey: Keys.newSpeakerThreshold) as? Double ?? Double(speakerDefaults.newSpeakerThreshold)
        paragraphPauseSeconds = defaults.object(forKey: Keys.paragraphPauseSeconds) as? Double ?? paragraphDefaults.pauseSeconds
        splitParagraphOnSpeakerChange = defaults.object(forKey: Keys.splitParagraphOnSpeakerChange) as? Bool ?? paragraphDefaults.splitOnSpeaker
        asrDecodeIntervalSeconds = defaults.object(forKey: Keys.asrDecodeIntervalSeconds) as? Double ?? vadDefaults.decodeIntervalSeconds
        asrMinSilenceSeconds = defaults.object(forKey: Keys.asrMinSilenceSeconds) as? Double ?? VadChunkedConfig.defaultMinSilenceSeconds
        latencyEventLogEnabled = defaults.object(forKey: Keys.latencyEventLogEnabled) as? Bool ?? false

        modelsDirectoryPath = defaults.string(forKey: Keys.modelsDirectoryPath)
            ?? Self.defaultModelsDirectoryURL.path
        draftTranslationEnabled = defaults.object(forKey: Keys.draftTranslationEnabled) as? Bool ?? true
        commitModelFilename = defaults.string(forKey: Keys.commitModelFilename) ?? ModelManifest.qwenFilename
        finalTranslationMode = defaults.string(forKey: Keys.finalTranslationMode)
            .flatMap(FinalTranslationMode.init(rawValue:)) ?? .continue

        overlayLayout = defaults.string(forKey: Keys.overlayLayout)
            .flatMap(OverlayLayout.init(rawValue:)) ?? .stacked
        overlayShowEnglish = defaults.object(forKey: Keys.overlayShowEnglish) as? Bool ?? true
        overlayChineseFontSize = defaults.object(forKey: Keys.overlayChineseFontSize) as? Double ?? 22
        overlayEnglishFontSize = defaults.object(forKey: Keys.overlayEnglishFontSize) as? Double ?? 15
        overlayOpacity = defaults.object(forKey: Keys.overlayOpacity) as? Double ?? 0.78
        overlayShowSpeakerLabels = defaults.object(forKey: Keys.overlayShowSpeakerLabels) as? Bool ?? true
        overlayClickThrough = defaults.object(forKey: Keys.overlayClickThrough) as? Bool ?? false
        overlayAllSpaces = defaults.object(forKey: Keys.overlayAllSpaces) as? Bool ?? true
    }

    // MARK: - Derived Configs

    /// Single source of truth for whether TitaNet diarization is required/loaded.
    var needsDiarization: Bool {
        audioSource.includesSystemAudio && speakerLabelsEnabled
    }

    var modelsDirectoryURL: URL {
        let expanded = (modelsDirectoryPath as NSString).expandingTildeInPath
        let trimmed = expanded.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return Self.defaultModelsDirectoryURL }
        return URL(fileURLWithPath: trimmed, isDirectory: true)
    }

    var vadChunkedConfig: VadChunkedConfig {
        var config = VadChunkedConfig()
        config.decodeIntervalSeconds = asrDecodeIntervalSeconds
        config.adaptiveInterval = powerSavingMode
        return config
    }

    var speakerTrackerConfig: SpeakerTrackerConfig {
        var config = SpeakerTrackerConfig()
        config.newSpeakerThreshold = Float(newSpeakerThreshold)
        config.maxSpeakers = maxSpeakers
        return config
    }

    var paragraphConfig: AcousticParagraphConfig {
        AcousticParagraphConfig(
            pauseSeconds: paragraphPauseSeconds,
            splitOnSpeaker: splitParagraphOnSpeakerChange
        )
    }

    var translationSchedulerConfig: TranslationSchedulerConfig {
        var config = TranslationSchedulerConfig()
        config.commitMinNewWords = powerSavingMode ? 5 : config.commitMinNewWords
        config.finalMode = finalTranslationMode
        config.contextSentences = powerSavingMode ? 1 : config.contextSentences
        return config
    }

    private enum Keys {
        static let audioSource = "engine.audioSource"
        static let microphoneDeviceUID = "engine.microphoneDeviceUID"
        static let powerSavingMode = "engine.powerSavingMode"

        static let translateToChinese = "engine.translateToChinese"
        static let speakerLabelsEnabled = "engine.speakerLabelsEnabled"
        static let maxSpeakers = "engine.maxSpeakers"
        static let newSpeakerThreshold = "engine.newSpeakerThreshold"
        static let paragraphPauseSeconds = "engine.paragraphPauseSeconds"
        static let splitParagraphOnSpeakerChange = "engine.splitParagraphOnSpeakerChange"
        static let asrDecodeIntervalSeconds = "engine.asrDecodeIntervalSeconds"
        static let asrMinSilenceSeconds = "engine.asrMinSilenceSeconds"
        static let latencyEventLogEnabled = "engine.latencyEventLogEnabled"

        static let modelsDirectoryPath = "engine.modelsDirectoryPath"
        static let draftTranslationEnabled = "engine.draftTranslationEnabled"
        static let commitModelFilename = "engine.commitModelFilename"
        static let finalTranslationMode = "engine.finalTranslationMode"

        static let overlayLayout = "engine.overlay.layout"
        static let overlayShowEnglish = "engine.overlay.showEnglish"
        static let overlayChineseFontSize = "engine.overlay.chineseFontSize"
        static let overlayEnglishFontSize = "engine.overlay.englishFontSize"
        static let overlayOpacity = "engine.overlay.opacity"
        static let overlayShowSpeakerLabels = "engine.overlay.showSpeakerLabels"
        static let overlayClickThrough = "engine.overlay.clickThrough"
        static let overlayAllSpaces = "engine.overlay.allSpaces"
    }
}
