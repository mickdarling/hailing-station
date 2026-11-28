#if os(macOS)
import Darwin
import Foundation

/// The socket never supplies a directory. Pin each component below the owner's home before descending.
final class OwnerClipFile: Sendable {
    enum Failure: String, Error { case invalidName, unsafeDirectory, exists, writeFailed }
    private let home: URL
    private let filename: String

    init(name: String, home: URL) throws {
        guard Self.valid(name) else { throw Failure.invalidName }
        self.home = home
        filename = name.hasSuffix(".wav") ? name : name + ".wav"
        let directory = try Self.openDirectory(home: home, create: true)
        defer { close(directory) }
        var info = stat()
        guard fstatat(directory, filename, &info, AT_SYMLINK_NOFOLLOW) < 0 else { throw Failure.exists }
        guard errno == ENOENT else { throw Failure.unsafeDirectory }
    }
}

extension OwnerClipFile {
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    private static func openHome(_ home: URL) throws -> Int32 {
        let components = home.path.split(separator: "/").map(String.init)
        guard home.isFileURL, home.path.hasPrefix("/"), !components.isEmpty,
              !components.contains("."), !components.contains("..") else { throw Failure.unsafeDirectory }
        var parent = open("/", directoryFlags)
        guard parent >= 0 else { throw Failure.unsafeDirectory }
        do {
            try validateAncestor(parent, isHome: false)
            for (index, component) in components.enumerated() {
                let child = openat(parent, component, directoryFlags)
                guard child >= 0 else { throw Failure.unsafeDirectory }
                close(parent)
                parent = child
                try validateAncestor(child, isHome: index == components.count - 1)
            }
            return parent
        } catch {
            close(parent)
            throw error
        }
    }

    private static func validateAncestor(_ descriptor: Int32, isHome: Bool) throws {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw Failure.unsafeDirectory }
        let trustedGroup = !isHome && info.st_uid == 0 && (info.st_gid == 0 || info.st_gid == 80)
        guard info.st_uid == getuid() || (!isHome && info.st_uid == 0),
              info.st_mode & S_IWOTH == 0, info.st_mode & S_IWGRP == 0 || trustedGroup,
              !directoryAllowsChanges(descriptor) else { throw Failure.unsafeDirectory }
    }

    // A standard home can have a deny ACL. Fail closed on an unreadable ACL or an allow entry granting mutations.
    static func directoryAllowsChanges(_ descriptor: Int32) -> Bool {
        guard let acl = acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED) else { return errno != ENOENT }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        let changes: [acl_perm_t] = [ACL_ADD_FILE, ACL_ADD_SUBDIRECTORY, ACL_DELETE_CHILD, ACL_DELETE,
                                     ACL_WRITE_SECURITY, ACL_CHANGE_OWNER, ACL_WRITE_EXTATTRIBUTES,
                                     ACL_WRITE_ATTRIBUTES]
        var entry: acl_entry_t?
        var which = ACL_FIRST_ENTRY.rawValue
        while acl_get_entry(acl, Int32(which), &entry) == 0 {
            which = ACL_NEXT_ENTRY.rawValue
            var tag = ACL_UNDEFINED_TAG, permissions: acl_permset_t?
            guard let entry, acl_get_tag_type(entry, &tag) == 0, acl_get_permset(entry, &permissions) == 0,
                  let permissions else { return true }
            if tag == ACL_EXTENDED_ALLOW, changes.contains(where: { acl_get_perm_np(permissions, $0) != 0 }) {
                return true
            }
        }
        return false
    }

    private static func openDirectory(home: URL, create: Bool) throws -> Int32 {
        var parent = try openHome(home)
        do {
            var info = stat()
            for component in [".local", "share", "rightyo-fixtures", "recordings"] {
                if create, mkdirat(parent, component, 0o700) != 0, errno != EEXIST { throw Failure.unsafeDirectory }
                let child = openat(parent, component, directoryFlags)
                guard child >= 0 else { throw Failure.unsafeDirectory }
                close(parent)
                parent = child
                guard fstat(child, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o022 == 0,
                      !CodexLauncher.hasExtendedACL(descriptor: child),
                      component != "recordings" || info.st_mode & 0o7777 == 0o700 else { throw Failure.unsafeDirectory }
            }
            return parent
        } catch {
            close(parent)
            throw error
        }
    }

    static func valid(_ name: String) -> Bool {
        guard (1...64).contains(name.utf8.count), name.first != ".", !name.contains("..") else { return false }
        return name.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0)
            || $0 == 45 || $0 == 95 || $0 == 46 }
    }

    final class Staged: Sendable {
        private let home: URL
        private let directory: Int32
        private let file: Int32
        private let temporary: String
        private let filename: String

        fileprivate init(home: URL, directory: Int32, file: Int32, temporary: String, filename: String) {
            self.home = home
            (self.directory, self.file, self.temporary, self.filename) = (directory, file, temporary, filename)
        }

        deinit {
            discard()
            close(file)
            close(directory)
        }

        func discard() {
            if stillOwnsStage { unlinkat(directory, temporary, 0) }
        }

        private var stillOwnsStage: Bool {
            var original = stat(), named = stat()
            return fstat(file, &original) == 0 && fstatat(directory, temporary, &named, AT_SYMLINK_NOFOLLOW) == 0
                && original.st_dev == named.st_dev && original.st_ino == named.st_ino
        }

        func publish() throws {
            let current = try OwnerClipFile.openDirectory(home: home, create: false)
            defer { close(current) }
            var pinned = stat(), visible = stat()
            guard fstat(directory, &pinned) == 0, fstat(current, &visible) == 0,
                  pinned.st_dev == visible.st_dev, pinned.st_ino == visible.st_ino else {
                throw Failure.unsafeDirectory
            }
            guard stillOwnsStage else { throw Failure.writeFailed }
            guard renameatx_np(directory, temporary, directory, filename, UInt32(RENAME_EXCL)) == 0 else {
                throw errno == EEXIST ? Failure.exists : Failure.writeFailed
            }
        }
    }

    /// The requested name never contains partial bytes. The stage owns cleanup until exclusive publication.
    func stage(_ pcm: Data, writePCM: (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) })
        throws -> Staged {
        let directory = try Self.openDirectory(home: home, create: false)
        let temporary = ".clip-" + UUID().uuidString
        let file = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else {
            close(directory)
            throw Failure.writeFailed
        }
        let staged = Staged(home: home, directory: directory, file: file, temporary: temporary, filename: filename)
        do {
            guard fchmod(file, 0o600) == 0, !CodexLauncher.hasExtendedACL(descriptor: file) else {
                throw Failure.writeFailed
            }
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
            try handle.write(contentsOf: Self.header(bytes: pcm.count))
            try writePCM(handle, pcm)
            try handle.synchronize()
            return staged
        } catch {
            throw Failure.writeFailed
        }
    }

    func save(_ pcm: Data) throws { try stage(pcm).publish() }

    private static func header(bytes: Int) -> Data {
        var data = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        append(UInt32(36 + bytes))
        data.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(UInt32(16_000))
        append(UInt32(32_000))
        append(UInt16(2))
        append(UInt16(16))
        data.append(contentsOf: "data".utf8)
        append(UInt32(bytes))
        return data
    }
}
#endif
