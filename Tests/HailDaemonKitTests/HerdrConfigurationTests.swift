import Darwin
import Foundation
import Testing
@testable import HailDaemonKit

@Suite struct HerdrConfigurationTests {
    @Test func herdrOptInOffSkipsRegistration() async throws {
        let registry = Registry()
        let opts = ["HAIL_HERDR_SESSION": "../ignored", "HAIL_HERDR_SOCKET": "/synthetic/never-open"]
        for environment in [opts, opts.merging(["HAIL_HERDR": "0"]) { _, new in new }] {
            try await HerdrConfiguration.registerIfEnabled(in: registry, environment: environment) { _, _ in
                Issue.record("disabled adapter logged an event")
            }
            #expect(await registry.kinds.isEmpty)
            #expect(try await registry.listing().isEmpty)
        }
        let enabled = opts.merging(["HAIL_HERDR": "1"]) { _, new in new }
        try await HerdrConfiguration.registerIfEnabled(in: registry, environment: enabled) { _, _ in
            Issue.record("registration should not open a socket")
        }
        #expect(await registry.kinds == ["herdr"])
    }

    @Test func herdrResolvesSocketOverrideAndNamedSession() throws {
        let home = "/synthetic/user-home"
        let enabled = ["HAIL_HERDR": "1"]
        #expect(try HerdrConfiguration(environment: enabled, home: home)?.socketPath ==
                "/synthetic/user-home/.config/herdr/herdr.sock")
        let namedOptions = ["HAIL_HERDR_SESSION": "isolated-1", "XDG_CONFIG_HOME": "/synthetic/config"]
        let named = enabled.merging(namedOptions) { _, new in new }
        #expect(try HerdrConfiguration(environment: named, home: home)?.socketPath ==
                "/synthetic/config/herdr/sessions/isolated-1/herdr.sock")
        let override = named.merging(["HAIL_HERDR_SOCKET": "/synthetic/custom.sock"]) { _, new in new }
        #expect(try HerdrConfiguration(environment: override, home: home)?.socketPath == "/synthetic/custom.sock")
        let unsafe = ["HAIL_HERDR": "1", "HAIL_HERDR_SESSION": ".."]
        #expect(throws: HerdrFailure.unsafePath) { try HerdrConfiguration(environment: unsafe, home: home) }
    }

    @Test func herdrRefusesUnsafeSocketMetadata() throws {
        let uid: uid_t = 501
        try HerdrSocketPath.checkSocket(metadata(mode: S_IFSOCK | 0o600, owner: uid), uid: uid)
        try HerdrSocketPath.checkSocket(metadata(mode: S_IFSOCK | 0o400, owner: uid), uid: uid)
        for mode in [S_IFREG | 0o600, S_IFLNK | 0o600, S_IFSOCK | 0o640, S_IFSOCK | 0o604, S_IFSOCK | 0o700] {
            #expect(throws: HerdrFailure.unsafePath) {
                try HerdrSocketPath.checkSocket(metadata(mode: mode, owner: uid), uid: uid)
            }
        }
        #expect(throws: HerdrFailure.unsafePath) {
            try HerdrSocketPath.checkSocket(metadata(mode: S_IFSOCK | 0o600, owner: 0), uid: uid)
        }
    }

    @Test func herdrRefusesUnsafeAncestorMetadata() throws {
        let uid: uid_t = 501
        try HerdrSocketPath.checkAncestor(metadata(mode: S_IFDIR | 0o755, owner: 0), uid: uid)
        try HerdrSocketPath.checkAncestor(metadata(mode: S_IFDIR | 0o700, owner: uid), uid: uid)
        for mode in [S_IFDIR | 0o775, S_IFDIR | 0o757, S_IFLNK | 0o700, S_IFREG | 0o700] {
            #expect(throws: HerdrFailure.unsafePath) {
                try HerdrSocketPath.checkAncestor(metadata(mode: mode, owner: uid), uid: uid)
            }
        }
        #expect(throws: HerdrFailure.unsafePath) {
            try HerdrSocketPath.checkAncestor(metadata(mode: S_IFDIR | 0o700, owner: uid + 1), uid: uid)
        }
    }

    @Test func herdrImmediateParentMustBeCallerOwnedAndPrivate() throws {
        let uid: uid_t = 501
        try HerdrSocketPath.checkPrivateParent(metadata(mode: S_IFDIR | 0o700, owner: uid), uid: uid)
        for owner in [uid, 0, uid + 1] {
            let mode = owner == uid ? 0o755 : 0o700
            #expect(throws: HerdrFailure.unsafePath) {
                try HerdrSocketPath.checkPrivateParent(metadata(mode: S_IFDIR | mode_t(mode), owner: owner), uid: uid)
            }
        }
    }

    @Test func herdrAllowsReadableAncestorsButRefusesReadableParents() throws {
        try withScratch { scratch, descriptor in
            let parent = scratch.appendingPathComponent("parent")
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            try bindFixtureSocket(at: parent.appendingPathComponent("fixture.sock"))
            try #require(chmod(scratch.path, 0o755) == 0)
            let path = ["parent", "fixture.sock"]
            _ = try HerdrSocketPath.inspect(path, relativeTo: descriptor, uid: getuid())
            try #require(chmod(parent.path, 0o710) == 0)
            #expect(throws: HerdrFailure.unsafePath) {
                try HerdrSocketPath.inspect(path, relativeTo: descriptor, uid: getuid())
            }
            try #require(chmod(parent.path, 0o700) == 0)
            try #require(chmod(scratch.path, 0o775) == 0)
            #expect(throws: HerdrFailure.unsafePath) {
                try HerdrSocketPath.inspect(path, relativeTo: descriptor, uid: getuid())
            }
        }
    }

    @Test func herdrRefusesRelativeDotAndNULPaths() {
        for path in ["synthetic.sock", "/synthetic/../synthetic.sock", "/synthetic/./socket", "/synthetic/\0.sock"] {
            #expect(throws: HerdrFailure.unsafePath) { try HerdrSocketPath.inspect(path) }
        }
    }
}

