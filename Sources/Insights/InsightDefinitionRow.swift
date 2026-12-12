import SwiftUI

struct InsightDefinitionRow: View {
    let template: InsightTemplate
    let canMoveUp: Bool
    let canMoveDown: Bool
    let moveUp: () -> Void
    let moveDown: () -> Void
    let edit: () -> Void
    let remove: () -> Void
    let moveToEnd: (UUID) -> Bool
    let drop: (UUID) -> Bool
    @State private var targeted = false
    @State private var endTargeted = false
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 12))
                .foregroundStyle(.tertiary)
                .padding(.vertical, 8)
                .draggable(template.id.uuidString)
                .help("Drag to reorder")
                .accessibilityLabel("Reorder \(template.title)")
            VStack(alignment: .leading, spacing: 3) {
                Text(template.title).lineLimit(2).help(template.title)
                Text("\(template.scope.label) · \(template.automaticallyUpdates ? String(localized: "Automatic") : String(localized: "Manual"))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            HStack(spacing: 8) {
                Button("Edit", action: edit)
                    .accessibilityLabel("Edit \(template.title)")
                    .accessibilityIdentifier("insight.edit.\(template.id)")
                Group {
                    Button("Move Up", systemImage: "chevron.up", action: moveUp)
                        .disabled(!canMoveUp)
                        .foregroundStyle(canMoveUp ? SameWaveColors.secondaryText : SameWaveColors.tertiaryText.opacity(0.4))
                        .accessibilityLabel("Move \(template.title) up")
                        .accessibilityIdentifier("insight.moveUp.\(template.id)")
                        .help("Move Up")
                    Button("Move Down", systemImage: "chevron.down", action: moveDown)
                        .disabled(!canMoveDown)
                        .foregroundStyle(canMoveDown ? SameWaveColors.secondaryText : SameWaveColors.tertiaryText.opacity(0.4))
                        .accessibilityLabel("Move \(template.title) down")
                        .accessibilityIdentifier("insight.moveDown.\(template.id)")
                        .help("Move Down")
                    Button("Remove Insight", systemImage: "trash", role: .destructive, action: remove)
                        .accessibilityLabel("Remove \(template.title)")
                        .accessibilityIdentifier("insight.remove.\(template.id)")
                        .help("Remove Insight")
                }
                .labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .fixedSize()
            .opacity(isHovered ? 1 : 0.78)
        }
        .padding(.vertical, 4)
        .padding(.bottom, canMoveDown ? 0 : 6)
        .accessibilityElement(children: .contain)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .overlay(alignment: .top) {
            if targeted { Rectangle().fill(SameWaveColors.accent).frame(height: 2) }
        }
        .dropDestination(for: String.self) { items, _ in
            guard items.count == 1, let id = items.first.flatMap(UUID.init(uuidString:)) else { return false }
            return drop(id)
        } isTargeted: { targeted = $0 }
        .overlay(alignment: .bottom) {
            if !canMoveDown {
                Color.clear.frame(height: 8).contentShape(Rectangle())
                    .overlay(alignment: .bottom) {
                        if endTargeted { Rectangle().fill(SameWaveColors.accent).frame(height: 2) }
                    }
                    .dropDestination(for: String.self) { items, _ in
                        guard items.count == 1, let id = items.first.flatMap(UUID.init(uuidString:)) else { return false }
                        return moveToEnd(id)
                    } isTargeted: { endTargeted = $0 }
            }
        }
    }
}

