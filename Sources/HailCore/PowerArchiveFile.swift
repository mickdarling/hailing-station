import Darwin
import Foundation

protocol PowerArchive: Codable {
    var version: Int { get }
}

/// Both archives use the same recovery, size limit and backup exclusion policy on the archive executor.
struct PowerArchiveFile {
    static let version = 1
    private static let maximumSize = 1_048_576

    private let directory: URL
    let file: URL
    let pending: URL

    init(directory: URL, name: String) {
        self.directory = directory
        file = directory.appendingPathComponent("\(name).json")
        pending = directory.appendingPathComponent(".\(name).pending")
    }

    func read<Archive: PowerArchive>(_ type: Archive.Type) throws -> Archive? {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: file)
        } catch let error as NSError where Self.isMissing(error) {
            return nil
        }
        defer { try? handle.close() }
        let data = try handle.read(upToCount: Self.maximumSize + 1) ?? Data()
        if data.count <= Self.maximumSize, let archive = try? JSONDecoder().decode(type, from: data),
           archive.version == Self.version {
            return archive
        }
        try Self.removeIfPresent(file)
        return nil
    }

    func write<Archive: PowerArchive>(_ archive: Archive?) throws {
        guard let archive else {
            try Self.removeIfPresent(file)
            return
        }
        let data = try JSONEncoder().encode(archive)
        guard data.count <= Self.maximumSize else { throw POSIXError(.EFBIG) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Self.removeIfPresent(pending)
        defer { try? Self.removeIfPresent(pending) }

        // Exclude the replacement inode from backup before writing any data to it.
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

    static func removeIfPresent(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as NSError where isMissing(error) {
            return
        }
    }

    private static func isMissing(_ error: NSError) -> Bool {
        error.domain == NSCocoaErrorDomain
            && (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError)
    }
}
