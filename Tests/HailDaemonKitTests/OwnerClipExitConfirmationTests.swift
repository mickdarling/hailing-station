#if os(macOS)
import Darwin
import Foundation
import Testing
@testable import HailDaemonKit

@Suite struct OwnerClipExitConfirmationTests {
    @Test(arguments: [true, false])
    func offCannotExposeAChunkTheChildSnapshottedPrivate(_ positioned: Bool) async throws {
        let home = try OwnerClipTests.Home()
        defer { home.remove() }
        let clock = ClipTestClock()
        let clip = try OwnerClip(seconds: 1, name: "example", home: home.root, clock: clock.clock)
        let (input, inputFD) = try pipeEndpoints()
        let (controlInput, controlFD) = try pipeEndpoints()
        let control = RightyoControlWriter(controlFD)
        let worker = DispatchQueue(label: "synthetic.positioned-off")
        let writer = RightyoStdinWriter(input: inputFD, exit: RightyoExitLatch(),
                                       timing: .init(backlogBytes: 8, backlogAge: 60), writer: worker)
        defer { writer.close(abandon: true) }
        let duck = AmbientDuckControl()
        let started = positioned ? #"{"duck":{"version":3},"capabilities":{"duck_after_sample":1}}"#
            : #"{"duck":{"version":3}}"#
        #expect(duck.observe(started: Data(started.utf8), output: .init(input: writer, control: control),
                             write: control.duck) == .kept)
        func permission() -> ClipCapturePermission? { duck.withPCMAdmission { $0.clipPermission(daemon: nil) } }
        let boundaryChunk = Data([10, 11, 12, 13, 14, 15, 16, 17])
        withPausedClipWriter(worker) {
            #expect(writer.write(Data([1, 2, 3, 4, 5, 6]), clipPermission: permission()))
            #expect(duck.report(true, write: control.duck))
            #expect(duck.acknowledge() == .counted)
            #expect(duck.report(false, write: control.duck))
            #expect(permission() == nil)
            // This evicts the six queued bytes the positioned off counted. The new chunk straddles sample 3.
            #expect(writer.write(boundaryChunk, clipPermission: permission()))
        }
        try verifyChildTransition(input: input, control: control, controlInput: controlInput,
                                  positioned: positioned, boundaryChunk: boundaryChunk)
        // The child is public now, but its proof has not arrived. Even PCM still queued when it arrives is excluded.
        try withPausedClipWriter(worker) {
            #expect(writer.write(Data([23, 24]), clipPermission: permission()))
            #expect(permission() == nil)
            try receiveAppliedOff(for: duck)
            let confirmed = try #require(permission())
            #expect(writer.startClip(clip, permission: confirmed))
            #expect(writer.write(Data([25, 26]), clipPermission: confirmed))
        }
        #expect(try input.read(upToCount: 4) == Data([23, 24, 25, 26]))
        clock.expire()
        #expect(await clip.result().saved)
        #expect(try Data(contentsOf: home.output).dropFirst(44) == Data([25, 26]))
    }

    private func verifyChildTransition(input: FileHandle, control: RightyoControlWriter, controlInput: FileHandle,
                                       positioned: Bool, boundaryChunk: Data) throws {
        var child = ClipChunkPrivacy()
        let written = try #require(try input.read(upToCount: boundaryChunk.count))
        child.begin(written)
        #expect(written == boundaryChunk)
        #expect(child.chunkWasPrivate)
        // Delay reading the control pipe until the child is already processing the whole private chunk.
        control.close()
        let commands = try #require(try controlInput.readToEnd())
        try child.readControls(commands, positioned: positioned)
        #expect(child.confirmationReady == !positioned)
        child.finish()
        #expect(child.confirmationReady && child.privateBytes == boundaryChunk)
    }

    private func receiveAppliedOff(for duck: AmbientDuckControl) throws {
        var descriptors: [Int32] = [-1, -1]
        try #require(pipe(&descriptors) == 0)
        let receipt = RightyoPrivacyOffReceipt()
        receipt.observe(duck.confirmPublic)
        let output = FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)
        let line = "rightyo: privacy off: discarded=0 diarizer_private_frames=0 forget=skipped\n"
        try output.write(contentsOf: Data(line.utf8))
        try output.close()
        RightyoChildProcess.drainErrors(descriptors[0], onPrivacyOff: receipt.notify, counting: { _ in })
    }

    private func pipeEndpoints() throws -> (FileHandle, Int32) {
        var descriptors: [Int32] = [-1, -1]
        try #require(pipe(&descriptors) == 0)
        return (FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true), descriptors[1])
    }
}

/// RightyO snapshots privacy for the entire chunk. A positioned off is applied only after it finishes processing.
private struct ClipChunkPrivacy {
    private var ducked = true
    private var chunk = Data(), processed = 0, pendingOff: Int?
    private(set) var confirmationReady = false
    private(set) var chunkWasPrivate = false
    private(set) var privateBytes = Data()

    mutating func begin(_ pcm: Data) {
        chunk = pcm
        chunkWasPrivate = ducked
    }

    mutating func readControls(_ data: Data, positioned: Bool) throws {
        let commands = try #require(String(bytes: data, encoding: .utf8))
        let lines = commands.split(separator: "\n").map(String.init)
        let off = positioned ? #"{"duck":false,"after_sample":3}"# : #"{"duck":false}"#
        try #require(lines == [#"{"duck":true}"#, off])
        if positioned { pendingOff = 3 } else { applyOff() }
    }

    mutating func finish() {
        if chunkWasPrivate { privateBytes.append(chunk) }
        processed += chunk.count / 2
        if let pendingOff, processed >= pendingOff { applyOff() }
    }

    private mutating func applyOff() {
        ducked = false
        confirmationReady = true
        pendingOff = nil
    }
}

func withPausedClipWriter(_ worker: DispatchQueue, work: () throws -> Void) rethrows {
    worker.suspend()
    defer {
        worker.resume()
        worker.sync {}
    }
    try work()
}
#endif
