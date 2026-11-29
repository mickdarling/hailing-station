import HailCore
import SwiftUI

extension StationNavigationShell {
    var sectionSelection: Binding<StationSection?> {
        // A selected row can keep the detail on the collapsed stack after native Back.
        // In compact width, let the preferred column alone drive sidebar/detail navigation.
        Binding(get: { isCollapsed ? nil : state.section }, set: { next in
            if let next { send(.select(next)) }
        })
    }

    var compactColumn: Binding<NavigationSplitViewColumn> {
        Binding(get: { state.compactColumn == .sidebar ? .sidebar : .detail }, set: { column in
            // SwiftUI also reports .sidebar while popping a tool back to its detail root.
            if isCollapsed && column == .sidebar && hasPushedDetail { return }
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
