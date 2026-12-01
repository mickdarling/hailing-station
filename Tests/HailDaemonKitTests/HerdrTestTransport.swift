import Foundation
import Synchronization
@testable import HailDaemonKit

final class FakeHerdrTransport: HerdrTransport {
    static let endpoint = HerdrSocketIdentity(device: 1, inode: 2)

    private struct State {
        var requests: [HerdrRequest] = []
        var trace: [String] = []
        var endpoints: [HerdrSocketIdentity] = []
        var deadlines: [ContinuousClock.Instant] = []
    }

    let timeout: Duration
    private let state = Mutex(State())
    private let reply: @Sendable (HerdrRequest) -> String
    private let replaceAfterGet: Bool
    private let beforeReply: @Sendable (HerdrRequest) async throws -> Void
    var trace: [String] { state.withLock { $0.trace } }
    var requests: [HerdrRequest] { state.withLock { $0.requests } }
    var endpoints: [HerdrSocketIdentity] { state.withLock { $0.endpoints } }
    var deadlines: [ContinuousClock.Instant] { state.withLock { $0.deadlines } }

    init(
        replaceAfterGet: Bool = false, timeout: Duration = .seconds(60),
        beforeReply: @escaping @Sendable (HerdrRequest) async throws -> Void = { _ in },
        reply: @escaping @Sendable (HerdrRequest) -> String = HerdrAdapterTests.reply
    ) {
        self.replaceAfterGet = replaceAfterGet
        self.timeout = timeout
        self.beforeReply = beforeReply
        self.reply = reply
    }

    func authority(retired: Bool = false) -> DeliveryAuthority {
        DeliveryAuthority(admission: DeliveryAdmission(gates: [
            .targetPolicy: .init(validate: {}, perform: { operation in
                self.state.withLock { $0.trace.append("admit") }
                if retired { throw DeliveryAdmissionError.invalidGate }
                try operation()
            })
        ]))
    }

    func exchange(
        _ request: HerdrRequest, matching endpoint: HerdrSocketIdentity?, deadline: ContinuousClock.Instant,
        launch: CommandLaunch?
    ) async throws -> HerdrReply {
        guard ContinuousClock().now < deadline else { throw HerdrFailure.timedOut }
        let connected = replaceAfterGet && request.method == .prompt
            ? HerdrSocketIdentity(device: 1, inode: 3) : Self.endpoint
        guard endpoint == nil || endpoint == connected else { throw HerdrFailure.socketChanged }

        func send() {
            state.withLock {
                $0.trace.append(request.method.rawValue)
                $0.requests.append(request)
                $0.deadlines.append(deadline)
                if let endpoint { $0.endpoints.append(endpoint) }
            }
        }
        if let launch { try launch.perform(send) } else { send() }
        try await beforeReply(request)
        guard ContinuousClock().now < deadline else { throw HerdrFailure.timedOut }
        let body = #"{"id":"\#(request.id)",\#(reply(request))}"#
        return HerdrReply(line: Data(body.utf8), endpoint: connected)
    }
}
