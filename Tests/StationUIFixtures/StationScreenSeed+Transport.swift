#if STATION_UI_FIXTURES
import Foundation
import HailCore

actor StationSeedConnector: WebSocketConnecting {
    let streamAudio: Bool
    private var openedAnnex = false

    init(streamAudio: Bool) { self.streamAudio = streamAudio }

    func open(url: URL, subprotocol: String) async throws -> any WebSocketTransport {
        guard url.host() == "station.invalid" else { throw HostConnectionFailure.notReady }
        let isAnnex = url.lastPathComponent == "annex"
        return StationSeedSocket(streamAudio: streamAudio, holdPong: isAnnex, targetName: targetName(isAnnex: isAnnex))
    }

    private func targetName(isAnnex: Bool) -> String {
        #if os(iOS) && targetEnvironment(simulator)
        if isAnnex, StationAnnexRenameFixture.requested != nil {
            defer { openedAnnex = true }
            if openedAnnex { return StationAnnexRenameFixture.targetName }
        }
        #endif
        return "Workbench"
    }
}

#if os(iOS) && targetEnvironment(simulator)
import Observation
import notify

@MainActor
extension StationAnnexRenameFixture {
    func arm(in store: HostConnectionStore, host: HostEndpoint.Identifier) {
        let requests = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        var token: Int32 = 0
        let status = notify_register_dispatch(refresh, &token, .main) { _ in requests.continuation.yield(()) }
        guard status == NOTIFY_STATUS_OK else { return }
        let registration = token
        Task { [weak store] in
            defer { notify_cancel(registration) }
            var iterator = requests.stream.makeAsyncIterator()
            guard await iterator.next() != nil, let store else { return }
            await store.disconnect(host)
            await store.connect(host)
            self.announceWhenRefreshed(in: store, host: host)
        }
    }

    private func announceWhenRefreshed(in store: HostConnectionStore, host: HostEndpoint.Identifier) {
        if let snapshot = store.snapshots[host], snapshot.state == .ready,
           snapshot.targets.contains(where: {
               $0.id == StationUITestSeed.targetID && $0.name == Self.targetName && $0.alive
           }) {
            notify_post(refreshed)
            return
        }
        withObservationTracking {
            _ = store.snapshots[host]
        } onChange: { [weak store] in
            Task { @MainActor in
                guard let store else { return }
                self.announceWhenRefreshed(in: store, host: host)
            }
        }
    }
}
#endif
#endif
