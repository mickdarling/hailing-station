import Darwin
public import Foundation
import Synchronization

/// One store per caller-supplied directory. Operations on that instance are serialized, including Clear and pruning.
public final class PowerTelemetryStore: Sendable {
    private static let retention: TimeInterval = 14 * 24 * 60 * 60
    private static let maximumSamples = 4_096
    private static let maximumFileSize = 1_048_576

    private struct Archive: Codable {
        static let currentVersion = 1

        let version: Int
        let samples: [PowerSample]
    }

    private let directory: URL
    private let file: URL
    private let pending: URL
    private let lock = Mutex(())

    public init(directory: URL) {
        self.directory = directory
        file = directory.appendingPathComponent("power-telemetry.json")
        pending = directory.appendingPathComponent(".power-telemetry.pending")
    }

    public func append(_ sample: PowerSample, now: Date = .now) throws {
        try append(sample, now: now, startsNewTimeline: false)
    }

    func append(_ sample: PowerSample, now: Date, startsNewTimeline: Bool) throws {
        try lock.withLock { _ in
            let previous = try read()
            let discontinuity = previous.last.map { startsNewTimeline || sample.timestamp < $0.timestamp } ?? false
            let next = discontinuity && sample.trigger != .launch ? sample.discardingBatteryLevel() : sample
            try write(retained(previous + [next], now: now))
        }
    }

    public func load(now: Date = .now) throws -> [PowerSample] {
        try lock.withLock { _ in
            try removeIfPresent(pending)
            let samples = try read()
            let kept = retained(samples, now: now)
            if kept != samples { try write(kept) }
            return kept
        }
    }

    public func clear() throws {
        try lock.withLock { _ in
            try removeIfPresent(file)
            try removeIfPresent(pending)
        }
    }

    private func retained(_ samples: [PowerSample], now: Date) -> [PowerSample] {
        let window = now.addingTimeInterval(-Self.retention)...now
        var kept: [PowerSample] = []
        var skipped = false
        for sample in samples {
            guard window.contains(sample.timestamp) else {
                skipped = true
                continue
            }
            // Pruning an interior sample must not join the readings on either side of it.
            let startsAfterGap = skipped && !kept.isEmpty && sample.trigger != .launch
            kept.append(startsAfterGap ? sample.discardingBatteryLevel() : sample)
            skipped = false
        }
        if skipped, let last = kept.popLast() {
            // If load prunes a tail after a clock rollback, a later append must not bridge that gap.
            kept.append(last.discardingBatteryLevel())
        }
        return Array(kept.suffix(Self.maximumSamples))
    }

    private func read() throws -> [PowerSample] {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: file)
        } catch let error as NSError where Self.isMissing(error) {
            return []
        }
        defer { try? handle.close() }
        let data = try handle.read(upToCount: Self.maximumFileSize + 1) ?? Data()
        if data.count <= Self.maximumFileSize,
           let archive = try? JSONDecoder().decode(Archive.self, from: data),
           archive.version == Archive.currentVersion {
            return archive.samples
        }
        try removeIfPresent(file)
        return []
    }

    private func write(_ samples: [PowerSample]) throws {
        guard !samples.isEmpty else {
            try removeIfPresent(file)
            return
        }
        let data = try JSONEncoder().encode(Archive(version: Archive.currentVersion, samples: samples))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try removeIfPresent(pending)
        defer { try? removeIfPresent(pending) }

        // Set the backup exclusion on the replacement inode before it holds any samples, then publish it atomically.
        var staging = pending
        try Data().write(to: staging, options: .withoutOverwriting)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try staging.setResourceValues(values)
        try data.write(to: staging)
        try staging.withUnsafeFileSystemRepresentation { source in
            try file.withUnsafeFileSystemRepresentation { destination in
                if rename(source, destination) != 0 {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
    }

    private func removeIfPresent(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as NSError where Self.isMissing(error) {
            return
        }
    }

    private static func isMissing(_ error: NSError) -> Bool {
        error.domain == NSCocoaErrorDomain
            && (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError)
    }
}
