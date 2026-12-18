import Foundation
import HailProtocol
import Testing
@testable import HailCore

@MainActor
final class StickyAmbientDevice {
    let suite: String
    let defaults: UserDefaults
    let rig: AmbientReconnectRig
    var capture = FakeAudioCapture()
    var owner: AmbientListeningController { rig.controller }
    var binding: AmbientAudioBinding { get throws { try rig.currentBinding() } }
    var saved: Bool { defaults.bool(forKey: "ambientEnabled") }

    init(suite: String = "sticky-ambient-\(UUID().uuidString)") throws {
        self.suite = suite
        defaults = try #require(UserDefaults(suiteName: suite))
        rig = try AmbientReconnectRig()
    }

    func connect(privateMode: Bool = false) async throws {
        rig.capabilities.append(ModeSnapshot.capability)
        reopen()
        try await rig.start(listening: false, mode: .duckMode(on: privateMode))
    }

    func reopen() {
        capture = FakeAudioCapture()
        rig.controller = AmbientListeningController(
            notificationCenter: rig.center, preferenceDefaults: defaults, requestPermission: { true },
            makeStreamer: { [capture] send in AmbientAudioStreamer(capture: capture, send: send) },
            releaseSession: {}, send: { [weak rig] audio, binding in
                try await rig?.store.sendAudio(audio, to: binding)
            })
        rig.store.ambientController = rig.controller
    }

    func refresh() async throws { await owner.update(binding: try binding, scene: .active) }

    func confirmPrivacy(_ on: Bool) async throws {
        try await rig.socket.push(.duckMode(on: on, reason: "device"))
        try await waitUntil { @MainActor in
            let status = self.rig.store.privacySwitch(self.rig.endpoint.id)
            return on ? status.isPrivate : status.shown == .confirmedNotPrivate
        }
    }

    func nextSegment() async throws -> AudioPayload {
        let socket = rig.socket
        let count = try await audioFrames(socket).count
        for index in 0..<5 { try capture.yield(sineBuffer(offset: index * 4_800)) }
        try await waitUntil { try await audioFrames(socket).count > count }
        let frame = try await audioFrames(socket)[count]
        guard case .audio(let audio) = frame.payload else { throw HostConnectionFailure.notReady }
        return audio
    }

    func displace(to kind: String) async throws {
        let audio = try await nextSegment()
        let current = try binding
        let error = HostConnectionFailure.remote("not_allowed: ambient moved to \(kind)")
        owner.receiveAmbientRefusal(error, host: current.hostID,
                                    generation: current.connectionGeneration, streamID: audio.streamID)
        try await waitUntil { @MainActor in !self.owner.isOn }
    }

    func close() async {
        await rig.close()
    }

    func clean() { defaults.removePersistentDomain(forName: suite) }
}
