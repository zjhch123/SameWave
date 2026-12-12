import Foundation

/// Speaker identity for a transcript section:
/// - `.mine` = local microphone speaker (`You`)
/// - `.remote(label: nil)` = remote speaker before diarization confirmation or when diarization is off (`Speaker`)
/// - `.remote(label: "S1")` = diarized remote speaker (`S1`, `S2`, …)
enum Speaker: Hashable, Sendable {
    case mine
    case remote(label: String?)

    static let remote = Speaker.remote(label: nil)

    var isMine: Bool {
        if case .mine = self { return true }
        return false
    }

    var remoteLabel: String? {
        if case .remote(let label) = self { return label }
        return nil
    }

    var persistedValue: String {
        switch self {
        case .mine: "me"
        case .remote(let label):
            if let label = label?.trimmed, !label.isEmpty { label } else { "remote" }
        }
    }

    /// UI display label shown in live captions, history, and the floating subtitle window.
    var displayLabel: String {
        switch self {
        case .mine: String(localized: "You")
        case .remote(let label):
            if let label = label?.trimmed, !label.isEmpty { label } else { String(localized: "Speaker") }
        }
    }

    /// Stable English label used in prompts and Markdown exports.
    var exportLabel: String {
        switch self {
        case .mine: "Me"
        case .remote(let label):
            if let label = label?.trimmed, !label.isEmpty { label } else { "Other party" }
        }
    }

    init(persistedValue: String) {
        let trimmed = persistedValue.trimmed
        switch trimmed {
        case "me":
            self = .mine
        case "", "remote":
            self = .remote(label: nil)
        default:
            self = .remote(label: trimmed)
        }
    }
}

extension Speaker: Codable {
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self.init(persistedValue: raw)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(persistedValue)
    }
}

enum MeetingStatus: String, Codable, Sendable {
    case draft
    case recording
    case paused
    case ended
}

enum MeetingSessionState: Equatable, Sendable {
    case idle
    case starting
    case recording
    case pausing
    case paused
    case stopping

    var hasActiveSession: Bool { self != .idle }
    var acceptsCaptureControls: Bool { self == .recording || self == .paused }
}

enum ContentState: Sendable {
    case open
    case sealed
}

enum TranslationState: Sendable {
    case pending
    case translating
    case done
    case failed
}

struct Section: Identifiable, Equatable, Sendable {
    let id: Int
    var speaker: Speaker
    var segmentID: Int?
    /// Stream-clock speech onset / offset in seconds from meeting start, used for acoustic paragraphing.
    var startOffsetSec: Double?
    var endOffsetSec: Double?
    var contentState: ContentState = .open
    var translationState: TranslationState = .pending
    var committedSource: [String] = []
    var interimSource = ""
    /// Confirmed Chinese text (monotonically grows until final translation).
    var committedTarget = ""
    /// Unconfirmed Chinese tail (pending LLM output or Opus-MT draft before first commit).
    var pendingTarget = ""
    var targetText = ""
    /// Additive live/post-meeting AI refinement fields (originals remain untouched).
    var refinedSource: String? = nil
    var refinedTarget: String? = nil
    var startedAt = Date()

    var sourceText: String {
        TranscriptText.join(committedSource + [interimSource])
    }

    var committedSourceText: String {
        TranscriptText.join(committedSource)
    }

    var hasRefinement: Bool {
        refinedSource != nil || refinedTarget != nil
    }
}
