// Keep recovery with the verified audit writer.
// swiftlint:disable file_length
public import Foundation
import Synchronization

public enum AuditLogError: Error, Equatable, Sendable {
    case unwritable(String)
    /// Tampered, torn, empty, shortened, or mislabelled: it stays as evidence and the day is refused
    /// until the operator moves it aside (the writer forgets a chain whose salt changed).
    case fileRefused(path: String, reason: String)
    /// Another process holds the file or the directory lock: one writer per file, reported not waited on.
    case inUse(String)
    /// The clock is before this build could exist; nothing is written with a time that cannot be right.
    case clockBeforeBuild
}

/// The audit files (#42 items 1 and 5): one `YYYY-MM-DD.jsonl` per UTC day in a 0700 directory, each
/// 0600, held append-only through one descriptor opened without following links, `fstat`-checked, and
/// `flock`ed for this writer's life: what was verified is what is appended to. A new day file is written
/// under a temporary name and renamed into place (a `.tmp` left by a kill is harmless and skipped).
/// New days name a locked, verified predecessor tail; later days seal earlier ones; signatures wait for #39.
public actor AuditLog {
    public static let fileExtension = "jsonl"
    public static let maxBytes = 256 << 20  // 30 deliveries a minute is 20 MB a day
    public static let earliestDate = Date(timeIntervalSince1970: 1_767_225_600)  // 2026-01-01T00:00:00Z
    public let directory: URL
    let now: @Sendable () -> Date
    var byteLimit = AuditLog.maxBytes
    enum ClipRecoveryState: String, Sendable {
        case ready
        case pending = "recoveryPending"
        case failed = "recoveryFailed"
    }

    // The daemon scopes this hook to its shared writer. An independently constructed log has no startup job.
    @TaskLocal static var startOwnerClipRecovery: (@Sendable (AuditLog) -> Void)?
    nonisolated let clipRecovery: Mutex<ClipRecoveryState>
    var clipAuditReservations: [UUID: Int] = [:]
    var writeClipOutcome: @Sendable (Int32, UnsafeBufferPointer<UInt8>) -> Int = {
        Darwin.write($0, $1.baseAddress, $1.count)
    }
    var synchronize: @Sendable (Int32) -> Int32 = { fsync($0) }
    var chain: AuditChain?
    var day = ""
    var descriptor: Int32 = -1
    /// Only a successful acquisition belongs to this writer; a refused contender must not unlock it.
    var ownsWriterLock = false
    /// What this writer last wrote on each day, so a clock stepping back still finds the older tail.
    struct Written: Equatable {
        var salt, hash: String
        var count: Int
    }
    var written: [String: Written] = [:]

    public init(directory: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.now = now
        let startRecovery = Self.startOwnerClipRecovery
        clipRecovery = Mutex(startRecovery == nil ? .ready : .pending)
        startRecovery?(self)
    }
    deinit { Self.releaseWriter(descriptor, ownsLock: ownsWriterLock) }

    /// Appends to today's file, rotating on a new UTC day; a failed write drops the chain for a re-verify.
    @discardableResult
    public func record(_ event: AuditEvent) throws -> AuditRecord {
        try append(event, keeping: clipAuditReservedBytes)
    }

    public nonisolated func path(day: String) -> URL { directory.appendingPathComponent("\(day).jsonl") }

    /// Reads a day file through a checked, capped descriptor and verifies it, day binding included.
    public nonisolated static func verify(fileAt url: URL, day: String) throws -> AuditChain.Tail {
        let directory = url.deletingLastPathComponent()
        guard let dir = try PolicyFile(directory: directory).openDirectory() else {
            throw AuditLogError.fileRefused(path: url.path, reason: "no such directory")
        }
        defer { close(dir) }
        let fd = openat(dir, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { throw AuditLogError.fileRefused(path: url.path, reason: "no such file") }
            throw errno == ELOOP ? PolicyFileError.wrongType(url.path) : AuditLogError.unwritable(url.path)
        }
        defer { close(fd) }
        return try verify(lines: try read(fd, at: url), path: url.path, day: day)
    }

    /// Empty, torn (no final newline), or not UTF-8 is a refused file.
    public nonisolated static func lines(of data: Data, path: String) throws -> [String] {
        func refuse(_ reason: String) -> AuditLogError { .fileRefused(path: path, reason: reason) }
        guard !data.isEmpty else { throw refuse("empty day file") }
        guard data.last == UInt8(ascii: "\n") else { throw refuse("torn last line") }
        guard let text = String(data: data, encoding: .utf8) else { throw refuse("not UTF-8") }
        return text.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
    }

    static func verify(lines: [String], path: String, day: String) throws -> AuditChain.Tail {
        let tail: AuditChain.Tail
        do { tail = try AuditChain.verify(lines: lines) } catch let error as AuditVerifyError {
            throw AuditLogError.fileRefused(path: path, reason: "\(error)")
        }
        let first = try JSONDecoder().decode(AuditRecord.self, from: Data(lines[0].utf8))
        guard case .string(let named)? = first.fields["day"], named == day else {
            throw AuditLogError.fileRefused(path: path, reason: "chain_opened names another day")
        }
        return tail
    }

    static func read(_ fd: Int32, at url: URL) throws -> [String] {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw AuditLogError.unwritable(url.path) }
        try PolicyFile.check(info, at: url, type: S_IFREG)
        guard info.st_size <= maxBytes else { throw AuditLogError.fileRefused(path: url.path, reason: "over 256 MiB") }
        let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: maxBytes + 1) ?? Data()
        guard data.count <= maxBytes else { throw AuditLogError.fileRefused(path: url.path, reason: "over 256 MiB") }
        return try lines(of: data, path: url.path)
    }

    func write(_ line: String, to fd: Int32, keeping reserve: Int = 0, recoverableClip: Bool = false) throws {
        let bytes = Array(line.utf8)
        let end = lseek(fd, 0, SEEK_END)
        guard end >= 0 else {
            let failed = path(day: day).path
            reset()
            throw AuditLogError.unwritable(failed)
        }
        guard end + off_t(bytes.count) <= off_t(byteLimit - reserve) else {
            let full = path(day: day).path
            if reserve == 0 { reset() }
            throw AuditLogError.fileRefused(path: full, reason: "day file at capacity")
        }
        let count = bytes.withUnsafeBufferPointer {
            recoverableClip ? writeClipOutcome(fd, $0) : Darwin.write(fd, $0.baseAddress, $0.count)
        }
        guard count == bytes.count, synchronize(fd) == 0 else {
            // Keep a fully written line for reconciliation after a sync failure. A short clip write
            // owns only its uncommitted suffix, which can be rolled back on this locked descriptor.
            if recoverableClip, count > 0, count < bytes.count, ftruncate(fd, end) == 0 { _ = fsync(fd) }
            let failed = path(day: day).path
            reset()
            throw AuditLogError.unwritable(failed)
        }
    }

    func setSynchronizeForTesting(_ body: @escaping @Sendable (Int32) -> Int32) { synchronize = body }
}
extension AuditLog {
    /// Reconcile tagged WAVs before closing abandoned requests, through the same locked writer as live appends.
    func reconcileOwnerClips(_ publications: [UUID: String]) throws {
        guard let dir = try PolicyFile(directory: directory).openDirectory() else {
            if publications.isEmpty { return }
            throw AuditLogError.unwritable(directory.path)
        }
        defer { close(dir) }
        if publications.isEmpty, try clipAuditDays(in: dir).isEmpty { return }
        let date = now(), today = AuditChain.day(of: date)
        guard date >= Self.earliestDate else { throw AuditLogError.clockBeforeBuild }
        let ownsStartupWriter = chain == nil
        defer { if ownsStartupWriter { reset() } }
        if chain == nil || today != day { try open(day: today, at: date) }
        let recovery = try readClipRecovery(in: dir, publications: publications)
        try recordRecoveredPublications(publications, from: recovery.publications)
        for id in recovery.requests.keys.sorted(by: { $0.uuidString < $1.uuidString })
        where publications[id] == nil && clipAuditReservations[id] == nil {
            let phase: AuditEvent.ClipPhase = recovery.requests[id] == .requested ? .refused : .discarded
            let event = AuditEvent.ownerClip(phase, durationMS: 0, bytes: 0, reason: "abandoned", id: id)
            try append(event, keeping: clipAuditReservedBytes, recoverableClip: true)
        }
        // A previous writer may have appended the complete terminal line before a failed sync.
        guard synchronize(descriptor) == 0 else { throw AuditLogError.unwritable(directory.path) }
    }

