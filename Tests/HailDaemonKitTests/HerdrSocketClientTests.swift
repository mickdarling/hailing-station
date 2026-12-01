import Darwin
import Dispatch
import Foundation
import Synchronization
import Testing
@testable import HailDaemonKit

@Suite struct HerdrSocketClientTests {
    @Test func rejectsUnexpectedPeerUIDBeforeSending() async throws {
        try await withSocketDirectory { directory in
            let listener = try HerdrTestListener(directory.appendingPathComponent("rpc.sock"))
            let client = HerdrSocketClient(
                path: listener.path, timeout: .seconds(60), expectedPeerUID: { getuid() ^ 1 }
            )
            async let received = listener.receiveUntilClose()
            await #expect(throws: HerdrFailure.socketChanged) {
                try await self.list(using: client)
            }
            let bytes = try await received
            #expect(bytes.isEmpty)
        }
    }

    @Test func rejectsPathReplacementAfterConnectBeforeSending() async throws {
        try await withSocketDirectory { directory in
            let listener = try HerdrTestListener(directory.appendingPathComponent("rpc.sock"))
            let replacement = try HerdrTestListener(directory.appendingPathComponent("other.sock"))
            let renamed = Mutex<Int32?>(nil)
            let client = HerdrSocketClient(path: listener.path, timeout: .seconds(60), expectedPeerUID: {
                // getpeereid has already succeeded on the original connected descriptor.
                renamed.withLock { $0 = rename(replacement.path, listener.path) }
                return getuid()
            })
            async let received = listener.receiveUntilClose()
            await #expect(throws: HerdrFailure.socketChanged) {
                try await self.list(using: client)
            }
            let bytes = try await received
            #expect(renamed.withLock { $0 } == 0)
            #expect(bytes.isEmpty)
        }
    }

    @Test func pollingDeadlineClosesAnAcceptedConnectionWithNoReply() async throws {
        try await withSocketDirectory { directory in
            let listener = try HerdrTestListener(directory.appendingPathComponent("rpc.sock"))
            let client = HerdrSocketClient(path: listener.path, timeout: .milliseconds(500))
            let request = HerdrRequest(method: .list)
            async let received = listener.receiveUntilClose()
            await #expect(throws: HerdrFailure.timedOut) {
                try await self.list(using: client, request: request)
            }
            let bytes = try await received
            #expect(bytes.last == 10)
            let object = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            #expect(object["id"] as? String == request.id)
        }
    }

    @Test func missingAdmissionPreventsFirstPromptByteOnRealSocket() async throws {
        try await withSocketDirectory { directory in
            let listener = try HerdrTestListener(directory.appendingPathComponent("rpc.sock"))
            let client = HerdrSocketClient(path: listener.path, timeout: .seconds(60))
            let request = HerdrRequest(method: .prompt, params: .init(target: "w1:p2", text: "synthetic prompt"))
            async let received = listener.receiveUntilClose()
            await #expect {
                _ = try await client.exchange(request, matching: nil,
                                              deadline: ContinuousClock().now + client.timeout, launch: nil)
            } throws: { error in
                String(describing: error) == "operation_bearing_admission_required"
            }
            let bytes = try await received
            #expect(bytes.isEmpty)
        }
    }

    @Test func retiredAdmissionPreventsFirstPromptByteOnRealSocket() async throws {
        try await withSocketDirectory { directory in
            let listener = try HerdrTestListener(directory.appendingPathComponent("rpc.sock"))
            let client = HerdrSocketClient(path: listener.path, timeout: .seconds(60))
            let target = "herdr:w1:p2"
            var policy = Policy()
            try policy.allow(target, binding: "term_1|synthetic-agent", tier: .open)
            let source = TargetPolicyAuthority(store: InMemoryPolicyStore(policy))
            source.update(policy)
            let authority = RetainedDeliveryStages().composed(policy: source.snapshot(for: target))
            source.retire(target)
            let launch = CommandLaunch { try authority.admit($0) }
            let request = HerdrRequest(method: .prompt, params: .init(target: "w1:p2", text: "synthetic prompt"))
            async let received = listener.receiveUntilClose()
            await #expect(throws: HostError.denied(.notAllowed(target))) {
                _ = try await client.exchange(request, matching: nil,
                                              deadline: ContinuousClock().now + client.timeout, launch: launch)
            }
            let bytes = try await received
            #expect(bytes.isEmpty)
        }
    }

    private func list(using client: HerdrSocketClient, request: HerdrRequest = .init(method: .list)) async throws {
        _ = try await client.exchange(request, matching: nil, deadline: ContinuousClock().now + client.timeout,
                                      launch: nil)
    }

    private func withSocketDirectory(_ body: (URL) async throws -> Void) async throws {
        let physical = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(physical) }
        let directory = URL(fileURLWithPath: String(cString: physical), isDirectory: true)
            .appendingPathComponent("hs-h-\(UUID().uuidString.prefix(10))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        try await body(directory)
    }
}

private final class HerdrTestListener: Sendable {
    private enum Failure: Error { case setup, accept, read, watchdog }

    let path: String
    private let descriptor: Int32

    init(_ url: URL) throws {
        let path = url.path
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw Failure.setup }
        do {
            try Self.bind(descriptor, path: path)
            guard chmod(path, 0o600) == 0, listen(descriptor, 1) == 0 else { throw Failure.setup }
        } catch {
            close(descriptor)
            throw error
        }
        self.path = path
        self.descriptor = descriptor
    }

    deinit { close(descriptor) }

    func receiveUntilClose() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(with: Result { try self.receive() })
            }
        }
    }

    private func receive() throws -> Data {
        try waitForInput(on: descriptor)
        let peer = accept(descriptor, nil, nil)
        guard peer >= 0 else { throw Failure.accept }
        defer { close(peer) }
        var received = Data()
        var bytes = [UInt8](repeating: 0, count: 256)
        while true {
            try waitForInput(on: peer)
            let count = bytes.withUnsafeMutableBytes { Darwin.recv(peer, $0.baseAddress, $0.count, 0) }
            guard count >= 0 else { throw Failure.read }
            if count == 0 { return received }
            received.append(contentsOf: bytes.prefix(count))
        }
    }

    private func waitForInput(on descriptor: Int32) throws {
        // Keep the fixture finite even if the client never connects or never stops polling.
        var item = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&item, 1, 3_000) > 0 else { throw Failure.watchdog }
    }

    private static func bind(_ descriptor: Int32, path: String) throws {
        var address = sockaddr_un()
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        let bytes = path.utf8
        guard bytes.count < capacity else { throw Failure.setup }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size - capacity + bytes.count + 1)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let length = socklen_t(address.sun_len)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(descriptor, $0, length) }
        }
        guard result == 0 else { throw Failure.setup }
    }
}
