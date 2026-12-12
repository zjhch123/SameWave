import Foundation
import Observation

@MainActor
@Observable
final class DefaultInsightSettings {
    private(set) var templates: [InsightTemplate] = []
    private(set) var loadError: String?
    private let defaults: UserDefaults
    static let storageKey = "insights.defaultTemplates"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        guard defaults.object(forKey: Self.storageKey) != nil else {
            templates = InsightTemplate.initialDefaults
            return
        }
        do {
            guard let data = defaults.data(forKey: Self.storageKey) else { throw SettingsError.invalidTemplates }
            let saved = try JSONDecoder().decode([InsightTemplate].self, from: data)
            try Self.validate(saved)
            templates = saved
        } catch {
            loadError = String(localized: "Could not read default insights: \(error.localizedDescription)")
        }
    }

    func templatesForNewMeeting() throws -> [InsightTemplate] {
        if let loadError { throw SettingsError.unreadable(loadError) }
        return templates
    }

    func save(_ template: InsightTemplate) throws {
        var updated = try templatesForNewMeeting()
        if let index = updated.firstIndex(where: { $0.id == template.id }) {
            updated[index] = template.normalized
        } else {
            updated.append(template.normalized)
        }
        try persist(updated)
    }

    func remove(id: UUID) throws {
        try persist(templatesForNewMeeting().filter { $0.id != id })
    }

    @discardableResult
    func removeWithSnapshot(id: UUID) throws -> (template: InsightTemplate, index: Int)? {
        var updated = try templatesForNewMeeting()
        guard let index = updated.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = updated.remove(at: index)
        try persist(updated)
        return (removed, index)
    }

    func restore(_ template: InsightTemplate, at index: Int) throws {
        var updated = try templatesForNewMeeting()
        guard !updated.contains(where: { $0.id == template.id }) else { return }
        let clamped = min(max(0, index), updated.count)
        updated.insert(template.normalized, at: clamped)
        try persist(updated)
    }

    func move(id: UUID, to index: Int) throws {
        var updated = try templatesForNewMeeting()
        guard let source = updated.firstIndex(where: { $0.id == id }), updated.indices.contains(index) else {
            throw SettingsError.invalidTemplates
        }
        updated.insert(updated.remove(at: source), at: index)
        try persist(updated)
    }

    /// Explicit recovery only; unreadable saved content is never overwritten on load.
    func reset() throws {
        try persist(InsightTemplate.initialDefaults)
    }

    private func persist(_ templates: [InsightTemplate]) throws {
        try Self.validate(templates)
        let data = try JSONEncoder().encode(templates)
        defaults.set(data, forKey: Self.storageKey)
        self.templates = templates
        loadError = nil
    }

    private static func validate(_ templates: [InsightTemplate]) throws {
        guard templates.allSatisfy(\.isValid), Set(templates.map(\.id)).count == templates.count else {
            throw SettingsError.invalidTemplates
        }
    }

    enum SettingsError: LocalizedError {
        case invalidTemplates
        case unreadable(String)

        var errorDescription: String? {
            switch self {
            case .invalidTemplates: String(localized: "Default insights contain invalid or duplicate entries.")
            case .unreadable(let message): message
            }
        }
    }
}