    private func recordRecoveredPublications(_ publications: [UUID: String], from records: [UUID: AuditRecord])
        throws {
        for id in publications.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let intent = records[id], case .int(let duration)? = intent.fields["duration_ms"],
                  case .int(let bytes)? = intent.fields["bytes"] else {
                throw AuditLogError.fileRefused(path: directory.path, reason: "missing clip publication")
            }
            guard intent.kind == "clip_publishing" else { continue }
            let event = AuditEvent.ownerClip(.ended, durationMS: duration, bytes: bytes, reason: "saved", id: id)
            try append(event, keeping: clipAuditReservedBytes, recoverableClip: true)
        }
    }

    private struct ClipRecoveryRecords {
        var publications: [UUID: AuditRecord] = [:]
        var requests: [UUID: AuditEvent.ClipPhase] = [:]

        mutating func observe(_ record: AuditRecord, id: UUID, day: String, publicationDay: String?) {
            if record.kind == "clip_publishing", day == publicationDay { publications[id] = record }
            if record.kind == "clip_ended", publications[id] != nil { publications[id] = record }
            switch record.kind {
            case "clip_requested": requests[id] = .requested
            case "clip_started" where requests[id] != nil: requests[id] = .started
            // Once publication starts, only its receipt can establish that a file was saved.
            case "clip_publishing", "clip_ended", "clip_refused", "clip_discarded": requests.removeValue(forKey: id)
            default: break
            }
        }
    }

    private func clipAuditDays(in descriptor: Int32) throws -> [String] {
        try Self.directoryNames(in: descriptor, at: directory).compactMap { name -> String? in
            let day = String(name.dropLast(6))
            return name.hasSuffix(".jsonl") && AuditChain.dayHasShape(day) ? day : nil
        }.sorted()
    }

    private func readClipRecovery(in directory: Int32, publications: [UUID: String]) throws -> ClipRecoveryRecords {
        var found = ClipRecoveryRecords()
        for day in try clipAuditDays(in: directory) {
            for line in try verifiedClipLines(day: day, in: directory) {
                let record = try JSONDecoder().decode(AuditRecord.self, from: Data(line.utf8))
                guard case .string(let token)? = record.fields["clip_id"], let id = UUID(uuidString: token) else {
                    continue
                }
                found.observe(record, id: id, day: day, publicationDay: publications[id])
            }
        }
        return found
    }

    private func verifiedClipLines(day: String, in directory: Int32) throws -> [String] {
        let url = path(day: day)
        let fd = openat(directory, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw AuditLogError.unwritable(url.path) }
        defer { close(fd) }
        let lines = try Self.read(fd, at: url)
        _ = try Self.verify(lines: lines, path: url.path, day: day)
        guard synchronize(fd) == 0 else { throw AuditLogError.unwritable(url.path) }
        return lines.filter { $0.contains("\"kind\":\"clip_") }
    }

    func setClipOutcomeWriteForTesting(
        _ body: @escaping @Sendable (Int32, UnsafeBufferPointer<UInt8>) -> Int
    ) { writeClipOutcome = body }
}

