import AVFAudio
import Foundation
import HailProtocol
import Testing
@testable import HailCore

@MainActor
@Suite(.serialized) struct StationCarRouteTests {
    private typealias Names = AudioCaptureEndingSignal.Names

    @Test(arguments: [false, true])
    func onlyTheCurrentStationTapRebuildsAfterRouteLoss(privacy: Bool) async throws {
        let device = try StickyAmbientDevice()
        defer { device.clean() }
        let rig = device.rig
        let steps = BackoffSteps()
        let engines = RouteEngines()
        rig.capabilities.append(ModeSnapshot.capability)
        rig.controller = AmbientListeningController(
            notificationCenter: rig.center, preferenceDefaults: device.defaults, requestPermission: { true },
            makeStreamer: { [center = rig.center] send in engines.make(center, send: send) },
            releaseSession: {}, sleep: { await steps.sleep($0) }, send: { _, _ in })
        try await rig.start(mode: .duckMode(on: false))
        try #require(device.owner.isListening)
        rig.center.post(name: AVAudioEngineCapture.endedBySystem, object: nil,
                        userInfo: [AVAudioEngineCapture.routeAdmissionKey: AudioCaptureAdmission()])
        await Task.yield()
        #expect(device.owner.isListening && engines.fakes.count == 1)
        if privacy {
            engines.fakes[0].running = false
            rig.center.post(name: .AVAudioEngineConfigurationChange, object: engines.graphs[0])
        } else {
            rig.center.post(name: Names.routeChange, object: nil, userInfo: [Names.routeChangeReasonKey: UInt(2)])
        }
        try await waitUntil { await steps.pending == 1 }
        #expect(!device.owner.isListening && device.owner.isOn && engines.fakes[0].tap == nil)
        if privacy { try await rig.store.setPrivacy(on: true, host: rig.endpoint.id) }
        await steps.release()
        try await waitUntil { @MainActor in privacy ? !device.owner.isOn : device.owner.isListening }
        #expect(engines.fakes.count == (privacy ? 1 : 2))
        #expect(engines.fakes.last?.running == !privacy)
        await rig.close()
    }

    @Test func pickerProcessesASwitchDuringItsFirstRefresh() async throws {
        let backend = FakeAudioSessionBackend(inputs: [.builtIn])
        let session = ManagedAudioSession(backend: backend, preferences: .init(allowsBluetoothHFP: true),
                                          preferenceStore: VolatileAudioInputPreferenceStore())
        try await session.activate()
        let model = AudioRouteModel(controller: session)
        await backend.holdNextAvailableInputsCall()
        let observing = Task { await model.observe() }
        defer { observing.cancel() }
        await backend.waitUntilInputLookupIsHeld()
        await backend.replaceInputs([.hfp, .builtIn])
        await session.handle(.routeChanged)
        await backend.releaseHeldInputLookup()
        try await waitUntil { @MainActor in model.diagnostics.input == .hfp }
        let car = AudioPort(id: "car", name: "Car", kind: .forRoute(.carAudio))
        #expect(car.kind == .wired)
        #expect(AudioInputKind.forRoute(.bluetoothHFP) == .bluetoothHFP)
        #expect(AudioInputKind.forRoute(.bluetoothA2DP) == .other)
        for input in [car, .builtIn] {
            await backend.replaceInputs([input])
            await session.handle(.routeChanged)
            try await waitUntil { @MainActor in model.diagnostics.input == input }
        }
        await session.deactivate()
    }
}

@MainActor private final class RouteEngines {
    var fakes: [FakeEngineOperations] = []
    var graphs: [AVAudioEngine] = []

    func make(_ center: NotificationCenter, send: @escaping AmbientAudioStreamer.Send) -> AmbientAudioStreamer {
        let engine = AVAudioEngine()
        let fake = FakeEngineOperations()
        fakes.append(fake)
        graphs.append(engine)
        let capture = AVAudioEngineCapture(engine: engine, notificationCenter: center, operations: fake.operations)
        return AmbientAudioStreamer(capture: capture, send: send)
    }
}
