#if os(macOS)
import AVFAudio
import Dispatch
import Foundation
import HailProtocol
import Synchronization
import Testing
@testable import HailCore

extension PathBPrivacyGateTests {
    @Test func blockedRenderDrainDoesNotDelayProductionBindingOrWire() async throws {
        let rig = try AmbientReconnectRig()
        let mac = PrivatePathBCapture()
        let transport = DeadlineTransport(rig.socket)
        let gate = RenderDrainGate()
        mac.storage.duringDrainCopy = gate.wait
        rig.transport = transport
        rig.controller = controller(for: mac, rig: rig)
        try await rig.start()
        mac.echoGuard.setReplyAudible(true)
        let warmup = 4
        for turn in 1...warmup {
            try mac.feed(render: turn > 1)
            try await waitUntil { mac.encodes.load(ordering: .relaxed) == turn }
        }
        try await waitUntil { transport.packets.withLock { $0.count >= 2 } }
        #expect(transport.packets.withLock { $0[1].payload.bytes.contains { $0 != 0 } })

        let stalledCallbacks = 4
        let taps = try mac.stalledTaps(count: stalledCallbacks)
        gate.armed.store(true, ordering: .releasing)
        try await verifyBlockedPackets(transport, firstSequence: warmup, taps: taps, gate: gate)

        // Allow the producer to catch up with the callbacks queued during the stall.
        let firstRecovery = warmup + stalledCallbacks + 1
        let lastRecovery = firstRecovery + 5
        for turn in firstRecovery...lastRecovery {
            try mac.feed()
            try await waitUntil { mac.encodes.load(ordering: .relaxed) == turn }
        }
        await rig.close()
        let packets = transport.packets.withLock { $0.map(\.payload) }
        try #require(packets.count == lastRecovery)
        #expect(packets.map(\.sequence) == Array(0..<lastRecovery))
        #expect(packets.allSatisfy { $0.bytes.count == 3_200 })
        let recovered = packets.dropFirst(firstRecovery - 1)
        #expect(recovered.contains { $0.bytes.dropFirst(400).prefix(2_200).contains { $0 != 0 } })
    }

    private func verifyBlockedPackets(
        _ transport: DeadlineTransport, firstSequence: Int, taps: @escaping @Sendable (Int) throws -> Void,
        gate: RenderDrainGate
    ) async throws {
        // A child on the general executor owns the timeout and releases the fixture even if a
        // regression parks the main actor. The production controller and store still send on their own actors.
        let observations = try await Task.detached {
            defer { gate.release.signal() }
            let start = ContinuousClock.now
            var captures = [start]
            var observed: [PacketTiming] = []
            try taps(0)
            while !gate.entered.load(ordering: .acquiring) {
                guard ContinuousClock.now < start.advanced(by: .milliseconds(450))
                else { throw DeadlineFailure.drainDidNotEnter }
                try await Task.sleep(for: .milliseconds(2))
            }
            // Supply the successors needed for resampling and the held packet without adding
            // wall-clock sleeps to the fixture. The taps still carry consecutive native timestamps.
            for index in 1..<4 {
                captures.append(.now)
                try taps(index)
            }
            for index in 0..<2 {
                // Allow the source hold, resampler latency, and the encoder's held packet.
                let deadline = captures[index].advanced(by: .milliseconds(450))
                let sequence = firstSequence + index
                while transport.packets.withLock({ $0.count }) <= sequence {
                    guard ContinuousClock.now < deadline else { throw DeadlineFailure.missingPacket(sequence) }
                    try await Task.sleep(for: .milliseconds(2))
                }
                let packet = transport.packets.withLock { $0[sequence] }
                observed.append(PacketTiming(payload: packet.payload, sentAt: packet.at, deadline: deadline))
            }
            return observed
        }.value
        let didBlock = gate.entered.load(ordering: .acquiring)
        #expect(didBlock)
        for packet in observations {
            #expect(packet.sentAt <= packet.deadline)
            #expect(packet.payload.bytes.dropFirst(400).prefix(2_200).allSatisfy { $0 == 0 })
        }
    }

    private struct PacketTiming: Sendable {
        let payload: AudioPayload
        let sentAt: ContinuousClock.Instant
        let deadline: ContinuousClock.Instant
    }

    private enum DeadlineFailure: Error {
        case drainDidNotEnter
        case missingPacket(Int)
    }

    private final class RenderDrainGate: Sendable {
        let armed = Atomic(false)
        let entered = Atomic(false)
        let release = DispatchSemaphore(value: 0)

        func wait() {
            guard armed.exchange(false, ordering: .acquiring) else { return }
            entered.store(true, ordering: .releasing)
            release.wait()
        }
    }

    private final class DeadlineTransport: WebSocketTransport {
        let base: ScriptedSocket
        let packets = Mutex<[(payload: AudioPayload, at: ContinuousClock.Instant)]>([])

        init(_ base: ScriptedSocket) { self.base = base }

        func send(_ data: Data) async throws {
            await base.send(data)
            if case .audio(let audio) = try FrameCoding.decode(data).payload {
                packets.withLock { $0.append((audio, .now)) }
            }
        }

        func receive() async throws -> Data { try await base.receive() }
        func close() async { await base.close() }
    }
}
#endif
