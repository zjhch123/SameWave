import Foundation
import Observation
import SwiftUI

struct UndoToastItem: Identifiable, Equatable, Sendable {
    let id: UUID
    let message: String
    let canUndo: Bool
    let duration: TimeInterval
}

/// Manages non-blocking optimistic undo toasts. Any prior pending operation is
/// committed before replacing the active toast, on timeout, on explicit dismiss,
/// or on window/app teardown so deferred deletions never leak.
@MainActor
@Observable
final class UndoToastCenter {
    static let defaultUndoDuration: TimeInterval = 6.0
    static let defaultNoticeDuration: TimeInterval = 4.0

    private(set) var currentToast: UndoToastItem?
    var canUndo: Bool { currentToast?.canUndo == true && pendingUndo != nil }

    @ObservationIgnored private var pendingUndo: (@MainActor () throws -> Void)?
    @ObservationIgnored private var pendingCommit: (@MainActor () -> Void)?
    @ObservationIgnored private var timeoutTask: Task<Void, Never>?

    func enqueue(
        message: String,
        duration: TimeInterval = UndoToastCenter.defaultUndoDuration,
        onUndo: @escaping @MainActor () throws -> Void,
        onCommit: @escaping @MainActor () -> Void = {}
    ) {
        commitPending()
        let item = UndoToastItem(id: UUID(), message: message, canUndo: true, duration: duration)
        currentToast = item
        pendingUndo = onUndo
        pendingCommit = onCommit
        scheduleTimeout(for: item.id, duration: duration)
    }

    func showNotice(_ message: String, duration: TimeInterval = UndoToastCenter.defaultNoticeDuration) {
        commitPending()
        let item = UndoToastItem(id: UUID(), message: message, canUndo: false, duration: duration)
        currentToast = item
        scheduleTimeout(for: item.id, duration: duration)
    }

    @discardableResult
    func undo() -> Bool {
        guard let action = pendingUndo else { return false }
        timeoutTask?.cancel()
        timeoutTask = nil
        currentToast = nil
        pendingUndo = nil
        pendingCommit = nil
        do {
            try action()
            return true
        } catch {
            showNotice(error.localizedDescription)
            return false
        }
    }

    func commitPending() {
        timeoutTask?.cancel()
        timeoutTask = nil
        let commit = pendingCommit
        pendingCommit = nil
        pendingUndo = nil
        currentToast = nil
        commit?()
    }

    func dismiss() {
        commitPending()
    }

    private func scheduleTimeout(for id: UUID, duration: TimeInterval) {
        timeoutTask?.cancel()
        guard duration > 0 else { return }
        timeoutTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(duration))
            } catch {
                return
            }
            guard let self, self.currentToast?.id == id else { return }
            self.commitPending()
        }
    }
}

struct UndoToastView: View {
    let center: UndoToastCenter
    var bindsUndoShortcut: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if let toast = center.currentToast {
                HStack(spacing: 10) {
                    Image(systemName: toast.canUndo ? "arrow.uturn.backward.circle.fill" : "info.circle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(toast.canUndo ? SameWaveColors.accent : SameWaveColors.secondaryText)

                    Text(toast.message)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(SameWaveColors.primaryText)
                        .lineLimit(2)

                    if toast.canUndo {
                        Button {
                            center.undo()
                        } label: {
                            HStack(spacing: 5) {
                                Text("Undo")
                                    .font(.system(size: 12, weight: .semibold))
                                Text("⌘Z")
                                    .font(.system(size: 10, weight: .medium, design: .rounded))
                                    .opacity(0.75)
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(SameWaveColors.accent))
                        }
                        .buttonStyle(.plain)
                        .help(String(localized: "Undo (⌘Z)"))
                        .accessibilityLabel(String(localized: "Undo"))
                        .accessibilityIdentifier("toast.undoButton")
                        .background {
                            if bindsUndoShortcut {
                                Button("") { center.undo() }
                                    .keyboardShortcut("z", modifiers: .command)
                                    .opacity(0)
                                    .accessibilityHidden(true)
                            }
                        }
                    }

                    Button {
                        center.dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(SameWaveColors.tertiaryText)
                            .frame(width: 22, height: 22)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Dismiss"))
                    .accessibilityLabel(String(localized: "Dismiss"))
                    .accessibilityIdentifier("toast.dismissButton")
                }
                .padding(.leading, 14)
                .padding(.trailing, 8)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(
                            LinearGradient(
                                colors: [SameWaveColors.dockHighlightTop, SameWaveColors.dockHighlightBottom],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 1
                        )
                )
                .shadow(color: SameWaveColors.dockShadow, radius: 16, y: 6)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("toast.banner")
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.88), value: center.currentToast?.id)
    }
}
