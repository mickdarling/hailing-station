import HailCore
import SwiftUI

extension View {
    func observingPower(
        _ connections: HostConnectionStore, selectedHost: Binding<HostEndpoint.Identifier?>
    ) -> some View {
        #if os(iOS)
        modifier(StationPowerObservation(connections: connections, selectedHost: selectedHost))
        #else
        self
        #endif
    }
}

#if os(iOS)
/// Attach the existing scene model and its selection binding to the process observer.
private struct StationPowerObservation: ViewModifier {
    let connections: HostConnectionStore
    @Binding var selectedHost: HostEndpoint.Identifier?

    func body(content: Content) -> some View {
        content
            .onAppear {
                let selection = $selectedHost
                AppPowerTelemetry.shared?.attach(connections) { selection.wrappedValue }
            }
            .onDisappear { AppPowerTelemetry.shared?.detach(connections) }
            .onChange(of: selectedHost) { _, _ in AppPowerTelemetry.shared?.selectionChanged() }
    }
}
#endif
