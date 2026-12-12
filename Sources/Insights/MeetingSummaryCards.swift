import AppKit
import SwiftUI

/// Named parts are always expanded and share their parent's version selection.
struct MeetingSummaryCards: View {
    let summary: MeetingSummary?

    var body: some View {
        if let summary {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(summary.parts.enumerated()), id: \.element.id) { index, part in
                    MeetingSummaryPartCard(part: part, slot: index)
                }
            }
        } else {
            SummaryTopicsPreviewPills()
        }
    }
}

private struct MeetingSummaryPartCard: View {
    let part: MeetingSummary.Part
    let slot: Int
    @State private var isHovered = false
    @State private var copied = false

    private var accent: Color { InsightCardPalette.accent(slot) }

    private var copyText: String {
        let header = String(localized: String.LocalizationValue(part.title))
        let bullets = part.items.map { "• \($0)" }.joined(separator: "\n")
        return "\(header)\n\(bullets)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: part.symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(accent)
                    .frame(width: 20, height: 20)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(accent.opacity(0.14))
                    )
                Text(LocalizedStringKey(part.title))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(SameWaveColors.primaryText)
                Spacer(minLength: 4)
                if !part.items.isEmpty {
                    Button {
                        copyToPasteboard(copyText)
                        copied = true
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(1.5))
                            copied = false
                        }
                    } label: {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(copied ? SameWaveColors.success : SameWaveColors.secondaryText)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .opacity(isHovered || copied ? 1 : 0.28)
                    .help(String(localized: "Copy Section"))
                    .accessibilityLabel(String(localized: "Copy \(String(localized: String.LocalizationValue(part.title)))"))
                }
            }
            if part.items.isEmpty {
                Text(LocalizedStringKey(part.emptyMessage))
                    .font(.system(size: 12.5))
                    .foregroundStyle(SameWaveColors.secondaryText)
            } else {
                ForEach(Array(part.items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .top, spacing: 7) {
                        Text("•").foregroundStyle(accent.opacity(0.85))
                        Text(item)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .font(.system(size: 13))
        .lineSpacing(3)
        .foregroundStyle(SameWaveColors.primaryText)
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(InsightCardPalette.fill(slot))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(InsightCardPalette.border(slot), lineWidth: 1)
                )
        )
        .onHover { isHovered = $0 }
        .contextMenu {
            if !part.items.isEmpty {
                Button("Copy Section", systemImage: "doc.on.doc") {
                    copyToPasteboard(copyText)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(LocalizedStringKey(part.title))
    }

    private func copyToPasteboard(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
}

/// Compact topic chips showing what Meeting Insights extracts without empty-box noise.
struct SummaryTopicsPreviewPills: View {
    private let parts = MeetingSummary.empty.parts

    var body: some View {
        WrapChipsLayout(horizontalSpacing: 6, verticalSpacing: 6) {
            ForEach(Array(parts.enumerated()), id: \.element.id) { index, part in
                let accent = InsightCardPalette.accent(index)
                HStack(spacing: 5) {
                    Image(systemName: part.symbol)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(accent)
                    Text(LocalizedStringKey(part.title))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(SameWaveColors.secondaryText)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    Capsule()
                        .fill(InsightCardPalette.fill(index))
                        .overlay(Capsule().strokeBorder(InsightCardPalette.border(index), lineWidth: 0.75))
                )
            }
        }
    }
}

/// Calm shimmer skeleton for optimistic in-progress insight cards (respects Reduce Motion).
struct InsightShimmerPlaceholder: View {
    var lineCount: Int = 3
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    private let widths: [CGFloat] = [0.92, 0.78, 0.62, 0.85, 0.54]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(0..<max(1, lineCount), id: \.self) { index in
                GeometryReader { proxy in
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(pulse ? SameWaveColors.skeletonHighlight : SameWaveColors.skeletonFill)
                        .frame(width: max(48, proxy.size.width * widths[index % widths.count]), height: 10)
                }
                .frame(height: 10)
            }
        }
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 0.95).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
        .accessibilityHidden(true)
    }
}

/// Lightweight flow layout for compact preview chips.
private struct WrapChipsLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var widest: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            widest = max(widest, x + size.width)
            rowHeight = max(rowHeight, size.height)
            x += size.width + horizontalSpacing
        }
        return CGSize(width: min(maxWidth, widest), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            rowHeight = max(rowHeight, size.height)
            x += size.width + horizontalSpacing
        }
    }
}

extension InsightCardPalette {
    @MainActor static func fill(_ slot: Int) -> Color {
        switch slot % 5 {
        case 0:
            SameWaveColors.dynamic(
                light: NSColor(srgbRed: 0.945, green: 0.969, blue: 0.996, alpha: 1.0),
                dark:  NSColor(srgbRed: 0.118, green: 0.153, blue: 0.212, alpha: 1.0)
            )
        case 1:
            SameWaveColors.dynamic(
                light: NSColor(srgbRed: 0.965, green: 0.949, blue: 0.992, alpha: 1.0),
                dark:  NSColor(srgbRed: 0.149, green: 0.129, blue: 0.208, alpha: 1.0)
            )
        case 2:
            SameWaveColors.dynamic(
                light: NSColor(srgbRed: 0.933, green: 0.973, blue: 0.953, alpha: 1.0),
                dark:  NSColor(srgbRed: 0.110, green: 0.169, blue: 0.145, alpha: 1.0)
            )
        case 3:
            SameWaveColors.dynamic(
                light: NSColor(srgbRed: 0.988, green: 0.965, blue: 0.933, alpha: 1.0),
                dark:  NSColor(srgbRed: 0.180, green: 0.149, blue: 0.114, alpha: 1.0)
            )
        default:
            SameWaveColors.cardSurface
        }
    }

    @MainActor static func accent(_ slot: Int) -> Color {
        switch slot % 5 {
        case 0: SameWaveColors.accent
        case 1: SameWaveColors.speakerColor(for: .remote(label: "S5"))
        case 2: SameWaveColors.success
        case 3: SameWaveColors.warning
        default: SameWaveColors.speakerColor(for: .remote(label: "S2"))
        }
    }

    @MainActor static func border(_ slot: Int) -> Color {
        accent(slot).opacity(0.18)
    }
}

