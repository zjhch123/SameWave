import AppKit
import Observation
import SwiftUI

/// Controls the native floating subtitle `NSPanel`, supporting click-through lock,
/// show-on-all-Spaces, hover controls, and global/local `⌘⇧L` unlock so the user is never stuck.
@MainActor
@Observable
final class FloatingSubtitlePanelController {
    private(set) var isVisible = false
    private var panel: NSPanel?
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?

    let coordinator: CaptureCoordinator
    let settings: EngineSettings
    private let onShowMainWindow: () -> Void

    init(
        coordinator: CaptureCoordinator,
        settings: EngineSettings,
        onShowMainWindow: @escaping () -> Void
    ) {
        self.coordinator = coordinator
        self.settings = settings
        self.onShowMainWindow = onShowMainWindow
        if !isVisible && settings.overlayClickThrough {
            settings.overlayClickThrough = false
        }
    }

    func toggle() {
        if isVisible {
            hide()
        } else {
            show()
        }
    }

    func show() {
        if panel == nil {
            createPanel()
        }
        applyWindowBehavior()
        panel?.orderFrontRegardless()
        isVisible = true
        installKeyMonitors()
    }

    func hide() {
        panel?.orderOut(nil)
        isVisible = false
        removeKeyMonitors()
        if settings.overlayClickThrough {
            settings.overlayClickThrough = false
            applyNonSharingWindowBehavior()
        }
    }

    func close() {
        hide()
        if let panel {
            panel.setFrameAutosaveName("")
            panel.contentView = nil
            panel.close()
            self.panel = nil
        }
    }

    func setClickThrough(_ locked: Bool) {
        settings.overlayClickThrough = locked
        applyWindowBehavior()
    }

    func toggleClickThrough() {
        setClickThrough(!settings.overlayClickThrough)
    }

    var panelSharingType: NSWindow.SharingType? {
        panel?.sharingType
    }

    var panelFrame: NSRect? {
        panel?.frame
    }

    var panelFrameAutosaveName: NSWindow.FrameAutosaveName? {
        panel?.frameAutosaveName
    }

    var panelIgnoresMouseEvents: Bool? {
        panel?.ignoresMouseEvents
    }

    func applyWindowBehavior() {
        guard let panel else { return }
        let desiredSharing: NSWindow.SharingType = settings.overlayHideFromScreenSharing ? .none : .readOnly
        panel.sharingType = desiredSharing
        // macOS 26 treats `NSWindow.SharingType.none` as a one-way latch per CGSWindowID:
        // `.readOnly -> .none` applies in-place, while `.none -> .readOnly` is ignored until
        // a fresh panel is created. Recreate only when AppKit rejects the transition, preserving
        // exact frame, autosave name, and visibility so the user never loses window position.
        if panel.sharingType != desiredSharing {
            let savedFrame = panel.frame
            let wasVisible = panel.isVisible
            // Release the autosave name before closing so AppKit accepts it on the replacement panel.
            panel.setFrameAutosaveName("")
            panel.contentView = nil
            panel.orderOut(nil)
            panel.close()
            self.panel = nil
            createPanel(initialFrame: savedFrame)
            applyNonSharingWindowBehavior()
            if wasVisible {
                self.panel?.orderFrontRegardless()
            }
            return
        }
        applyNonSharingWindowBehavior()
    }

    private func applyNonSharingWindowBehavior() {
        guard let panel else { return }
        panel.ignoresMouseEvents = settings.overlayClickThrough
        panel.isMovableByWindowBackground = !settings.overlayClickThrough
        panel.hasShadow = settings.overlayOpacity > 0.05
        if settings.overlayAllSpaces {
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        } else {
            panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        }
    }

    private func createPanel(initialFrame: NSRect? = nil) {
        let initialRect: NSRect
        if let initialFrame {
            initialRect = initialFrame
        } else if let screen = NSScreen.main {
            let visible = screen.visibleFrame
            let width = min(840.0, visible.width - 80)
            let height = 228.0
            initialRect = NSRect(
                x: visible.midX - width / 2,
                y: visible.minY + 48,
                width: width,
                height: height
            )
        } else {
            initialRect = NSRect(x: 200, y: 120, width: 800, height: 228)
        }

        let panel = NSPanel(
            contentRect: initialRect,
            styleMask: [.nonactivatingPanel, .borderless, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.title = String(localized: "Floating Subtitles")
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = settings.overlayOpacity > 0.05
        panel.sharingType = settings.overlayHideFromScreenSharing ? .none : .readOnly
        panel.hidesOnDeactivate = false
        panel.minSize = NSSize(width: 440, height: 132)
        panel.isReleasedWhenClosed = false
        panel.setFrameAutosaveName("SameWaveFloatingSubtitlesFrame")
        if let initialFrame {
            panel.setFrame(initialFrame, display: false)
        }

        let rootView = FloatingSubtitleView(
            coordinator: coordinator,
            settings: settings,
            onApplyWindowBehavior: { [weak self] in self?.applyWindowBehavior() },
            onLockClickThrough: { [weak self] in self?.setClickThrough(true) },
            onReturnToMainWindow: { [weak self] in self?.onShowMainWindow() },
            onClose: { [weak self] in self?.hide() }
        )
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView = hostingView
        self.panel = panel
    }

    private func installKeyMonitors() {
        removeKeyMonitors()
        // ⌘⇧L unlocks or toggles click-through even when another app is frontmost (global)
        // or when SameWave is active (local).
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "l" {
                Task { @MainActor [weak self] in
                    guard let self, self.isVisible, self.settings.overlayClickThrough else { return }
                    self.setClickThrough(false)
                }
            }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "l" {
                Task { @MainActor [weak self] in
                    guard let self, self.isVisible else { return }
                    self.toggleClickThrough()
                }
                return nil
            }
            return event
        }
    }

    private func removeKeyMonitors() {
        if let globalKeyMonitor {
            NSEvent.removeMonitor(globalKeyMonitor)
            self.globalKeyMonitor = nil
        }
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
    }
}
