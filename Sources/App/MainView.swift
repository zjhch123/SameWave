import SwiftUI

struct MainView: View {
    @Bindable var coordinator: CaptureCoordinator

    @State private var sidebarOpen = true
    @AppStorage("inspectorOpen") private var inspectorOpen = true
    @AppStorage("inspectorWidth") private var inspectorWidth: Double = 296

    var body: some View {
        HStack(spacing: 0) {
            if sidebarOpen {
                MeetingSidebar(coordinator: coordinator, selectedRecord: $coordinator.selectedHistoryRecord)
                    .frame(width: 248)
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }

            MeetingStage(
                coordinator: coordinator,
                sidebarOpen: $sidebarOpen,
                inspectorOpen: $inspectorOpen,
                selectedRecord: $coordinator.selectedHistoryRecord
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if inspectorOpen {
                Color.clear.frame(width: 1)
                InsightInspector(coordinator: coordinator)
                    .frame(width: inspectorWidth)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .overlay(alignment: .trailing) {
            if inspectorOpen {
                InspectorResizeHandle(width: $inspectorWidth, minWidth: 248, maxWidth: 620)
                    .offset(x: -inspectorWidth + 6)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SameWaveColors.canvas)
        .ignoresSafeArea(.container, edges: .top)
        .animation(.easeOut(duration: 0.2), value: sidebarOpen)
        .animation(.easeOut(duration: 0.2), value: inspectorOpen)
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
