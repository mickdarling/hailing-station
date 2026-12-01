@testable import HailCore
import Testing

struct EchoCaptureAlignmentTests {
    private let format = EchoPCMFormat(sampleRate: 16_000, channels: 1)

    @Test func pairsUnequalCallbacksInOrderAndFillsConfirmedPlayoutSilence() throws {
        let alignment = try EchoCaptureAlignment(format: format, renderCapacity: 16, captureCapacity: 8)
        let generation = alignment.generation
        try alignment.recordPlayed(frame(100, [11, 12, 13]), at: time(0), generation: generation)
        try alignment.recordPlayoutSilence(startSample: 103, sampleCount: 2, at: time(3), generation: generation)
        try alignment.recordPlayed(frame(105, [14, 15, 16]), at: time(5), generation: generation)

        let processor = AlignmentOrderProbe()
        try processor.configure(format: format)
        let first = frame(200, [91])
        let second = frame(201, [92, 93, 94, 95, 96, 97])
        let firstOutput = try alignment.alignCapture(first, at: time(1), generation: generation)
        let secondOutput = try alignment.alignCapture(second, at: time(2), generation: generation)
        try submit(firstOutput, to: processor)
        try submit(secondOutput, to: processor)
        #expect(processor.calls == [
            .render(frame(200, [12])), .capture(first),
            .render(frame(201, [13, 0, 0, 14, 15, 16])), .capture(second)
        ])
    }

    @Test func masksTheEntireIntervalWhenTimingOrAnyRenderHistoryIsMissing() throws {
        let alignment = try EchoCaptureAlignment(format: format, renderCapacity: 4, captureCapacity: 4)
        let generation = alignment.generation
        let unpaired = frame(500, [91])
        let initial = try alignment.alignCapture(unpaired, at: time(0), generation: generation)
        expectMasked(initial, matching: unpaired, reason: .timingUnavailable)

        try alignment.recordPlayed(frame(100, [11, 12]), at: time(0), generation: generation)
        let partial = frame(501, [92, 93])
        let missing = try alignment.alignCapture(partial, at: time(1), generation: generation)
        expectMasked(missing, matching: partial, reason: .missingRenderHistory)

        let newest = frame(102, [13, 14, 15, 16, 17, 18])
        let evicted = try alignment.recordPlayed(newest, at: time(2), generation: generation)
        #expect(evicted == 4)
        let behind = frame(503, [94])
        let overwritten = try alignment.alignCapture(behind, at: time(3), generation: generation)
        expectMasked(overwritten, matching: behind, reason: .missingRenderHistory)

        let recovered = frame(504, [95, 96])
        let aligned = try alignment.alignCapture(recovered, at: time(4), generation: generation)
        let processor = AlignmentOrderProbe()
        try processor.configure(format: format)
        try submit(aligned, to: processor)
        #expect(processor.calls == [.render(frame(504, [15, 16])), .capture(recovered)])
    }

    @Test func discontinuitiesAndInvalidTimestampsFlushThePairingState() throws {
        let alignment = try EchoCaptureAlignment(format: format, renderCapacity: 8, captureCapacity: 4)
        let generation = alignment.generation
        try alignment.recordPlayed(frame(0, [11, 12, 13, 14]), at: time(0), generation: generation)

        let invalid = frame(50, [90])
        let invalidOutput = try alignment.alignCapture(invalid, at: nil, generation: generation)
        expectMasked(invalidOutput, matching: invalid, reason: .clock(.invalidTimestamp))
        let untimed = frame(50, [91])
        let untimedOutput = try alignment.alignCapture(untimed, at: time(0), generation: generation)
        expectMasked(untimedOutput, matching: untimed, reason: .timingUnavailable)

        try alignment.recordPlayed(frame(0, [21, 22]), at: time(0), generation: generation)
        #expect(throws: EchoCaptureAlignment.Failure.discontinuity) {
            try alignment.recordPlayed(frame(3, [23, 24]), at: time(3), generation: generation)
        }
        let unknown = frame(51, [92])
        let unknownOutput = try alignment.alignCapture(unknown, at: time(1), generation: generation)
        expectMasked(unknownOutput, matching: unknown, reason: .timingUnavailable)

        try alignment.recordPlayed(frame(0, [31, 32, 33]), at: time(0), generation: generation)
        let discontinuous = frame(53, [93])
        let discontinuousOutput = try alignment.alignCapture(discontinuous, at: time(3), generation: generation)
        expectMasked(discontinuousOutput, matching: discontinuous, reason: .discontinuity)
    }

    @Test func masksCaptureThatExceedsTheCaptureRing() throws {
        let alignment = try EchoCaptureAlignment(format: format, renderCapacity: 4, captureCapacity: 2)
        let generation = alignment.generation
        try alignment.recordPlayed(frame(100, [1, 2, 3, 4]), at: time(0), generation: generation)
        let oversized = frame(200, [91, 92, 93])
        let output = try alignment.alignCapture(oversized, at: time(0), generation: generation)
        expectMasked(output, matching: oversized, reason: .missingCaptureHistory)
    }

    @Test(arguments: [false, true])
    func rejectsRetiredGenerationWhenSamplePositionsAreReused(reconfigure: Bool) throws {
        let alignment = try EchoCaptureAlignment(format: format, renderCapacity: 8, captureCapacity: 8)
        let retired = alignment.generation
        let input = frame(0, [91, 92])
        try alignment.recordPlayed(frame(0, [1, 2, 3, 4]), at: time(0), generation: retired)
        _ = try alignment.alignCapture(input, at: time(0), generation: retired)

        let fresh = reconfigure
            ? try alignment.reconfigure(format: format, renderCapacity: 4, captureCapacity: 4)
            : alignment.reset()
        #expect(throws: EchoCaptureAlignment.Failure.staleGeneration) {
            try alignment.recordPlayed(frame(0, [41, 42]), at: time(0), generation: retired)
        }
        #expect(throws: EchoCaptureAlignment.Failure.staleGeneration) {
            try alignment.recordPlayoutSilence(startSample: 0, sampleCount: 2, at: time(0), generation: retired)
        }
        #expect(throws: EchoCaptureAlignment.Failure.staleGeneration) {
            try alignment.alignCapture(input, at: time(0), generation: retired)
        }

        let first = try alignment.alignCapture(input, at: time(0), generation: fresh)
        expectMasked(first, matching: input, reason: .timingUnavailable)
        try alignment.recordPlayed(frame(0, [11, 12, 13, 14]), at: time(0), generation: fresh)
        let next = frame(2, [93, 94])
        let output = try alignment.alignCapture(next, at: time(2), generation: fresh)
        let processor = AlignmentOrderProbe()
        try processor.configure(format: format)
        try submit(output, to: processor)
        #expect(processor.calls == [.render(frame(2, [13, 14])), .capture(next)])
    }

    private func frame(_ start: Int64, _ samples: [Int16]) -> EchoPCMFrame {
        EchoPCMFrame(format: format, startSample: start, samples: samples)
    }

    private func time(_ offset: UInt64) -> UInt64 {
        1_000_000_000 + offset * 62_500
    }

    private func expectMasked(
        _ output: EchoCaptureAlignment.Output, matching input: EchoPCMFrame, reason: EchoCaptureAlignment.Failure
    ) {
        let placeholder: EchoPCMFrame
        let diagnostics: EchoDiagnostics
        let actualReason: EchoCaptureAlignment.Failure
        switch output {
        case .masked(let frame, let health, let failure):
            (placeholder, diagnostics, actualReason) = (frame, health, failure)
        case .aligned:
            Issue.record("Expected masked capture")
            return
        }
        #expect(placeholder == frame(input.startSample, Array(repeating: 0, count: input.samples.count)))
        #expect(diagnostics == EchoDiagnostics(state: .outputUnavailable))
        #expect(diagnostics.requiresMasking)
        #expect(actualReason == reason)
    }

    private func submit(_ output: EchoCaptureAlignment.Output, to processor: any FrameEchoCanceller) throws {
        guard case .aligned(let reference, let capture) = output else {
            Issue.record("Expected aligned render and capture")
            return
        }
        try processor.render(reference: reference)
        let processed = try processor.process(capture: capture)
        #expect(processed.frame == capture)
        #expect(!processed.diagnostics.requiresMasking)
    }
}

private final class AlignmentOrderProbe: FrameEchoCanceller {
    enum Call: Equatable {
        case render(EchoPCMFrame), capture(EchoPCMFrame)
    }

    let outputLatencySamples: Int64 = 0
    private let passthrough = PassthroughEchoCanceller()
    private(set) var calls: [Call] = []
    var diagnostics: EchoDiagnostics { passthrough.diagnostics }

    func configure(format: EchoPCMFormat) throws(EchoCancellerError) {
        try passthrough.configure(format: format)
    }

    func render(reference: EchoPCMFrame) throws(EchoCancellerError) {
        try passthrough.render(reference: reference)
        calls.append(.render(reference))
    }

    func process(capture: EchoPCMFrame) throws(EchoCancellerError)
        -> (frame: EchoPCMFrame, diagnostics: EchoDiagnostics) {
        guard case .render(let reference)? = calls.last,
              reference.startSample == capture.startSample, reference.endSample == capture.endSample else {
            throw .invalidFrame
        }
        calls.append(.capture(capture))
        return try passthrough.process(capture: capture)
    }

    func reset() {
        passthrough.reset()
        calls.removeAll()
    }
}
