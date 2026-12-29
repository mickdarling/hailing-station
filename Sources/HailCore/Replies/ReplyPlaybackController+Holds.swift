import AVFAudio
import Foundation
import Synchronization

/// Talk owners are counted by CaptureSuppressionLedger. Each other source publishes one level
/// per station. Repeated observations must neither acquire another hold nor extend its ceiling.
enum ReplyPlaybackHold: Hashable {
    case tapToTalk, ownerAmbientSpeech, externalDictation
}

@MainActor
final class ReplyHoldState {
    var started: ContinuousClock.Instant?
    var maximum: Duration = .seconds(120)
    var limits: [ReplyPlaybackHold: (id: UUID, cancel: @MainActor () -> Void)] = [:]
    var expired: Set<ReplyPlaybackHold> = []
    var speech: AmbientSpeechActivity?
    var settle: (deadline: ContinuousClock.Instant, cancel: @MainActor () -> Void)?
}

extension ReplyPlaybackController {
    public func beginCaptureSuppression() { setHold(.tapToTalk, active: true) }

    public func endCaptureSuppression(resumingPlayback: Bool = true) {
        setHold(.tapToTalk, active: false, resuming: resumingPlayback)
    }

    func setHold(_ reason: ReplyPlaybackHold, active: Bool, resuming: Bool = true) {
        if !active {
            holdState.expired.remove(reason)
            holdState.limits.removeValue(forKey: reason)?.cancel()
        }
        guard active != holds.contains(reason), !holdState.expired.contains(reason) else { return }
        if active {
            let suppressed = isCaptureSuppressed
            replayOverride = nil
            holds.insert(reason)
            if holds.count == 1 { freezeFirstAudio() }
            if suppressed { status = holdStatus } else { pauseForCapture() }
            armHoldLimits()
        } else {
            releaseHold(reason, resuming: resuming)
        }
    }

    private func releaseHold(_ reason: ReplyPlaybackHold, resuming: Bool) {
        if reason != .ownerAmbientSpeech { checkSpeechOnset() }
        let suppressed = isCaptureSuppressed
        holds.remove(reason)
        if !resuming, activeKey != nil || hasQueuedPlayback { isPaused = true }
        guard holds.isEmpty else {
            status = holdStatus
            return
        }
        replayOverride = nil
        thawFirstAudio()
        if suppressed { resumeAfterCapture() }
    }

    /// Start budgeting only when there's something to delay. A long take before the first reply
    /// must still protect that reply. Expiry ignores the stuck level until a real falling edge.
    func armHoldLimits() {
        guard !holds.isEmpty, activeKey != nil || hasQueuedPlayback || !firstAudio.isEmpty else { return }
        for reason in holds where reason != .tapToTalk && holdState.limits[reason] == nil {
            guard !holdState.expired.contains(reason) else { continue }
            let id = UUID()
            let cancel = idleScheduler(holdState.maximum) { [weak self] in
                guard let self, holdState.limits[reason]?.id == id else { return }
                holdState.limits[reason] = nil
                holdState.expired.insert(reason)
                releaseHold(reason, resuming: true)
            }
            holdState.limits[reason] = (id, cancel)
        }
    }

    /// Pause both the ordinary arrival watch and its ten-minute hard cap. Claims remain visible to
    /// Stop, mute, Privacy and arriving frames. A user Pause alone still watches arrival (#1259).
    private func freezeFirstAudio() {
        holdState.started = idleNow()
        for key in Array(firstAudio.keys) {
            firstAudio[key]?.cancel?()
            firstAudio[key]?.cancel = nil
        }
    }

    private func thawFirstAudio() {
        guard let start = holdState.started else { return }
        holdState.started = nil
        let now = idleNow()
        for key in Array(firstAudio.keys) {
            guard var watch = firstAudio[key] else { continue }
            watch.bufferedUntil += now - max(start, watch.bufferedUntil)
            watch.lastFrameAt += now - max(start, watch.lastFrameAt)
            firstAudio[key] = watch
            armFirstAudio(for: key)
        }
    }

