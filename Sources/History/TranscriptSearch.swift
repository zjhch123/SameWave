import AppKit
import Observation
import SwiftUI

/// Pure UTF-16 range matching and highlighting for inline `⌘F` transcript search.
enum TranscriptSearchEngine {
    static func matchRanges(query: String, in text: String) -> [NSRange] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !text.isEmpty else { return [] }
        let nsText = text as NSString
        var ranges: [NSRange] = []
        var searchLocation = 0
        let length = nsText.length
        while searchLocation < length {
            let searchRange = NSRange(location: searchLocation, length: length - searchLocation)
            let found = nsText.range(
                of: trimmed,
                options: [.caseInsensitive, .diacriticInsensitive],
                range: searchRange
            )
            guard found.location != NSNotFound, found.length > 0 else { break }
            ranges.append(found)
            searchLocation = found.location + found.length
        }
        return ranges
    }

    @MainActor
    static func applyHighlights(
        to base: NSAttributedString,
        ranges: [NSRange],
        activeIndex: Int
    ) -> NSAttributedString {
        guard !ranges.isEmpty else { return base }
        let mutable = NSMutableAttributedString(attributedString: base)
        let matchColor = SameWaveColors.searchMatchFillNS
        let activeColor = SameWaveColors.searchActiveMatchFillNS
        for (index, range) in ranges.enumerated() where NSMaxRange(range) <= mutable.length {
            mutable.addAttribute(
                .backgroundColor,
                value: index == activeIndex ? activeColor : matchColor,
                range: range
            )
        }
        return mutable
    }

    static func matchingParagraphIDs<ID: Hashable>(
        query: String,
        in entries: [(id: ID, text: String)]
    ) -> [ID] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return entries.compactMap { entry in
            entry.text.range(of: trimmed, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                ? entry.id : nil
        }
    }
}

@MainActor
@Observable
final class TranscriptSearchState {
    var query = "" {
        didSet {
            if query != oldValue { activeIndex = 0 }
        }
    }
    var activeIndex = 0
    private(set) var matchCount = 0

    var hasActiveQuery: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var clampedActiveIndex: Int {
        guard matchCount > 0 else { return 0 }
        return min(max(0, activeIndex), matchCount - 1)
    }

    var countDisplayText: String {
        guard hasActiveQuery else { return "" }
        guard matchCount > 0 else { return String(localized: "No matches") }
        return "\(clampedActiveIndex + 1) / \(matchCount)"
    }

    func syncMatchCount(_ count: Int) {
        let normalized = max(0, count)
        if matchCount != normalized {
            matchCount = normalized
        }
        if normalized == 0 {
            activeIndex = 0
        } else if activeIndex >= normalized {
            activeIndex = normalized - 1
        }
    }

    func nextMatch() {
        guard matchCount > 0 else { return }
        activeIndex = (clampedActiveIndex + 1) % matchCount
    }

    func previousMatch() {
        guard matchCount > 0 else { return }
        activeIndex = (clampedActiveIndex - 1 + matchCount) % matchCount
    }

    func reset() {
        query = ""
        activeIndex = 0
        matchCount = 0
    }
}

struct TranscriptSearchBar: View {
    @Bindable var search: TranscriptSearchState
    let onDismiss: () -> Void
    @FocusState private var fieldFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(SameWaveColors.tertiaryText)

                TextField("Find in transcript…", text: $search.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .foregroundStyle(SameWaveColors.primaryText)
                    .focused($fieldFocused)
                    .onSubmit {
                        if NSEvent.modifierFlags.contains(.shift) {
                            search.previousMatch()
                        } else {
                            search.nextMatch()
                        }
                    }
                    .accessibilityIdentifier("transcriptSearch.field")

                if !search.query.isEmpty {
                    Button {
                        search.reset()
                        fieldFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(SameWaveColors.tertiaryText)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "Clear Search"))
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(SameWaveColors.cardInner)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(SameWaveColors.borderStrong, lineWidth: 0.75)
                    )
            )
            .frame(maxWidth: 320)

            if search.hasActiveQuery {
                Text(search.countDisplayText)
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(search.matchCount == 0 ? SameWaveColors.warning : SameWaveColors.secondaryText)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(
                        Capsule().fill(
                            search.matchCount == 0
                                ? SameWaveColors.warning.opacity(0.12)
                                : SameWaveColors.subtlePillFill
                        )
                    )
                    .accessibilityIdentifier("transcriptSearch.count")
            }

            HStack(spacing: 2) {
                Button {
                    search.previousMatch()
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(SameWaveColors.subtlePillFill))
                }
                .buttonStyle(.plain)
                .disabled(search.matchCount == 0)
                .foregroundStyle(search.matchCount == 0 ? SameWaveColors.tertiaryText.opacity(0.45) : SameWaveColors.primaryText)
                .help(String(localized: "Previous Match (⇧Return)"))
                .accessibilityLabel(String(localized: "Previous Match"))
                .accessibilityIdentifier("transcriptSearch.previous")

                Button {
                    search.nextMatch()
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(SameWaveColors.subtlePillFill))
                }
                .buttonStyle(.plain)
                .disabled(search.matchCount == 0)
                .foregroundStyle(search.matchCount == 0 ? SameWaveColors.tertiaryText.opacity(0.45) : SameWaveColors.primaryText)
                .help(String(localized: "Next Match (Return)"))
                .accessibilityLabel(String(localized: "Next Match"))
                .accessibilityIdentifier("transcriptSearch.next")
            }

            Spacer(minLength: 0)

            Button("Done") {
                onDismiss()
            }
            .controlSize(.small)
            .buttonStyle(.bordered)
            .help(String(localized: "Close Search (Esc)"))
            .accessibilityIdentifier("transcriptSearch.close")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(SameWaveColors.inspectorSurface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(SameWaveColors.borderSubtle).frame(height: 1)
        }
        .onAppear { fieldFocused = true }
        .onExitCommand { onDismiss() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcriptSearch.bar")
    }
}
