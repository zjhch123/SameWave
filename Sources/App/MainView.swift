import AppKit
import SwiftUI

struct MainView: View {
    @Bindable var coordinator: CaptureCoordinator

    @AppStorage("inspectorOpen") private var inspectorOpen = true
    @AppStorage("inspectorWidth") private var inspectorWidth: Double = 296
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var sidebarOpenBinding: Binding<Bool> {
        Binding(
            get: { coordinator.uiState.sidebarOpen },
            set: { coordinator.uiState.sidebarOpen = $0 }
        )
    }

    private var showsFloatingDock: Bool {
        coordinator.selectedHistoryRecord == nil && coordinator.workspaceRecord != nil
    }

    var body: some View {
        ZStack {
            HStack(spacing: 0) {
                if coordinator.uiState.sidebarOpen {
                    MeetingSidebar(coordinator: coordinator, selectedRecord: $coordinator.selectedHistoryRecord)
                        .frame(width: 248)
                        .transition(reduceMotion ? .opacity : .move(edge: .leading).combined(with: .opacity))
                }

                MeetingStage(
                    coordinator: coordinator,
                    sidebarOpen: sidebarOpenBinding,
                    inspectorOpen: $inspectorOpen,
                    selectedRecord: $coordinator.selectedHistoryRecord
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if inspectorOpen {
                    Color.clear.frame(width: 1)
                    InsightInspector(coordinator: coordinator)
                        .frame(width: inspectorWidth)
                        .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
                }
            }
            .overlay(alignment: .trailing) {
                if inspectorOpen {
                    InspectorResizeHandle(width: $inspectorWidth, minWidth: 248, maxWidth: 620)
                        .offset(x: -inspectorWidth + 6)
                }
            }

            // Floating non-blocking Undo Toast anchored safely above the dock when visible.
            VStack {
                Spacer()
                UndoToastView(center: coordinator.undoCenter)
                    .padding(.bottom, showsFloatingDock ? 84 : 22)
            }
            .allowsHitTesting(coordinator.undoCenter.currentToast != nil)
            .zIndex(15)

            if coordinator.uiState.isCommandPalettePresented {
                CommandPaletteView(
                    coordinator: coordinator,
                    inspectorOpen: $inspectorOpen,
                    onDismiss: { coordinator.uiState.closeCommandPalette() }
                )
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
                .zIndex(20)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SameWaveColors.canvas)
        .ignoresSafeArea(.container, edges: .top)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: coordinator.uiState.sidebarOpen)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: inspectorOpen)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: coordinator.uiState.isCommandPalettePresented)
        .onChange(of: coordinator.uiState.inspectorToggleToken) { _, _ in
            inspectorOpen.toggle()
        }
        .onChange(of: coordinator.uiState.inspectorRevealToken) { _, _ in
            if !inspectorOpen { inspectorOpen = true }
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "zZ"), phases: .down) { press in
            guard press.modifiers == .command, coordinator.undoCenter.canUndo else { return .ignored }
            // Preserve standard text editing undo when the focused text editor has undoable input.
            if let textView = NSApp.keyWindow?.firstResponder as? NSTextView,
               textView.isEditable,
               textView.undoManager?.canUndo == true {
                return .ignored
            }
            return coordinator.undoCenter.undo() ? .handled : .ignored
        }
        .onDisappear {
            coordinator.undoCenter.commitPending()
        }
    }
}

struct InspectorResizeHandle: View {
    @Binding var width: Double
    let minWidth: Double
    let maxWidth: Double
    @State private var startWidth: Double?
    @State private var isHovering = false

    var body: some View {
        Color.clear
            .frame(width: 10)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(isHovering || startWidth != nil ? SameWaveColors.accent.opacity(0.45) : SameWaveColors.borderSubtle)
                    .frame(width: isHovering || startWidth != nil ? 2 : 1)
                    .offset(x: isHovering || startWidth != nil ? 2.5 : 3)
                    .allowsHitTesting(false)
            }
            .onHover { isInside in
                guard isHovering != isInside else { return }
                isHovering = isInside
                if isInside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let base = startWidth ?? width
                        if startWidth == nil { startWidth = base }
                        width = min(maxWidth, max(minWidth, base - value.translation.width))
                    }
                    .onEnded { _ in startWidth = nil }
            )
            .onDisappear {
                if isHovering {
                    NSCursor.pop()
                    isHovering = false
                }
            }
    }
}