    /// Read the producer's current deadline even if its main-actor notification has not run yet.
    /// A single wake rechecks extensions instead of allocating a Task per microphone buffer.
    func checkSpeechOnset() {
        guard !holds.contains(.ownerAmbientSpeech), holdState.speech?.speechUntil != nil else { return }
        refreshAmbientHold()
    }

    func refreshAmbientHold() {
        guard let speech = holdState.speech else { return }
        let now = idleNow()
        guard let deadline = speech.speechUntil, deadline > now else {
            holdState.settle?.cancel()
            holdState.settle = nil
            setHold(.ownerAmbientSpeech, active: false)
            return
        }
        setHold(.ownerAmbientSpeech, active: true)
        guard holdState.settle == nil else { return }
        let cancel = idleScheduler(deadline - now) { [weak self] in
            guard let self, holdState.settle?.deadline == deadline else { return }
            holdState.settle = nil
            refreshAmbientHold()
        }
        holdState.settle = (deadline, cancel)
    }
}

/// A local energy estimate, never speaker identification. Only the ordinary public capture
/// forwarder feeds this detector. No samples or diagnostics leave the tap.
final class AmbientSpeechActivity: Sendable {
    private struct State {
        var capture: UUID?
        var allowed = false
        var last: ContinuousClock.Instant?
        var voiced: Duration = .zero
        var until: ContinuousClock.Instant?
        var changed: (@Sendable () -> Void)?
    }
    private let state = Mutex(State())
    private static let onset: Duration = .milliseconds(40)
    private static let settle: Duration = .milliseconds(700)

    var speechUntil: ContinuousClock.Instant? { state.withLock { $0.until } }

    func onChange(_ changed: @escaping @Sendable () -> Void) { state.withLock { $0.changed = changed } }

    func begin(_ token: UUID) { reset { $0.capture = token } }

    func end(_ token: UUID) {
        reset { if $0.capture == token { $0.capture = nil } }
    }

    func allow(_ allowed: Bool) { reset { $0.allowed = allowed } }

    private func reset(_ change: (inout State) -> Void) {
        let notify = state.withLock { state -> (@Sendable () -> Void)? in
            let previous = state
            change(&state)
            guard previous.capture != state.capture || previous.allowed != state.allowed else { return nil }
            state.last = nil
            state.voiced = .zero
            state.until = nil
            return previous.until == nil ? nil : state.changed
        }
        notify?()
    }

    func observe(_ buffer: AVAudioPCMBuffer, capturedAt instant: ContinuousClock.Instant, capture: UUID) {
        let rate = buffer.format.sampleRate
        guard (1...384_000).contains(rate), buffer.frameLength > 0 else { return }
        let count = Int(buffer.frameLength)
        let seconds = Double(count) / rate
        guard seconds <= AmbientAudioFormat.maxPendingCaptureSeconds else { return }
        // Same -35 dBFS onset floor as the segment detector. Use short RMS intervals so an
        // isolated click in a large tap buffer cannot count as 40 ms of sustained voice.
        let step = max(1, Int(rate * 0.01))
        let notify = state.withLock { state -> (@Sendable () -> Void)? in
            guard state.allowed, state.capture == capture else { return nil }
            if let last = state.last, instant <= last { return nil }
            if let last = state.last, instant - last > .seconds(seconds) + .milliseconds(20) {
                state.voiced = .zero
            }
            state.last = instant
            let previous = state.until
            for start in stride(from: 0, to: count, by: step) {
                let end = min(count, start + step)
                guard let power = ReplySegmentOnsetGate.power(buffer, frames: start..<end),
                      power >= 0.00031623 else {
                    state.voiced = .zero
                    continue
                }
                state.voiced = min(Self.onset, state.voiced + .seconds(Double(end - start) / rate))
                let time = instant - .seconds(Double(count - end) / rate)
                if state.voiced >= Self.onset || state.until.map({ $0 > time }) == true {
                    state.until = time + Self.settle
                }
            }
            guard previous != state.until, previous.map({ $0 <= instant }) ?? true else { return nil }
            return state.changed
        }
        notify?()
    }
}
