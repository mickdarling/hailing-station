#if os(macOS)
import Darwin
import Foundation
import Testing
@testable import HailDaemonKit

@Suite struct OwnerClipStorageRaceTests {
    @Test func aLateReplacementSurvivesFailureAfterTheWAVHeader() throws {
        let home = try OwnerClipTests.Home()
        defer { home.remove() }
        let file = try OwnerClipFile(name: "example", home: home.root)
        let sentinel = Data([9, 10])
        #expect(throws: OwnerClipFile.Failure.writeFailed) {
            try file.stage(Data([1, 2])) { _, _ in
                #expect(!FileManager.default.fileExists(atPath: home.output.path))
                try sentinel.write(to: home.output, options: .withoutOverwriting)
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        #expect(try Data(contentsOf: home.output) == sentinel)
        #expect(try home.recordings() == ["example.wav"])
    }

    @Test func stageCleanupDoesNotFollowAReplacementDirectoryAfterAWriteError() throws {
        let home = try OwnerClipTests.Home()
        defer { home.remove() }
        let file = try OwnerClipFile(name: "example", home: home.root)
        let retired = home.directory.appendingPathComponent("retired")
        let sentinel = Data([9, 10])
        var replacement: URL?
        #expect(throws: OwnerClipFile.Failure.writeFailed) {
            try file.stage(Data([1, 2])) { handle, _ in
                let stagePath = try Self.path(of: handle)
                try FileManager.default.moveItem(at: home.staging, to: retired)
                try FileManager.default.createDirectory(at: home.staging, withIntermediateDirectories: true)
                try sentinel.write(to: stagePath, options: .withoutOverwriting)
                replacement = stagePath
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        #expect(try Data(contentsOf: #require(replacement)) == sentinel)
        #expect(try FileManager.default.contentsOfDirectory(atPath: retired.path).isEmpty)
    }

    @Test(arguments: [true, false])
    func replacingTheStagingDirectoryAfterTheCheckCannotRedirectTheOperation(_ publish: Bool) throws {
        let home = try OwnerClipTests.Home()
        defer { home.remove() }
        let file = try OwnerClipFile(name: "example", home: home.root)
        var source: URL?
        var staged: OwnerClipFile.Staged? = try file.stage(Data([1, 2])) { handle, pcm in
            source = try Self.path(of: handle)
            try handle.write(contentsOf: pcm)
        }
        let stagePath = try #require(source)
        let retired = home.directory.appendingPathComponent("retired-stage")
        let sentinel = Data([9, 10])
        let swap = {
            try FileManager.default.moveItem(at: home.staging, to: retired)
            try FileManager.default.createDirectory(at: home.staging, withIntermediateDirectories: true)
            try sentinel.write(to: stagePath, options: .withoutOverwriting)
        }
        if publish {
            try #require(staged).publish(beforeRename: swap)
            #expect(try Data(contentsOf: home.output).dropFirst(44) == Data([1, 2]))
        } else {
            try #require(staged).discard(beforeRemoval: swap)
            #expect(!FileManager.default.fileExists(atPath: home.output.path))
        }
        staged = nil
        #expect(try Data(contentsOf: stagePath) == sentinel)
        #expect(try FileManager.default.contentsOfDirectory(atPath: retired.path).isEmpty)
    }
}

extension OwnerClipStorageRaceTests {
    @Test func startupRemovesOnlyInterruptedDaemonPayloadsWithinRecordings() throws {
        let home = try OwnerClipTests.Home()
        defer { home.remove() }
        try OwnerClipFile.recoverInterruptedStages(home: home.root)
        let file = try OwnerClipFile(name: "example", home: home.root)
        let interrupted = home.staging.appendingPathComponent(".clip-" + UUID().uuidString)
        let unrelated = home.staging.appendingPathComponent(".clip-unrelated")
        let symlink = home.staging.appendingPathComponent(".clip-" + UUID().uuidString)
        let pcm = Data([1, 2])
        var staged: OwnerClipFile.Staged? = try file.stage(pcm) { handle, pcm in
            let path = try Self.path(of: handle)
            #expect(path.deletingLastPathComponent().path == home.staging.path)
            try handle.write(contentsOf: pcm)
            try FileManager.default.moveItem(at: path, to: interrupted)
        }
        try #require(staged != nil)
        let abandoned = home.staging.appendingPathComponent(".clip-" + UUID().uuidString)
        try pcm.write(to: abandoned)
        try #require(chmod(abandoned.path, 0o600) == 0)
        try OwnerClipFile.recoverInterruptedStages(home: home.root)
        #expect(try Data(contentsOf: interrupted).dropFirst(44) == pcm)
        #expect(!FileManager.default.fileExists(atPath: abandoned.path))
        staged = nil
        try pcm.write(to: unrelated)
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: unrelated)
        #expect(try Data(contentsOf: interrupted).dropFirst(44) == pcm)
        try OwnerClipFile.recoverInterruptedStages(home: home.root)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: home.staging.path))
            == [unrelated.lastPathComponent, symlink.lastPathComponent])
        #expect(try Data(contentsOf: unrelated) == pcm)
        #expect(try FileManager.default.contentsOfDirectory(atPath: home.directory.path) == [
            OwnerClipFile.stageDirectoryName
        ])
    }

    @Test func recordingsStageAndPublishedFileHavePrivateOwnerModes() throws {
        let home = try OwnerClipTests.Home()
        defer { home.remove() }
        let file = try OwnerClipFile(name: "example", home: home.root)
        try file.save(Data([1, 2]))
        for (url, mode) in [(home.directory, 0o700), (home.staging, 0o700), (home.output, 0o600)] {
            var info = stat()
            try #require(lstat(url.path, &info) == 0)
            #expect(info.st_uid == getuid())
            #expect(info.st_mode & 0o7777 == mode_t(mode))
        }
        try #require(chmod(home.staging.path, 0o755) == 0)
        #expect(throws: OwnerClipFile.Failure.unsafeDirectory) {
            try OwnerClipFile(name: "other", home: home.root).save(Data([1, 2]))
        }
        #expect(throws: OwnerClipFile.Failure.unsafeDirectory) {
            try OwnerClipFile.recoverInterruptedStages(home: home.root)
        }
        var info = stat()
        try #require(lstat(home.staging.path, &info) == 0)
        #expect(info.st_mode & 0o7777 == 0o755)
    }

    private static func path(of file: FileHandle) throws -> URL {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let result = fcntl(file.fileDescriptor, F_GETPATH, &buffer)
        try #require(result == 0)
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let path = try #require(String(bytes: bytes, encoding: .utf8))
        return URL(fileURLWithPath: path)
    }

    @Test func homeACLCheckStaysOnThePinnedInodeWhenAnAncestorMoves() throws {
        let root = try OwnerClipTests.Home()
        defer { root.remove() }
        let parent = root.root.appendingPathComponent("parent")
        let home = parent.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let acl = Process()
        acl.executableURL = URL(fileURLWithPath: "/bin/chmod")
        acl.arguments = ["+a", "everyone allow add_file", home.path]
        try acl.run()
        acl.waitUntilExit()
        try #require(acl.terminationStatus == 0)
        #expect(throws: OwnerClipFile.Failure.unsafeDirectory) { try OwnerClipFile(name: "example", home: home) }
        let descriptor = open(home.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        try FileManager.default.moveItem(at: parent, to: root.root.appendingPathComponent("retired"))
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        #expect(!CodexLauncher.aclAllowsChanges(folder: home.path))
        #expect(OwnerClipFile.directoryAllowsChanges(descriptor))
        try #require(chmod(parent.path, 0o777) == 0)
        #expect(throws: OwnerClipFile.Failure.unsafeDirectory) { try OwnerClipFile(name: "example", home: home) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: home.path).isEmpty)
    }
}

/// The deadline can fire even if its task has not started waiting yet.
final class ClipTestClock: Sendable {
    private let instant = AmbientGapTestClock()
    private let signal = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
    let waiting = ObservedCounter()
    var clock: OwnerClip.Clock {
        .init(now: { self.instant.now }, waitUntil: { _ in
            self.waiting.increment()
            for await _ in self.signal.stream { break }
        })
    }

    func advance(_ duration: Duration) { instant.advance(duration) }

    func expire(after duration: Duration = .seconds(1)) {
        instant.advance(duration)
        signal.continuation.yield()
        signal.continuation.finish()
    }
}
#endif
