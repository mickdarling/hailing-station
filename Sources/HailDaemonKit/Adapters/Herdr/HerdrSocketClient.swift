import Darwin
import Dispatch
import Foundation

struct HerdrSocketClient: HerdrTransport {
    let timeout: Duration
    private let path: String
    private let expectedPeerUID: @Sendable () -> uid_t
    private let queue = DispatchQueue(label: "hailing.herdr.socket", qos: .userInitiated, attributes: .concurrent)

    init(
        path: String, timeout: Duration = .seconds(5), expectedPeerUID: @escaping @Sendable () -> uid_t = { getuid() }
    ) {
        self.path = path
        self.timeout = timeout
        self.expectedPeerUID = expectedPeerUID
    }

    func exchange(
        _ request: HerdrRequest, matching endpoint: HerdrSocketIdentity?, deadline: ContinuousClock.Instant,
        launch: CommandLaunch?
    ) async throws -> HerdrReply {
        try Task.checkCancellation()
        let cancellation = DeliveryAbandonment()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    continuation.resume(with: Result {
                        try cancellation.check()
                        guard ContinuousClock().now < deadline else { throw HerdrFailure.timedOut }
                        return try exchange(request, matching: endpoint, deadline: deadline, launch: launch,
                                            cancellation: cancellation)
                    })
                }
            }
        } onCancel: {
            cancellation.abandon()
        }
    }

    private func exchange(
        _ request: HerdrRequest, matching endpoint: HerdrSocketIdentity?, deadline: ContinuousClock.Instant,
        launch: CommandLaunch?, cancellation: DeliveryAbandonment
    ) throws -> HerdrReply {
        let line = try request.encodeLine()
        var address = try Self.address(for: path)
        let descriptor = try Self.openSocket()
        defer { close(descriptor) }
        let connection = HerdrConnection(descriptor: descriptor, deadline: deadline)
        try cancellation.check()
        let identity = try HerdrSocketPath.inspect(path)
        guard endpoint == nil || endpoint == identity else { throw HerdrFailure.socketChanged }
        try connection.connect(&address)

        // The peer and checked pathname must still match before any request can carry content.
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(descriptor, &uid, &gid) == 0, uid == expectedPeerUID(),
              try HerdrSocketPath.inspect(path) == identity else { throw HerdrFailure.socketChanged }

        try connection.send(line, method: request.method, launch: launch, cancellation: cancellation)
        return HerdrReply(line: try connection.readLine(), endpoint: identity)
    }

    private static func address(for path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        let bytes = path.utf8
        guard bytes.count < capacity else { throw HerdrFailure.unsafePath }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size - capacity + bytes.count + 1)
        withUnsafeMutableBytes(of: &address.sun_path) { storage in
            storage.copyBytes(from: bytes)
        }
        return address
    }

    private static func openSocket() throws -> Int32 {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw HerdrFailure.socketUnavailable }
        var enabled: Int32 = 1
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0
        else {
            close(descriptor)
            throw HerdrFailure.socketUnavailable
        }
        return descriptor
    }
}

private struct HerdrConnection {
    let descriptor: Int32
    let deadline: ContinuousClock.Instant

    func connect(_ address: inout sockaddr_un) throws {
        _ = try remainingMilliseconds()
        let length = socklen_t(address.sun_len)
        let status = withUnsafePointer(to: &address) { addressPointer in
            addressPointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, length)
            }
        }
        guard status != 0 else { return }
        guard errno == EINPROGRESS || errno == EINTR else { throw HerdrFailure.socketUnavailable }
        try wait(for: Int16(POLLOUT))
        var failure: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &failure, &size) == 0, failure == 0 else {
            throw HerdrFailure.socketUnavailable
        }
    }

    func send(
        _ line: Data, method: HerdrRequest.Method, launch: CommandLaunch?, cancellation: DeliveryAbandonment
    ) throws {
        try wait(for: Int16(POLLOUT))
        var offset = 0
        func start() throws {
            try cancellation.perform {
                _ = try remainingMilliseconds()
                offset = send(line, from: 0)
                guard offset > 0 else { throw HerdrFailure.ioFailed }
            }
        }
        // Admission holds only through the first nonblocking send; no poll or socket I/O completion waits here.
        if let launch {
            try launch.perform(start)
        } else if method != .prompt {
            try start()
        } else {
            throw HerdrFailure.admissionRequired
        }

        while offset < line.count {
            try wait(for: Int16(POLLOUT))
            let count = send(line, from: offset)
            if count > 0 {
                offset += count
            } else if count == 0 || !Self.retryable {
                throw HerdrFailure.ioFailed
            }
        }
    }

    func readLine() throws -> Data {
        var frame = HerdrLine()
        var bytes = [UInt8](repeating: 0, count: 4096)
        while true {
            try wait(for: Int16(POLLIN))
            let count = bytes.withUnsafeMutableBytes { Darwin.recv(descriptor, $0.baseAddress, $0.count, 0) }
            if count > 0 {
                if let line = try frame.append(Data(bytes.prefix(count))) { return line }
            } else if count == 0 {
                throw HerdrFailure.malformedLine
            } else if !Self.retryable {
                throw HerdrFailure.ioFailed
            }
        }
    }

    private func send(_ line: Data, from offset: Int) -> Int {
        line.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return 0 }
            return Darwin.send(descriptor, base.advanced(by: offset), bytes.count - offset, 0)
        }
    }

    private static var retryable: Bool { errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK }

    private func wait(for events: Int16) throws {
        var item = pollfd(fd: descriptor, events: events, revents: 0)
        while true {
            let result = poll(&item, 1, try remainingMilliseconds())
            if result > 0 {
                _ = try remainingMilliseconds()
                return
            }
            if result < 0, errno != EINTR { throw HerdrFailure.ioFailed }
        }
    }

    private func remainingMilliseconds() throws -> Int32 {
        let remaining = ContinuousClock().now.duration(to: deadline)
        guard remaining > .zero else { throw HerdrFailure.timedOut }
        let (seconds, attoseconds) = min(remaining, .seconds(60)).components
        let attosecondsPerMillisecond: Int64 = 1_000_000_000_000_000
        let milliseconds = (attoseconds + attosecondsPerMillisecond - 1) / attosecondsPerMillisecond
        return Int32(seconds * 1_000 + milliseconds)
    }
}
