#if os(macOS)
import Darwin
import Foundation
import Testing
@testable import HailDaemonKit

@Suite struct OwnerClipStorageSafetyTests {
    @Test(arguments: [0o775, 0o777])
    func unsafeAncestorPermissionsRefuseBeforeCreatingRecordings(_ mode: Int) throws {
        let root = try OwnerClipTests.Home()
        defer { root.remove() }
        let parent = root.root.appendingPathComponent("parent")
        let home = parent.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try #require(chmod(parent.path, mode_t(mode)) == 0)
        #expect(throws: OwnerClipFile.Failure.unsafeDirectory) { try OwnerClipFile(name: "example", home: home) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: home.path).isEmpty)
    }

    @Test func rootAdminGroupWriteRequiresStickyProtection() {
        var info = stat()
        info.st_uid = 0
        info.st_gid = 80 // macOS admin
        info.st_mode = 0o775
        #expect(!OwnerClipFile.allowsAncestorMode(info))
        info.st_mode = 0o777
        #expect(!OwnerClipFile.allowsAncestorMode(info))
        info.st_mode = 0o1777
        #expect(OwnerClipFile.allowsAncestorMode(info))
        info.st_uid = 501
        #expect(!OwnerClipFile.allowsAncestorMode(info))
    }

    @Test func publicationRefusesAReplacedRecordingsDirectory() throws {
        let home = try OwnerClipTests.Home()
        defer { home.remove() }
        let file = try OwnerClipFile(name: "example", home: home.root)
        let staged = try file.stage(Data([1, 2]))
        let retired = home.root.appendingPathComponent("retired")
        #expect(throws: OwnerClipFile.Failure.unsafeDirectory) {
            try staged.publish {
                try FileManager.default.moveItem(at: home.directory, to: retired)
                _ = try OwnerClipFile(name: "example", home: home.root)
            }
        }
        staged.discard()
        #expect(try home.recordings().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: retired.path) == [OwnerClipFile.stageDirectoryName])
        #expect(try FileManager.default.contentsOfDirectory(atPath: retired.appendingPathComponent(
            OwnerClipFile.stageDirectoryName).path).isEmpty)
    }
}
#endif
