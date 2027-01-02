#if os(macOS)
import Darwin
package import Foundation

/// A native local socket exposes LOCAL_PEERPID for peer recovery. The request contains no PID,
/// tmux socket, executable search path or policy location. ReplyClient supplies framing and deadlines.
package enum LocalTargetControl {
    package static func socketURL(directory: URL, pid: Int32) -> URL {
        directory.appendingPathComponent("targets-\(pid).sock")
    }

    private static func checkedSocketURL(for file: PolicyFile) throws -> URL {
        try file.createDirectoryIfMissing()
        guard let info = try PolicyFile.info(file.directory) else { throw LocalReplyEndpointError.invalidSocketPath }
        try PolicyFile.check(info, at: file.directory, type: S_IFDIR)
        let directory = try LocalReplyEndpoint.resolvedDirectory(file.directory)
        try LocalReplyEndpoint.checkSocketAncestors(directory)
        guard let dir = try PolicyFile(directory: directory).openDirectory() else {
            throw LocalReplyEndpointError.invalidSocketPath
        }
        defer { close(dir) }
        return socketURL(directory: directory, pid: getpid())
    }

    struct Listener { let cancel: () -> Void }

    static func start(host: HailHost, file: PolicyFile, audit: AuditLog) throws -> Listener {
        let url = try checkedSocketURL(for: file)
        let server = try listen(at: url)
        guard let created = try? PolicyFile.info(url), created.st_uid == geteuid(),
              created.st_mode & S_IFMT == S_IFSOCK, created.st_mode & 0o077 == 0 else {
            close(server)
            throw LocalReplyEndpointError.failed("target socket identity unavailable")
        }
        let queue = DispatchQueue(label: "hail.target-control")
        let source = DispatchSource.makeReadSource(fileDescriptor: server, queue: queue)
        let slots = DispatchSemaphore(value: 4)
        source.setEventHandler {
            let client = accept(server, nil, nil)
            guard client >= 0 else { return }
            guard slots.wait(timeout: .now()) == .success else { close(client); return }
            DispatchQueue.global(qos: .userInitiated).async {
                guard let (request, caller) = readRequest(client) else {
                    close(client)
                    slots.signal()
                    return
                }
                // A self-rotation kills its own CLI. The daemon finishes even after disconnect.
                Task {
                    defer { close(client); slots.signal() }
                    let response = await handle(request, caller: caller, host: host, file: file, audit: audit)
                    if var data = try? JSONEncoder().encode(response) {
                        data.append(10)
                        _ = data.withUnsafeBytes { Darwin.send(client, $0.baseAddress, $0.count, 0) }
                    }
                }
            }
        }
        source.setCancelHandler { close(server) }
        source.resume()
        return Listener {
            guard !source.isCancelled else { return }
            source.cancel()
            if let current = try? PolicyFile.info(url),
               current.st_dev == created.st_dev, current.st_ino == created.st_ino { unlink(url.path) }
        }
    }

    private static func listen(at url: URL) throws -> Int32 {
        var address = sockaddr_un()
        let bytes = Array(url.path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw LocalReplyEndpointError.invalidSocketPath
        }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let server = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard server >= 0 else { throw LocalReplyEndpointError.failed("target socket unavailable") }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            close(server)
            throw LocalReplyEndpointError.failed("cannot bind target socket")
        }
        guard chmod(url.path, 0o600) == 0, fcntl(server, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(server, F_SETFL, O_NONBLOCK) == 0, Darwin.listen(server, 4) == 0 else {
            close(server)
            unlink(url.path)
            throw LocalReplyEndpointError.failed("cannot secure target socket")
        }
        return server
    }

    static func peerPID(_ client: Int32) -> pid_t? {
        var uid: uid_t = 0, gid: gid_t = 0, pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getpeereid(client, &uid, &gid) == 0, uid == geteuid(),
              getsockopt(client, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 1 else { return nil }
        return pid
    }

    private static func readRequest(_ client: Int32) -> ([String], pid_t)? {
        var yes: Int32 = 1
        guard let pid = peerPID(client), fcntl(client, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(client, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0
        else { return nil }
        let deadline = ContinuousClock.now + .seconds(2)
        var buffer = [UInt8](repeating: 0, count: 4096)
        var data = Data()
        while data.count < buffer.count, ContinuousClock.now < deadline {
            var item = pollfd(fd: client, events: Int16(POLLIN), revents: 0)
            guard poll(&item, 1, 2_000) > 0 else { return nil }
            let count = Darwin.read(client, &buffer, buffer.count - data.count)
            guard count > 0 else { return nil }
            data.append(contentsOf: buffer.prefix(count))
            if let end = data.firstIndex(of: 10) {
                guard end == data.count - 1,
                      let request = try? JSONDecoder().decode([String].self, from: data[..<end]) else { return nil }
                return (request, pid)
            }
        }
        return nil
    }

    static func handle(
        _ arguments: [String], caller: pid_t, host: HailHost, file: PolicyFile, audit: AuditLog
    ) async -> LocalReplyResponse {
        do {
            if arguments == ["reload"] {
                guard await host.refreshedPolicy() != nil else { throw TargetChangeError.policyUnavailable }
            } else {
                let change = try TargetChange(arguments: arguments, caller: caller)
                try await change.apply(host: host, file: file, audit: audit)
            }
            return LocalReplyResponse(delivered: 1)
        } catch let error as TargetChangeError {
            return LocalReplyResponse(delivered: 0, error: "\(error)")
        } catch {
            return LocalReplyResponse(delivered: 0, error: "target transaction failed, check policy, pane and audit")
        }
    }
}
#endif
