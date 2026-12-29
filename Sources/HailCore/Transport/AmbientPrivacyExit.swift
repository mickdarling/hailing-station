import Foundation
import HailProtocol
import Observation

/// The ordinary Station microphone stops on entry (#1615). Only an already streaming local Mac may
/// continue that same host stream for #735 exit recognition. No activity meter, onset detector, echo
/// analysis, transcript, retry or resume. A lost binding needs a new owner-authorized public run.
@MainActor
@Observable
final class AmbientPrivacyExit {
    private struct Run {
        let binding: AmbientAudioBinding
        let stream: UUID
    }
    private var run: Run?
    private var input: AmbientAudioStreamer?
    var binding: AmbientAudioBinding? { run?.binding }
    var isListening: Bool { input?.isStreaming == true }
    @ObservationIgnored var makeCapture: () -> any AudioCapturing = { AVAudioEngineCapture() }

    func arm(_ binding: AmbientAudioBinding, stream: UUID, store: HostConnectionStore) {
        #if os(macOS)
        guard let snapshot = store.snapshots[binding.hostID],
              snapshot.capabilities.contains(AudioPayload.privacyExitCapability),
              LocalHostBootstrap.isLoopback(snapshot.endpoint.url),
              store.ambientBinding(host: binding.hostID, targetID: binding.targetID) == binding else { return }
        run = Run(binding: binding, stream: stream)
        #endif
    }

    func listening(on host: HostEndpoint.Identifier) -> Bool {
        binding?.hostID == host && isListening
    }

    func refused(on host: HostEndpoint.Identifier, generation: UUID?, stream: UUID?) {
        guard let run, generation == nil || generation == run.binding.connectionGeneration,
              stream == nil || stream == run.stream else { return }
        stop(on: host)
    }

    func stop(on host: HostEndpoint.Identifier? = nil) {
        guard host == nil || host == run?.binding.hostID else { return }
        run = nil
        input?.discardCapture()
        input = nil
    }

    func reconcile(_ binding: AmbientAudioBinding?) {
        if run?.binding != binding { stop() }
    }

    /// Only a live notice for this run can turn the exit input on. An initial mode snapshot never can.
    func receive(_ status: DuckModeStatus, host: HostEndpoint.Identifier, store: HostConnectionStore,
                 connection: HostConnection?) {
        guard let run, run.binding.hostID == host else { return }
        guard status.isOn(), status.expires == nil, status.reason == "device" || status.reason == "voice",
              let connection, store.ambientBinding(host: host, targetID: run.binding.targetID) == run.binding,
              store.privacyLocal[host]?.request?.on != false else { return stop() }
        guard input == nil else { return }
        // A separate, raw input only for ephemeral conversion. Discard the encoder tail on every exit.
        let exit = AmbientAudioStreamer(capture: makeCapture(), maxBacklogChunks: 1) { [weak store] audio in
            guard !audio.isFinal, await store?.allowsExitAudio(run.binding) == true else {
                throw HostConnectionFailure.notReady
            }
            try await connection.sendExitAudio(audio.bytes, stream: run.stream, binding: run.binding)
        }
        do {
            try exit.start()
            input = exit
        } catch {
            stop()
        }
    }
}

extension HostConnectionStore {
    fileprivate func allowsExitAudio(_ binding: AmbientAudioBinding) -> Bool {
        ambientBinding(host: binding.hostID, targetID: binding.targetID) == binding
            && duckMode[binding.hostID]?.isOn() == true && privacyLocal[binding.hostID]?.request == nil
    }
}

extension HostConnection {
    /// Append in socket order, even if an ordinary send was already in flight at the switch. Never
    /// create a new stream or allow an older host to ignore the private-only marker.
    fileprivate func sendExitAudio(_ bytes: Data, stream: UUID, binding: AmbientAudioBinding) async throws {
        try requireReady(capability: AudioPayload.privacyExitCapability)
        guard snapshot.connectionGeneration == binding.connectionGeneration, desiredTargetID == binding.targetID,
              ambientStream?.id == stream, ambientStream?.connection == binding.connectionGeneration,
              ambientLastSequence >= 0, ambientLastSequence < Int.max,
              LocalHostBootstrap.isLoopback(snapshot.endpoint.url) else { throw HostConnectionFailure.notReady }
        var segment = AudioPayload(codec: .pcm16, sampleRate: AmbientAudioFormat.sampleRate, channels: 1,
                                   sequence: ambientLastSequence + 1, streamID: stream, isFinal: false, bytes: bytes)
        segment.privacyExitOnly = true
        try await sendAudio(segment, bindingGeneration: binding.connectionGeneration)
    }
}
