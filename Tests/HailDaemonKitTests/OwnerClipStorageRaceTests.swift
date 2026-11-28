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
        #expect(try FileManager.default.contentsOfDirectory(atPath: home.directory.path) == ["example.wav"])
    }

    @Test func stagingCleanupPreservesAReplacementAtTheStagingName() throws {
        let home = try OwnerClipTests.Home()
        defer { home.remove() }
        let file = try OwnerClipFile(name: "example", home: home.root)
        let sentinel = Data([9, 10])
        let retired = home.root.appendingPathComponent("retired")
        #expect(throws: OwnerClipFile.Failure.writeFailed) {
            try file.stage(Data([1, 2])) { _, _ in
                let stagedName = try #require(FileManager.default.contentsOfDirectory(atPath: home.directory.path)
                    .first { $0.hasPrefix(".clip-") })
                let staged = home.directory.appendingPathComponent(stagedName)
                try FileManager.default.moveItem(at: staged, to: retired)
                try sentinel.write(to: staged, options: .withoutOverwriting)
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        let files = try FileManager.default.contentsOfDirectory(at: home.directory, includingPropertiesForKeys: nil)
        #expect(files.count == 1)
        #expect(try Data(contentsOf: #require(files.first)) == sentinel)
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
    var clock: OwnerClip.Clock {
        .init(now: { self.instant.now }, waitUntil: { _ in for await _ in self.signal.stream { break } })
    }

    func expire(after duration: Duration = .seconds(1)) {
        instant.advance(duration)
        signal.continuation.yield()
        signal.continuation.finish()
    }
}
#endif
