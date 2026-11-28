#if os(macOS)
import Darwin
import Foundation
import Testing
@testable import HailDaemonKit

@Suite struct OwnerClipTests {
    struct Home {
        let root = FakeRightyo.physical(TestScratch.directory.appendingPathComponent(UUID().uuidString))
        var directory: URL { root.appendingPathComponent(".local/share/rightyo-fixtures/recordings") }
        var staging: URL { directory.appendingPathComponent(OwnerClipFile.stageDirectoryName) }
        func recordings() throws -> [String] {
            let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            if files.contains(OwnerClipFile.stageDirectoryName) {
                #expect(try FileManager.default.contentsOfDirectory(atPath: staging.path).isEmpty)
            }
            return files.filter { $0 != OwnerClipFile.stageDirectoryName }
        }
        var output: URL { directory.appendingPathComponent("example.wav") }
        init() throws { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func pipeWritesExcludePrivateWithheldAndEvictedBytesEvenWhenAlreadyQueued() async throws {
        let home = try Home()
        defer { home.remove() }
        var pipeFD: [Int32] = [0, 0]
        try #require(pipe(&pipeFD) == 0)
        let reader = FileHandle(fileDescriptor: pipeFD[0], closeOnDealloc: true)
        let permission = ClipCapturePermission(child: ClipRecordingGeneration(), daemon: nil)
        let worker = DispatchQueue(label: "synthetic.clip")
        let writer = RightyoStdinWriter(input: pipeFD[1], exit: RightyoExitLatch(),
                                        timing: .init(backlogBytes: 8, backlogAge: 60), writer: worker)
        let clock = ClipTestClock()
        let clip = try OwnerClip(seconds: 1, name: "example", home: home.root, clock: clock.clock)
        worker.suspend()
        #expect(writer.write(Data(repeating: 42, count: 8), clipPermission: permission))
        #expect(writer.write(Data([5, 6])))
        #expect(writer.startClip(clip, permission: permission))
        #expect(writer.withhold(byteCount: 8, leadingSilenceBytes: 3_200, clipPermission: permission))
        let publicPCM = Data([1, 2, 3, 4])
        #expect(writer.write(publicPCM, clipPermission: permission))
        worker.resume()
        worker.sync {}
        clock.expire()
        let result = await clip.result()
        writer.close(abandon: false)
        let captured = Data(repeating: 0, count: 3_200) + publicPCM
        #expect(try reader.readToEnd() == Data([5, 6]) + captured)
        #expect(result.saved && result.bytes == captured.count)
        let wav = try Data(contentsOf: home.output)
        #expect(wav.dropFirst(44) == captured)
        #expect(Array(wav[20..<36]) == [1, 0, 1, 0, 128, 62, 0, 0, 0, 125, 0, 0, 2, 0, 16, 0])
        #expect(String(bytes: wav[0..<4], encoding: .utf8) == "RIFF")
        #expect(String(bytes: wav[8..<16], encoding: .utf8) == "WAVEfmt ")
        #expect(String(bytes: wav[36..<40], encoding: .utf8) == "data")
        #expect(Array(wav[40..<44]) == [132, 12, 0, 0])
        #expect(Array(wav[4..<8]) == [168, 12, 0, 0])
        #expect(try permissions(home.directory) == 0o700)
        #expect(try permissions(home.output) == 0o600)
    }

    @Test func deadlineAndSampleCapAreIndependentOfAnyWaiter() async throws {
        let home = try Home()
        defer { home.remove() }
        let clock = ClipTestClock(), emptyClock = ClipTestClock()
        let clip = try OwnerClip(seconds: 1, name: "example.wav", home: home.root, clock: clock.clock)
        clip.start()
        let empty = try OwnerClip(seconds: 1, name: "empty", home: home.root, clock: emptyClock.clock)
        empty.start()
        let pcm = Data(repeating: 7, count: 32_002)
        clip.append(pcm, offset: 0, count: pcm.count)
        clock.expire()
        emptyClock.expire()
        empty.append(Data([8, 9]), offset: 0, count: 2)
        #expect(await empty.result() == .init(reason: "noAudio", milliseconds: 1_000, bytes: 0))
        #expect(await clip.result() == .init(reason: "saved", milliseconds: 1_000, bytes: 32_000))
        #expect(try Data(contentsOf: home.output).dropFirst(44) == pcm.prefix(32_000))
    }

    @Test func refusesUnsafeNamesDurationsAndDestinations() throws {
        let home = try Home()
        defer { home.remove() }
        let names = ["", ".", "..", "a..b", "../out", "/out", "a/b", "a\\b", "bad\nline",
                     String(repeating: "a", count: 65)]
        for name in names {
            #expect(throws: OwnerClipFile.Failure.invalidName) { try OwnerClipFile(name: name, home: home.root) }
        }
        for seconds in [-1, 0, 16, Int.max] {
            #expect(throws: OwnerClip.Failure.invalidDuration) {
                try OwnerClip(seconds: seconds, name: "example", home: home.root)
            }
        }
        _ = try OwnerClip(seconds: 15, name: String(repeating: "a", count: 64), home: home.root)
        #expect(chmod(home.directory.path, 0o755) == 0)
        #expect(throws: OwnerClipFile.Failure.unsafeDirectory) { try OwnerClipFile(name: "example", home: home.root) }
    }

