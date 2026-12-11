import SwiftUI

struct DefaultInsightsSettingsView: View {
    let settings: DefaultInsightSettings
    @State private var editing: InsightTemplate?
    @State private var adding = false
    @State private var error: String?
    @State private var removal = InsightRemovalState()

    var body: some View {
        Form {
            SwiftUI.Section {
                if let loadError = settings.loadError {
                    Text(loadError).foregroundStyle(.red)
                    Text("Reset default insights to start with Meeting Overview.")
                        .foregroundStyle(.secondary)
                    Button("Reset Default Insights", role: .destructive) {
                        perform { try settings.reset() }
                    }
                } else if settings.templates.isEmpty {
                    LabeledContent {
                        EmptyView()
                    } label: {
                        Text("No default insights")
                        Text("You can still add insights in any meeting.")
                    }
                } else {
                    ForEach(Array(settings.templates.enumerated()), id: \.element.id) { index, template in
                        InsightDefinitionRow(template: template,
                            canMoveUp: index > 0, canMoveDown: index < settings.templates.count - 1,
                            moveUp: { perform { try settings.move(id: template.id, to: index - 1) } },
                            moveDown: { perform { try settings.move(id: template.id, to: index + 1) } },
                            edit: { editing = template },
                            remove: { removal.request(template) },
                            moveToEnd: { dropTemplate($0, before: nil) }) { id in
                                dropTemplate(id, before: template.id)
                        }
                    }
                }
                if let error { Text(error).foregroundStyle(.red) }
            } header: {
                HStack {
                    Text("Default Insights")
                    Spacer()
                    Button("Add Insight", systemImage: "plus") { adding = true }
                        .controlSize(.small)
                        .disabled(settings.loadError != nil)
                        .accessibilityIdentifier("defaultInsights.add")
                }
            } footer: {
                Text("Added to new meetings. Existing meetings stay unchanged.")
            }
        }
        .formStyle(.grouped)
        .sheet(item: $editing) { template in
            InsightDefinitionEditor(template: template, isDefault: true,
                onSave: { try settings.save($0) }, onRemove: { try settings.remove(id: template.id) })
        }
        .sheet(isPresented: $adding) {
            InsightDefinitionEditor(template: nil, isDefault: true, onSave: { try settings.save($0) })
        }
        .modifier(InsightRemovalConfirmation(state: $removal, isDefault: true,
            remove: { try settings.remove(id: $0.id) }, onError: { error = $0.localizedDescription }))
    }

    private func dropTemplate(_ id: UUID, before destination: UUID?) -> Bool {
        guard let source = settings.templates.firstIndex(where: { $0.id == id }), id != destination else { return false }
        let target = destination.flatMap { value in settings.templates.firstIndex { $0.id == value } } ?? settings.templates.count
        perform { try settings.move(id: id, to: target > source ? target - 1 : target) }
        return true
    }

    private func perform(_ operation: () throws -> Void) {
        do { try operation(); error = nil }
        catch { self.error = error.localizedDescription }
    }
}