extension HerdrConfigurationTests {
    @Test func herdrDoesNotFollowAnAncestorSymlink() throws {
        try withScratch { scratch, descriptor in
            let folder = scratch.appendingPathComponent("folder")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let socket = folder.appendingPathComponent("fixture.sock")
            try bindFixtureSocket(at: socket)
            _ = try HerdrSocketPath.inspect(["folder", "fixture.sock"], relativeTo: descriptor, uid: getuid())
            try FileManager.default.createSymbolicLink(at: scratch.appendingPathComponent("link"),
                                                       withDestinationURL: folder)
            #expect(throws: HerdrFailure.unsafePath) {
                try HerdrSocketPath.inspect(["link", "fixture.sock"], relativeTo: descriptor, uid: getuid())
            }
        }
    }

    @Test func herdrDoesNotFollowASocketSymlink() throws {
        try withScratch { scratch, descriptor in
            let socket = scratch.appendingPathComponent("fixture.sock")
            try bindFixtureSocket(at: socket)
            _ = try HerdrSocketPath.inspect(["fixture.sock"], relativeTo: descriptor, uid: getuid())
            try FileManager.default.createSymbolicLink(at: scratch.appendingPathComponent("alias.sock"),
                                                       withDestinationURL: socket)
            #expect(throws: HerdrFailure.unsafePath) {
                try HerdrSocketPath.inspect(["alias.sock"], relativeTo: descriptor, uid: getuid())
            }
        }
    }

    @Test func herdrRefusesWritableAncestorACL() throws {
        try withScratch { scratch, descriptor in
            try bindFixtureSocket(at: scratch.appendingPathComponent("fixture.sock"))
            _ = try HerdrSocketPath.inspect(["fixture.sock"], relativeTo: descriptor, uid: getuid())
            let chmodACL = Process()
            chmodACL.executableURL = URL(fileURLWithPath: "/bin/chmod")
            chmodACL.arguments = ["+a", "everyone allow add_file", scratch.path]
            try chmodACL.run()
            chmodACL.waitUntilExit()
            try #require(chmodACL.terminationStatus == 0)
            #expect(throws: HerdrFailure.unsafePath) {
                try HerdrSocketPath.inspect(["fixture.sock"], relativeTo: descriptor, uid: getuid())
            }
        }
    }

    // Bind a synthetic filesystem object for path checks. No listener or client connection is needed.
    private func bindFixtureSocket(at url: URL) throws {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        var address = sockaddr_un()
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        let bytes = url.path.utf8
        try #require(bytes.count < capacity)
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size - capacity + bytes.count + 1)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let length = socklen_t(address.sun_len)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(descriptor, $0, length) }
        }
        try #require(result == 0)
        try #require(chmod(url.path, 0o600) == 0)
    }

    private func metadata(mode: mode_t, owner: uid_t) -> stat {
        var info = stat()
        info.st_mode = mode
        info.st_uid = owner
        return info
    }

    private func withScratch(_ body: (URL, Int32) throws -> Void) throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(
            "hs-h-\(UUID().uuidString.prefix(10))"
        )
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        let descriptor = open(scratch.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        try body(scratch, descriptor)
    }
}