    @Test func symlinkAncestorsAndLateNameCollisionsAreRefused() throws {
        let home = try Home(), outside = try Home()
        defer { home.remove(); outside.remove() }
        let local = home.root.appendingPathComponent(".local")
        try FileManager.default.createSymbolicLink(at: local, withDestinationURL: outside.root)
        #expect(throws: OwnerClipFile.Failure.unsafeDirectory) { try OwnerClipFile(name: "example", home: home.root) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.root.path).isEmpty)
        try FileManager.default.removeItem(at: local)
        let file = try OwnerClipFile(name: "example", home: home.root)
        let sentinel = Data([9, 10])
        try sentinel.write(to: home.output)
        #expect(throws: OwnerClipFile.Failure.exists) { try file.save(Data([1, 0])) }
        #expect(throws: OwnerClipFile.Failure.exists) { try OwnerClipFile(name: "example", home: home.root) }
        #expect(try Data(contentsOf: home.output) == sentinel)
    }

    @Test func directoryIsRecheckedAfterTheClip() throws {
        let home = try Home(), moved = try Home()
        defer { home.remove(); moved.remove() }
        let file = try OwnerClipFile(name: "example", home: home.root)
        let retired = moved.root.appendingPathComponent("retired")
        try FileManager.default.moveItem(at: home.directory, to: retired)
        try FileManager.default.createSymbolicLink(at: home.directory, withDestinationURL: retired)
        #expect(throws: OwnerClipFile.Failure.unsafeDirectory) { try file.save(Data([1, 0])) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: retired.path).isEmpty)
    }

    @Test func leaderExitWithEOFPendingDiscardsTheWrittenPrefix() async throws {
        let home = try Home()
        defer { home.remove() }
        let clock = ClipTestClock()
        let clip = try OwnerClip(seconds: 1, name: "example", home: home.root, clock: clock.clock)
        let replacement = try OwnerClip(seconds: 1, name: "other", home: home.root)
        var descriptors: [Int32] = [-1, -1]
        try #require(pipe(&descriptors) == 0)
        let reader = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
        let permission = ClipCapturePermission(child: ClipRecordingGeneration(), daemon: nil)
        let worker = DispatchQueue(label: "synthetic.terminal")
        let exit = RightyoExitLatch()
        let writer = RightyoStdinWriter(input: descriptors[1], exit: exit, timing: .init(), writer: worker)
        defer { writer.close(abandon: true) }
        #expect(writer.startClip(clip, permission: permission))
        #expect(writer.write(Data([23, 24]), clipPermission: permission))
        worker.sync {}
        #expect(try reader.read(upToCount: 2) == Data([23, 24]))
        exit.signal(.exited(0))
        #expect(!writer.startClip(replacement, permission: permission))
        clock.expire()
        let result = await clip.result()
        #expect(result.reason == "streamChanged" && result.bytes == 2)
        #expect(try home.recordings().isEmpty)
    }

    private func permissions(_ url: URL) throws -> Int {
        try #require(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }
}
#endif
