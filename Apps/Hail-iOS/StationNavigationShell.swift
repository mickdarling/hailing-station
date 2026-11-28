import HailCore
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Keeps capture mounted in the Mac detail column or over the iOS detail slot, which can disappear on compact iPad.
struct StationNavigationShell<Detail: View, Inspector: View, Dock: View>: View {
    @Environment(\.stationPalette) private var palette
    let state: StationNavigationState
    let idiom: StationNavigationIdiom
    var session: DestinationLabel?
    let send: (StationNavigationIntent) -> Void
    @ViewBuilder let detail: (StationSection) -> Detail
    @ViewBuilder let inspector: () -> Inspector
    @ViewBuilder let dock: (StationSection) -> Dock
    #if os(iOS)
    @State private var detailPath: [ShellDetailRoute] = []
    @Environment(\.horizontalSizeClass) private var sizeClass
    private var isCollapsed: Bool { sizeClass == .compact }
    #else
    @State private var detailPath: [ShellTool] = []
    private var isCollapsed: Bool { false }
    #endif

    var body: some View {
        arrangement
            #if os(iOS)
            .overlayPreferenceValue(StationSlotKey.self) { slot in
                GeometryReader { proxy in
                    let frame = slot.map { proxy[$0] }
                    let hidden = frame == nil
                    stationPage
                        .environment(\.stationAccessibilityHidden, hidden)
                        .frame(width: frame?.width ?? 0, height: frame?.height ?? 0)
                        .position(x: frame?.midX ?? 0, y: frame?.midY ?? 0)
                        .stationCollapsed(hidden)
                        .onChange(of: hidden) { UIAccessibility.post(notification: .layoutChanged, argument: nil) }
                }
                .allowsHitTesting(slot != nil)
            }
            .onChange(of: state.section) { detailPath.removeAll() }
            #endif
            .tint(palette[.brand])
            .foregroundStyle(palette[.textPrimary], palette[.textSecondary])
            .background(palette[.surface])
    }

    @ViewBuilder private var arrangement: some View {
        switch state.layout(for: idiom) {
        case .split(let sidebarVisible):
            #if os(iOS)
            VStack(spacing: 0) {
                split(sidebarVisible: sidebarVisible)
                // The collapsed split view owns its navigation bar and pushes. Tabs stay outside that stack.
                if isCollapsed && state.compactColumn == .detail && !state.fullConversation { tabBar }
            }
            #else
            split(sidebarVisible: sidebarVisible)
            #endif
        #if os(iOS)
        case .tabs(let tabBarVisible):
            VStack(spacing: 0) {
                // The overlaid Station stack is clipped to its slot. Paint behind it up to the status bar.
                pages.background(state.section == .station ? palette[.elevatedSurface] : .clear,
                                 ignoresSafeAreaEdges: .top)
                if tabBarVisible { tabBar }
            }
            .inspector(isPresented: inspectorPresented) { inspector() }
        #else
        case .tabs: pages
        #endif
        }
    }
}

extension StationNavigationShell {
    private func split(sidebarVisible: Bool) -> some View {
        let toggle = ShellSidebarToggle(visible: sidebarVisible) { send(.setSidebarHidden(sidebarVisible)) }
        let column = pages
            #if os(iOS)
            .toolbar { if !isCollapsed { toggle } }
            .environment(\.shellSidebarToggle, isCollapsed ? nil : toggle)
            #endif
        return NavigationSplitView(columnVisibility: columnVisibility(sidebarVisible),
                                   preferredCompactColumn: compactColumn) {
            StationSidebar(selection: sectionSelection, session: session)
                .toolbar(removing: isCollapsed ? nil : .sidebarToggle)
                .scrollContentBackground(.hidden)
                .background(palette[.sidebar])
                .navigationTitle(isCollapsed ? "Hailing Station" : "")
                .navigationSplitViewColumnWidth(min: 180, ideal: 215, max: 260)
                #if os(iOS) && STATION_UI_FIXTURES && targetEnvironment(simulator)
                .overlay(alignment: .bottomLeading) { StationSidebarStateFixture() }
                #endif
        } detail: {
            if Inspector.self == EmptyView.self { column } else {
                column.inspector(isPresented: inspectorPresented) {
                    inspector().inspectorColumnWidth(min: 240, ideal: 275, max: 340)
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        #if os(macOS)
        // The window owns this item even when a pushed tool replaces the detail's navigation items.
        .toolbar { toggle }
        .toolbarVisibility(.visible, for: .windowToolbar)
        #endif
    }

    #if os(macOS)
    private var pages: some View {
        let hidden = state.section != .station
        return VStack(spacing: 0) {
            // Size pages from the column. In the old inset layout AX children had frames inside a zero-height viewport.
            GeometryReader { viewport in
                ZStack {
                    detail(.station)
                        .stationAccessibilityScope()
                        .environment(\.stationAccessibilityHidden, hidden)
                        .stationCollapsed(hidden)
                    // Keep the detail stack mounted so changing sections doesn't remount Station's capture surface.
                    NavigationStack(path: $detailPath) {
                        if hidden {
                            detail(state.section).id(state.section)
                                .scrollContentBackground(.hidden).background(palette[.surface])
                        }
                    }
                    .environment(\.shellDetailPath, $detailPath)
                    .stationCollapsed(!hidden)
                }
                .frame(width: viewport.size.width, height: viewport.size.height)
            }
            dock(state.section).fixedSize(horizontal: false, vertical: true)
        }
        .onChange(of: state.section) {
            detailPath.removeAll() // A pushed tool belongs to the section that opened it.
            NSAccessibility.post(element: NSApp as Any, notification: .layoutChanged)
        }
    }
    #else
    private var pages: some View {
        NavigationStack(path: $detailPath) {
            if state.section == .station {
                StationSlot().toolbar(idiom == .phone ? .hidden : .automatic, for: .navigationBar)
            } else {
                detail(state.section).scrollContentBackground(.hidden).background(palette[.surface])
            }
        }
    }

    private var tabBar: some View {
        StationTabBar(selection: state.section) { next in
            detailPath.removeAll()
            send(.select(next))
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(palette[.elevatedSurface], ignoresSafeAreaEdges: .bottom)
    }

    @ViewBuilder private var stationPage: some View {
        let stack = NavigationStack {
            detail(.station).stationHiddenNavigationBar().stationAccessibilityScope()
        }
        if Dock.self == EmptyView.self { stack } else {
            // SwiftUI hosts the inset separately from the root (#1183).
            stack.safeAreaInset(edge: .bottom, spacing: 0) { dock(.station).stationAccessibilityScope() }
        }
    }
    #endif
}

private extension StationNavigationShell {
    var sectionSelection: Binding<StationSection?> {
        Binding(get: { state.sidebarSelection(collapsed: isCollapsed) }, set: { next in
            if let next { send(.select(next)) }
        })
    }

    var compactColumn: Binding<NavigationSplitViewColumn> {
        Binding(get: { state.compactColumn == .sidebar ? .sidebar : .detail }, set: { column in
            send(.setCompactColumn(column == .sidebar ? .sidebar : .detail))
        })
    }

    var inspectorPresented: Binding<Bool> {
        Binding(get: { state.showsInspector }, set: { shown in
            if shown != state.showsInspector { send(.toggleInspector) }
        })
    }

    func columnVisibility(_ sidebarVisible: Bool) -> Binding<NavigationSplitViewVisibility> {
        Binding(get: { sidebarVisible ? .all : .detailOnly }, set: { visibility in
            send(.setSidebarHidden(visibility == .detailOnly))
        })
    }
}
