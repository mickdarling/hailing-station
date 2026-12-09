#if os(macOS)
import AVFAudio
import Dispatch
import Foundation
import HailProtocol
import Synchronization
import Testing
@testable import HailCore

extension AmbientWiringPathBPrivacyGateTests {
    @Test func blockedRenderDrainDoesNotDelayProductionBindingOrWire() async throws {
        let rig = try AmbientReconnectRig()
        let mac = PrivatePathBCapture()
        let transport = DeadlineTransport(rig.socket)
        let gate = RenderDrainGate()
        mac.storage.duringDrainCopy = gate.wait
        rig.transport = transport
        rig.controller = controller(for: mac, rig: rig)
        try await rig.start()
        let warmup = 5
        let stalledCallbacks = 4
        defer { gate.release.signal() }
        try await warmUpDeadlineCapture(mac, through: warmup - 1)
        // Establish the real controller/store binding and a positive wire packet before the stall.
        try await PrivatePathBCapture.waitFor { transport.packets.withLock { $0.count >= 2 } }
        #expect(transport.packets.withLock { $0[1].payload.bytes.contains { $0 != 0 } })
        try await mac.withReadyEncoderTurn {
            gate.armed.store(true, ordering: .releasing)
            try mac.feedRenderForStall()
            let taps = try mac.stalledTaps(count: stalledCallbacks)
            try await verifyBlockedPackets(transport, firstSequence: warmup, taps: taps, gate: gate, mac: mac)
        }

        // All four callbacks belong to the same reply. Wait until the producer has published
        // through the stalled input before setting a new readiness target for the next callback.
        let firstRecovery = warmup + stalledCallbacks + 1
        let lastRecovery = firstRecovery + 5
        let stalledMidpoint = Int64((firstRecovery - 3) * 1_600 + 800)
        try await PrivatePathBCapture.waitFor { @MainActor in mac.preparedThrough > stalledMidpoint }
        for turn in firstRecovery...lastRecovery {
            try await mac.withReadyEncoderTurn {}
            try await PrivatePathBCapture.waitFor { mac.encodes.load(ordering: .relaxed) == turn }
        }
        await rig.close()
        let packets = transport.packets.withLock { $0.map(\.payload) }
        try #require(packets.count == lastRecovery)
        #expect(packets.map(\.sequence) == Array(0..<lastRecovery))
        #expect(packets.allSatisfy { $0.bytes.count == 3_200 })
        let recovered = packets.dropFirst(firstRecovery - 1)
        #expect(recovered.contains { $0.bytes.dropFirst(400).prefix(2_200).contains { $0 != 0 } })
    }

    private func warmUpDeadlineCapture(_ mac: PrivatePathBCapture, through lastTurn: Int) async throws {
        mac.echoGuard.setReplyAudible(true)
        try await mac.warmUpReply()
        try await PrivatePathBCapture.waitFor { mac.encodes.load(ordering: .relaxed) == 1 }
        for turn in 2...lastTurn {
            try await mac.withReadyEncoderTurn {}
            try await PrivatePathBCapture.waitFor { mac.encodes.load(ordering: .relaxed) == turn }
        }
    }

    private func verifyBlockedPackets(
        _ transport: DeadlineTransport, firstSequence: Int, taps: @escaping @Sendable (Int) -> ContinuousClock.Instant,
        gate: RenderDrainGate, mac: PrivatePathBCapture
    ) async throws {
        // A child on the general executor owns the timeout and releases the fixture even if a
        // regression parks the main actor. The production controller and store still send on their own actors.
        let observations = try await Task.detached(priority: .userInitiated) {
            defer { gate.release.signal() }
            try await PrivatePathBCapture.waitFor { gate.entered.load(ordering: .acquiring) }
            await mac.releaseEncoderTurn()
            try await PrivatePathBCapture.waitFor { mac.encodes.load(ordering: .relaxed) == firstSequence }
            var captures: [ContinuousClock.Instant] = []
            var observed: [PacketTiming] = []
            // Consecutive mic callbacks drive the normal resampler and held-packet cadence.
            for index in 0..<4 { captures.append(taps(index)) }
            for index in 0..<2 {
                // Allow the source hold, resampler latency, and the encoder's held packet.
                let deadline = captures[index].advanced(by: .milliseconds(450))
                let sequence = firstSequence + index
                while transport.packets.withLock({ $0.count }) <= sequence {
                    guard ContinuousClock.now < deadline else {
                        let encoded = mac.encodes.load(ordering: .relaxed)
                        let sent = transport.packets.withLock { $0.count }
                        throw DeadlineFailure.missingPacket(sequence, encoded: encoded, sent: sent)
                    }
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
        case missingPacket(Int, encoded: Int, sent: Int)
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
