import Dispatch
@testable import HailAEC3Canceller
import HailCore
import Synchronization
import Testing

struct AEC3FailureTests {
    private let format = EchoPCMFormat(sampleRate: 16_000, channels: 1)

    @Test(arguments: [16_000, 32_000, 48_000], [1, 2])
    func acceptsSupportedFormats(rate: Int, channels: Int) throws {
        let format = EchoPCMFormat(sampleRate: rate, channels: channels)
        let canceller = AEC3EchoCanceller()
        try canceller.configure(format: format)
        let samples = [Int16](repeating: 0, count: rate / 100 * channels)
        let frame = EchoPCMFrame(format: format, startSample: 0, samples: samples)
        try canceller.render(reference: frame)
        let result = try canceller.process(capture: frame)
        let expectedLatency: [Int: Int64] = [16_000: 288, 32_000: 580, 48_000: 910]
        #expect(canceller.outputLatencySamples == expectedLatency[rate])
        #expect(result.frame.startSample == -canceller.outputLatencySamples)
        #expect(result.frame.samples == samples)
        #expect(result.diagnostics.requiresMasking)
        #expect(result.diagnostics.coarseERLEDecibels == nil)
    }

    @Test(arguments: [EchoPCMFormat(sampleRate: 44_100, channels: 1),
                      EchoPCMFormat(sampleRate: 16_000, channels: 3),
                      EchoPCMFormat(sampleRate: 0, channels: 0)])
    func unsupportedFormatsFailClosed(unsupported: EchoPCMFormat) throws {
        let canceller = AEC3EchoCanceller()
        try canceller.configure(format: format)
        #expect(throws: EchoCancellerError.unsupportedFormat) { try canceller.configure(format: unsupported) }
        #expect(canceller.diagnostics == EchoDiagnostics(state: .failed(.unsupportedFormat)))
        #expect(throws: EchoCancellerError.unsupportedFormat) { try canceller.process(capture: validFrame) }
    }

    @Test func invalidReferenceAndCaptureFailClosed() throws {
        let stereo = EchoPCMFormat(sampleRate: 16_000, channels: 2)
        let cases = [
            EchoPCMFrame(format: stereo, startSample: 0, samples: [1]),
            EchoPCMFrame(format: stereo, startSample: 0, samples: []),
            EchoPCMFrame(format: stereo, startSample: .max, samples: [1, 2]),
            validFrame
        ]
        let canceller = AEC3EchoCanceller()
        for frame in cases {
            try canceller.configure(format: stereo)
            #expect(throws: EchoCancellerError.invalidFrame) { try canceller.render(reference: frame) }
            #expect(canceller.diagnostics == EchoDiagnostics(state: .failed(.invalidFrame)))
            canceller.reset()
            try canceller.configure(format: stereo)
            #expect(throws: EchoCancellerError.invalidFrame) { try canceller.process(capture: frame) }
            #expect(canceller.diagnostics.requiresMasking)
            canceller.reset()
        }
        try canceller.configure(format: format)
        let unrepresentable = EchoPCMFrame(format: format, startSample: .min, samples: [1])
        #expect(throws: EchoCancellerError.invalidFrame) { try canceller.process(capture: unrepresentable) }
        #expect(canceller.diagnostics == EchoDiagnostics(state: .failed(.invalidFrame)))
    }

    @Test(arguments: NativeFailure.allCases)
    func nativeFailuresPersistUntilReset(failure: NativeFailure) throws {
        let injection = FailureInjection(failure: failure)
        let canceller = AEC3EchoCanceller(calls: injection.calls(), executor: aec3Inline)
        if failure == .create {
            #expect(throws: EchoCancellerError.processingFailed) { try canceller.configure(format: format) }
        } else {
            try canceller.configure(format: format)
            #expect(throws: EchoCancellerError.processingFailed) { try canceller.process(capture: validFrame) }
        }
        #expect(canceller.diagnostics == EchoDiagnostics(state: .failed(.processingFailed)))
        #expect(injection.destroyedHandles == (failure == .create ? 0 : 1))
        injection.failure = nil
        #expect(throws: EchoCancellerError.processingFailed) { try canceller.render(reference: validFrame) }
        #expect(throws: EchoCancellerError.processingFailed) { try canceller.process(capture: validFrame) }
        #expect(throws: EchoCancellerError.processingFailed) { try canceller.configure(format: format) }
        canceller.reset()
        #expect(canceller.diagnostics.state == .unconfigured)
        try canceller.configure(format: format)
        let first = try canceller.process(capture: validFrame)
        #expect(first.diagnostics.requiresMasking)
        #expect(first.frame.samples.allSatisfy { $0 == 0 })
    }