extension AuditLog {
    /// One descriptor, checked and locked, read through and appended through; any failure closes the writer.
    func open(day: String, at date: Date) throws {
        reset()
        do { try openChecked(day: day, at: date) } catch {
            reset()
            throw error
        }
    }

    private func openChecked(day: String, at date: Date) throws {
        let rules = PolicyFile(directory: directory)
        try rules.createDirectoryIfMissing(synchronize: synchronize)
        guard let dir = try rules.openDirectory() else { throw AuditLogError.unwritable(directory.path) }
        defer { close(dir) }
        var tries = 0
        while flock(dir, LOCK_EX | LOCK_NB) != 0 {
            tries += 1
            guard errno == EWOULDBLOCK, tries < 25 else { throw AuditLogError.inUse(directory.path) }
            usleep(20_000)
        }
        defer { flock(dir, LOCK_UN) }
        let name = "\(day).\(Self.fileExtension)"
        let url = path(day: day)
        let previous = try previousDay(before: day, in: dir)
        var info = stat()
        if fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw AuditLogError.unwritable(url.path) }
            try create(name: name, day: day, previous: previous, at: date, in: dir)
        }
        guard synchronize(dir) == 0 else { throw AuditLogError.unwritable(directory.path) }
        let fd = openat(dir, name, O_RDWR | O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            throw errno == ELOOP ? PolicyFileError.wrongType(url.path) : AuditLogError.unwritable(url.path)
        }
        descriptor = fd
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw AuditLogError.inUse(url.path) }
        ownsWriterLock = true
        let lines = try Self.read(fd, at: url)
        let tail = try Self.verify(lines: lines, path: url.path, day: day)
        let first = try JSONDecoder().decode(AuditRecord.self, from: Data(lines[0].utf8))
        try checkPrevious(first, against: previous, at: url)
        try checkWritten(against: lines, first: first, day: day, at: url)
        chain = try AuditChain(continuing: tail, first: first)
        self.day = day
    }

    /// The same day and chain (salt) must still hold every record this writer wrote; a replaced chain starts over.
    private func checkWritten(against lines: [String], first: AuditRecord, day: String, at url: URL) throws {
        guard let written = written[day], first.fields["salt"] == .string(written.salt) else { return }
        guard lines.count >= written.count,
              try JSONDecoder().decode(AuditRecord.self, from: Data(lines[written.count - 1].utf8)).hash
                == written.hash else {
            throw AuditLogError.fileRefused(path: url.path, reason: "not what this writer wrote")
        }
    }
    /// `chain_opened` goes to a temporary name, then a rename, so a half-written file never has the real name.
    private func create(name: String, day: String, previous: PreviousDay?, at date: Date, in dir: Int32) throws {
        let line = try AuditChain.encodeLine(try openingRecord(day: day, previous: previous, at: date)) + "\n"
        let temp = ".\(name).\(UUID().uuidString).tmp"
        let fd = openat(dir, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw AuditLogError.unwritable(path(day: day).path) }
        defer { close(fd) }
        do {
            let bytes = Array(line.utf8)
            guard bytes.withUnsafeBufferPointer({ Darwin.write(fd, $0.baseAddress, $0.count) }) == bytes.count,
                  fsync(fd) == 0, renameatx_np(dir, temp, dir, name, UInt32(RENAME_EXCL)) == 0 else {
                throw AuditLogError.unwritable(path(day: day).path)
            }
        } catch {
            unlinkat(dir, temp, 0)
            throw error
        }
    }
}
