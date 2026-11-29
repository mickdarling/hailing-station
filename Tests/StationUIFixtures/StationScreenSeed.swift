#if STATION_UI_FIXTURES
#if !DEBUG
#error("Station display fixtures require a debug UI-test configuration.")
#endif

/// Synthetic Station states accepted by the UI-test app.
enum StationScreenSeed: String {
    case ready, offline, refused, held, replayable, captureSuppressed, destinations, sessionAudio

    init?(arguments: [String], shellEnabled: Bool) {
        guard shellEnabled, arguments.contains("-seed-navigation-shell"),
              arguments.contains("-reset-station-state"),
              let index = arguments.firstIndex(of: "-seed-station-screen"),
              arguments.indices.contains(index + 1) else { return nil }
        self.init(rawValue: arguments[index + 1])
    }
}

#if os(iOS) && targetEnvironment(simulator)
import Foundation
import notify

enum StationFixtureStyle: String, CaseIterable {
    case light, dark
    static let environmentKey = "HAIL_UI_FIXTURE_STYLE"
    var notification: String { "com.mickdarling.Hail.ui-fixture.style." + rawValue }
    func request() { notify_post(notification) }
}

/// Hold the synthetic Annex selection pong until the UI test releases it.
struct StationSessionSwitchFixture: Sendable {
    static let argument = "-hold-annex-selection"
    let id: UUID
    var waiting: String { "com.mickdarling.Hail.ui-fixture.selection-waiting.\(id)" }
    var release: String { "com.mickdarling.Hail.ui-fixture.selection-release.\(id)" }
    var pongSent: String { "com.mickdarling.Hail.ui-fixture.selection-pong-sent.\(id)" }

    func didSendPong() { notify_post(pongSent) }

    static var requested: Self? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: argument), arguments.indices.contains(index + 1),
              let id = UUID(uuidString: arguments[index + 1]) else { return nil }
        return Self(id: id)
    }

    func waitForRelease() async throws {
        let event = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        var token: Int32 = 0
        let status = notify_register_dispatch(release, &token, .main) { _ in event.continuation.yield(()) }
        guard status == NOTIFY_STATUS_OK else { throw CancellationError() }
        defer { notify_cancel(token) }
        notify_post(waiting)
        var iterator = event.stream.makeAsyncIterator()
        guard await iterator.next() != nil else { throw CancellationError() }
    }
}

struct StationAnnexRenameFixture: Sendable {
    static let argument = "-rename-annex-target"
    static let targetName = "Refreshed Console"
    let id: UUID
    var refresh: String { "com.mickdarling.Hail.ui-fixture.annex-refresh.\(id)" }
    var refreshed: String { "com.mickdarling.Hail.ui-fixture.annex-refreshed.\(id)" }

    static var requested: Self? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: argument), arguments.indices.contains(index + 1),
              let id = UUID(uuidString: arguments[index + 1]) else { return nil }
        return Self(id: id)
    }
}
#endif
#endif
