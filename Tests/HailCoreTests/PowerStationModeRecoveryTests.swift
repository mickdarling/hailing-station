import Foundation
import HailProtocol
import Testing
@testable import HailCore

@MainActor
struct PowerStationModeRecoveryTests {
    @Test(arguments: [false, true])
    func privateRecoveryWritesOnlyPrivacyKeys(confirmed: Bool) async throws {
        let socket = ScriptedSocket()
        let host = AmbientPrivacyHost(base: socket)
        try await withReplacement(socket: socket, transport: host, wasPrivate: true) { rig, old in
            try await waitUntil { await host.receivedRequest() }
            #expect(rig.controller.isOn)
            #expect(rig.controller.reconnect.isPending)
            #expect(rig.controller.binding == old)
            #expect(rig.store.duckMode[rig.endpoint.id]?.on == false)
            #expect(rig.store.privacyLocal[rig.endpoint.id]?.request == nil)

            if confirmed {
                try await host.answer()
                try await waitUntil { @MainActor in rig.controller.binding != old && rig.controller.isListening }
                try await rig.feed()
                #expect(rig.controller.binding == (try rig.currentBinding()))
                #expect(rig.store.duckMode[rig.endpoint.id]?.on == true)
            }

            let binding = try #require(rig.controller.binding)
            try await expectPrivateSample(mode(for: binding, in: rig.store))
        }
    }

    @Test func publicRecoveryUsesTheRealModeAfterRenewal() async throws {
        let socket = ScriptedSocket()
        try await withReplacement(socket: socket, transport: socket, wasPrivate: false) { rig, old in
            let renewed = try await finishPublicRecovery(rig, old: old)
            #expect(mode(for: renewed, in: rig.store) == .ambientOn)
        }
    }

    @Test func staleGenerationIsPrivateEvenWithoutPendingRecovery() async throws {
        let socket = ScriptedSocket()
        try await withReplacement(socket: socket, transport: socket, wasPrivate: false) { rig, old in
            let renewed = try await finishPublicRecovery(rig, old: old)
            let expiry = Int64(Date.now.addingTimeInterval(60).timeIntervalSince1970 * 1_000)
            try await socket.push(.mediaMode(on: true, reason: "voice", expires: expiry))
            try await waitUntil { @MainActor in rig.store.mediaDeadline(for: old.hostID) != nil }
            #expect(reading(for: renewed, in: rig.store).mode == .media)
            #expect(reading(for: renewed, in: rig.store).mediaExpiry != nil)
            #expect(reading(for: old, in: rig.store).mode == .privacy)
            #expect(reading(for: old, in: rig.store).mediaExpiry == nil)
        }
    }

    private func withReplacement(
        socket: ScriptedSocket, transport: any WebSocketTransport, wasPrivate: Bool,
        check: (AmbientReconnectRig, AmbientAudioBinding) async throws -> Void
    ) async throws {
        let rig = try AmbientReconnectRig()
        do {
            try await rig.start()
            if wasPrivate {
                try await rig.confirmInitialPrivacy()
            } else {
                try await rig.socket.push(.duckMode(on: false))
                try await waitUntil { @MainActor in rig.store.duckMode[rig.endpoint.id]?.on == false }
            }
            let old = try #require(rig.controller.binding)
            try await rig.drop()
            rig.socket = socket
            await rig.connector.enqueue(.socket(transport), for: rig.endpoint.url)
            await rig.retry.fire()
            try await finishPublicSnapshot(rig)
            try await rig.confirmAutomaticSelection()
            #expect(rig.store.snapshots[rig.endpoint.id]?.state == .ready)
            try await check(rig, old)
        } catch {
            await rig.close()
            throw error
        }
        await rig.close()
    }

    private func finishPublicSnapshot(_ rig: AmbientReconnectRig) async throws {
        let capabilities = rig.capabilities + [ModeSnapshot.capability, DuckMode.privacySwitchCapability]
        try await rig.socket.push(.hello(HelloInfo(versions: [ProtocolVersion.current], capabilities: capabilities,
                                                  deviceName: "Synthetic")))
        try await rig.socket.push(.duckMode(on: false))
        try await rig.socket.push(.mediaMode(on: false))
        try await rig.socket.push(.targets([rig.target]))
        try await waitUntil { @MainActor in rig.store.snapshots[rig.endpoint.id]?.receivedTargetList == true }
    }

    private func finishPublicRecovery(_ rig: AmbientReconnectRig, old: AmbientAudioBinding)
        async throws -> AmbientAudioBinding {
        try await waitUntil { @MainActor in rig.controller.binding != old && rig.controller.isListening }
        let renewed = try rig.currentBinding()
        #expect(rig.controller.binding == renewed)
        #expect(renewed.connectionGeneration != old.connectionGeneration)
        #expect(rig.controller.reconnect.isPending)
        #expect(mode(for: renewed, in: rig.store) == .privacy)
        try await rig.feed()
        #expect(!rig.controller.reconnect.isPending)
        #expect(rig.store.duckMode[rig.endpoint.id]?.on == false)
        return renewed
    }

    private func mode(for binding: AmbientAudioBinding, in store: HostConnectionStore) -> PowerMode {
        reading(for: binding, in: store).mode
    }

    private func reading(for binding: AmbientAudioBinding, in store: HostConnectionStore) -> StationPowerMode.Reading {
        StationPowerMode.read(
            at: PowerStoreFixture.date, instant: .now, in: store, host: binding.hostID,
            listening: .init(ambientOn: true, binding: binding,
                             recoveryPending: store.ambientController?.reconnect.isPending != false)
        )
    }

    private func expectPrivateSample(_ mode: PowerMode) async throws {
        let fixture = try PowerStoreFixture()
        defer { fixture.remove() }
        let sampler = PowerSampler(battery: PowerSamplerTests.FakeBattery(), store: fixture.store,
                                   now: { PowerStoreFixture.date })
        let write = try #require(PowerSamplingEvents(sampler: sampler).observeMode(mode).sample)
        try await write.value
        let data = try Data(contentsOf: fixture.file)
        let archive = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rows = try #require(archive["samples"] as? [[String: Any]])
        let sample = try #require(rows.first)
        #expect(sample["mode"] as? String == "privacy")
        #expect(sample["appLaunched"] as? Bool == true)
        #expect(Set(sample.keys) == ["timestamp", "mode", "batteryLevel", "charging", "appLaunched"])
    }
}
