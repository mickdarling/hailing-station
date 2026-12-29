#if os(macOS)
import CoreAudio
import Foundation
import Testing

/// Inject list changes and input edges synchronously. No real microphone, apps or permissions.
@MainActor
final class FakeDictationSource {
    typealias Changed = @MainActor @Sendable () -> Void

    struct Process {
        var pid: pid_t
        var bundle: String
        var running = false
    }

    @MainActor private final class Token {
        let cancel: @MainActor () -> Void
        init(_ cancel: @escaping @MainActor () -> Void) { self.cancel = cancel }
        isolated deinit { cancel() }
    }

    var objects: [AudioObjectID: Process] = [:]
    var list: Changed?
    var inputs: [AudioObjectID: Changed] = [:]
    var listUnavailable = false
    var notifyOnInputRegistration = false
    var runningChanges: [AudioObjectID: Changed] = [:]
    var tick: Changed?
    private(set) var pollLeeways: [DispatchTimeInterval] = []
    var registrations = 0
    var unavailable = Set<AudioObjectID>()

    func processes() -> [AudioObjectID] { Array(objects.keys) }
    func identity(_ object: AudioObjectID) -> (pid: pid_t, bundle: String)? {
        objects[object].map { ($0.pid, $0.bundle) }
    }
    func running(_ object: AudioObjectID) -> Bool { objects[object]?.running == true }
    func poll(every interval: DispatchTimeInterval, leeway: DispatchTimeInterval,
              _ tick: @escaping Changed) -> @MainActor () -> Void {
        #expect(interval == .milliseconds(100) && self.tick == nil)
        pollLeeways.append(leeway)
        self.tick = tick
        return { [weak self] in self?.tick = nil }
    }
    func observe(_ object: AudioObjectID, _ key: AudioObjectPropertySelector,
                 _ changed: @escaping Changed) -> AnyObject? {
        if key == kAudioHardwarePropertyProcessObjectList {
            #expect(object == AudioObjectID(kAudioObjectSystemObject))
            guard !listUnavailable else { return nil }
            list = changed
            return Token { [weak self] in self?.list = nil }
        }
        guard !unavailable.contains(object) else { return nil }
        if key == kAudioProcessPropertyIsRunning {
            runningChanges[object] = changed
            return Token { [weak self] in self?.runningChanges[object] = nil }
        }
        #expect(key == kAudioProcessPropertyIsRunningInput)
        registrations += 1
        inputs[object] = changed
        if notifyOnInputRegistration { changed() }
        return Token { [weak self] in self?.inputs[object] = nil }
    }
    func set(_ active: Bool, object: AudioObjectID = 1) {
        objects[object]?.running = active
        inputs[object]?()
    }
}
#endif