    @Test func unavailableDelayKeepsOutputMaskedAfterWarmUp() throws {
        var calls = AEC3NativeCalls()
        calls.delay = { _ in -4 } // HAIL_AEC3_DELAY_UNAVAILABLE
        let canceller = AEC3EchoCanceller(calls: calls, executor: aec3Inline)
        try canceller.configure(format: format)
        let frame = EchoPCMFrame(format: format, startSample: 0, samples: [Int16](repeating: 99, count: 4_000))
        let result = try canceller.process(capture: frame)
        #expect(result.diagnostics == EchoDiagnostics(state: .adapting))
        #expect(result.frame.samples.allSatisfy { $0 == 0 })
    }

    @Test(arguments: [0, 320])
    func inFlightNativeFailureLatchesAfterOverlapOrGap(newStart: Int64) throws {
        let workerQueue = DispatchQueue(label: "AEC3FailureTests")
        let entered = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let firstCall = Mutex(true)
        var calls = AEC3NativeCalls()
        calls.render = { _, _, _ in 0 }
        calls.capture = { _, _, _ in
            let shouldFail = firstCall.withLock { first in
                defer { first = false }
                return first
            }
            guard shouldFail else { return 0 }
            entered.signal()
            _ = resume.wait(timeout: .now() + .seconds(10))
            return -3
        }
        calls.delay = { _ in 80 }
        let canceller = AEC3EchoCanceller(calls: calls, executor: { workerQueue.async(execute: $0) }, nativeLag: 0)
        defer { resume.signal() }
        try canceller.configure(format: format)
        _ = try canceller.process(capture: validFrame)
        try #require(entered.wait(timeout: .now() + .seconds(5)) == .success)

        let discontinuity = EchoPCMFrame(format: format, startSample: newStart, samples: validFrame.samples)
        let masked = try canceller.process(capture: discontinuity)
        #expect(masked.diagnostics.requiresMasking && masked.frame.samples.allSatisfy { $0 == 0 })
        #expect(canceller.diagnostics.state == .adapting)
        resume.signal()
        workerQueue.sync {}

        #expect(canceller.diagnostics == EchoDiagnostics(state: .failed(.processingFailed)))
        #expect(throws: EchoCancellerError.processingFailed) { try canceller.process(capture: discontinuity) }
        #expect(throws: EchoCancellerError.processingFailed) { try canceller.configure(format: format) }
        canceller.reset()
        try canceller.configure(format: format)
        let warmUp = EchoPCMFrame(format: format, startSample: 0, samples: Array(repeating: 99, count: 3_360))
        _ = try canceller.process(capture: warmUp)
        workerQueue.sync {}
        let next = EchoPCMFrame(format: format, startSample: 3_360, samples: validFrame.samples)
        let recovered = try canceller.process(capture: next)
        #expect(recovered.diagnostics.state == .ready)
        #expect(recovered.frame.samples == validFrame.samples)
    }

    private var validFrame: EchoPCMFrame {
        EchoPCMFrame(format: format, startSample: 0, samples: [Int16](repeating: 99, count: 160))
    }
}

enum NativeFailure: CaseIterable {
    case create, render, capture, delay
}

private final class FailureInjection: Sendable {
    private let selectedFailure: Mutex<NativeFailure?>
    private let destructionCount = Mutex(0)
    var failure: NativeFailure? {
        get { selectedFailure.withLock { $0 } }
        set { selectedFailure.withLock { $0 = newValue } }
    }
    var destroyedHandles: Int { destructionCount.withLock { $0 } }

    init(failure: NativeFailure) { selectedFailure = Mutex(failure) }

    func calls() -> AEC3NativeCalls {
        let native = AEC3NativeCalls()
        var calls = native
        calls.create = { rate, channels in
            self.failure == .create ? nil : native.create(rate, channels)
        }
        calls.render = { handle, frame, count in
            self.failure == .render ? -3 : native.render(handle, frame, count)
        }
        calls.capture = { handle, frame, count in
            self.failure == .capture ? -3 : native.capture(handle, frame, count)
        }
        calls.delay = { handle in self.failure == .delay ? -1 : native.delay(handle) }
        calls.destroy = { handle in
            if handle?.pointee != nil { self.destructionCount.withLock { $0 += 1 } }
            native.destroy(handle)
        }
        return calls
    }
}
