#if os(macOS)
// Keep the pinned directory, stage and startup cleanup in one filesystem boundary.
// swiftlint:disable file_length
import Darwin
import Foundation

/// The socket never supplies a directory. Pin each component below the owner's home before descending.
final class OwnerClipFile: Sendable {
    enum Failure: String, Error { case invalidName, unsafeDirectory, exists, writeFailed }
    private let home: URL
    private let filename: String
    static let stageDirectoryName = ".clip-staging"
    private static let stagePrefix = ".clip-"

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
        guard info.st_uid == getuid() || (!isHome && info.st_uid == 0),
              allowsAncestorMode(info),
              !directoryAllowsChanges(descriptor) else { throw Failure.unsafeDirectory }
    }

    static func allowsAncestorMode(_ info: stat) -> Bool {
        info.st_mode & (S_IWGRP | S_IWOTH) == 0 || (info.st_uid == 0 && info.st_mode & S_ISVTX != 0)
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

    static func openDirectory(home: URL, create: Bool, allowMissing: Bool = false) throws -> Int32 {
        var parent = try openHome(home)
        do {
            var info = stat()
            for component in [".local", "share", "rightyo-fixtures", "recordings"] {
                if create, mkdirat(parent, component, 0o700) != 0, errno != EEXIST { throw Failure.unsafeDirectory }
                let child = openat(parent, component, directoryFlags)
                if allowMissing, child < 0, errno == ENOENT { close(parent); return -1 }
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
        let directory: Int32
        private let staging: Int32
        private let file: Int32
        private let temporary: String
        private let filename: String

        fileprivate init(home: URL, directory: Int32, staging: Int32, file: Int32,
                         temporary: String, filename: String) {
            self.home = home
            self.staging = staging
            (self.directory, self.file, self.temporary, self.filename) = (directory, file, temporary, filename)
        }

        var descriptor: Int32 { file }

        deinit {
            discard()
            close(file)
            close(staging)
            close(directory)
        }

        func discard() { discard(beforeRemoval: {}) }

        func discard(beforeRemoval: () throws -> Void) rethrows {
            guard stillOwnsStage else { return }
            try beforeRemoval()
            unlinkat(staging, temporary, 0)
        }

        private var stillOwnsStage: Bool {
            OwnerClipFile.ownsStage(temporary, file: file, in: staging)
        }

        func publish(beforeRename: () throws -> Void = {}) throws {
            guard stillOwnsStage else { throw Failure.writeFailed }
            try beforeRename()
            let current = try OwnerClipFile.openDirectory(home: home, create: false)
            defer { close(current) }
            var pinned = stat(), visible = stat()
            guard fstat(directory, &pinned) == 0, fstat(current, &visible) == 0,
                  pinned.st_dev == visible.st_dev, pinned.st_ino == visible.st_ino else {
                throw Failure.unsafeDirectory
            }
            guard renameatx_np(staging, temporary, directory, filename, UInt32(RENAME_EXCL)) == 0 else {
                throw errno == EEXIST ? Failure.exists : Failure.writeFailed
            }
        }
    }

    /// The requested name never contains partial bytes. The stage owns cleanup until exclusive publication.
    func stage(_ pcm: Data, writePCM: (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) })
        throws -> Staged {
        let staged = try makeStage()
        let file = staged.descriptor
        do {
            var info = stat()
            guard fstat(file, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o7777 == 0o600,
                  !CodexLauncher.hasExtendedACL(descriptor: file) else {
                throw Failure.writeFailed
            }
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
            try handle.write(contentsOf: OwnerClipWAV.header(bytes: pcm.count))
            try writePCM(handle, pcm)
            try handle.synchronize()
            return staged
        } catch {
            throw Failure.writeFailed
        }
    }

    private func makeStage() throws -> Staged {
        let directory = try Self.openDirectory(home: home, create: false)
        var staging: Int32 = -1
        do {
            staging = try Self.openStaging(in: directory, create: true)
            let temporary = Self.stagePrefix + UUID().uuidString
            let flags = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC
            let file = openat(staging, temporary, flags, 0o600)
            guard file >= 0 else { throw Failure.writeFailed }
            guard flock(file, LOCK_EX | LOCK_NB) == 0 else {
                unlinkat(staging, temporary, 0)
                close(file)
                throw Failure.writeFailed
            }
            // Keep the directory locked until the new stage has its own lock.
            flock(staging, LOCK_UN)
            return Staged(home: home, directory: directory, staging: staging, file: file,
                          temporary: temporary, filename: filename)
        } catch {
            if staging >= 0 { close(staging) }
            close(directory)
            throw error
        }
    }

    private static func openStaging(in directory: Int32, create: Bool) throws -> Int32 {
        if create, mkdirat(directory, stageDirectoryName, 0o700) != 0, errno != EEXIST {
            throw Failure.unsafeDirectory
        }
        let staging = openat(directory, stageDirectoryName, directoryFlags)
        if !create, staging < 0, errno == ENOENT { return -1 }
        guard staging >= 0 else { throw Failure.unsafeDirectory }
        var info = stat()
        guard fstat(staging, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o7777 == 0o700,
              !CodexLauncher.hasExtendedACL(descriptor: staging), flock(staging, LOCK_EX | LOCK_NB) == 0 else {
            close(staging)
            throw Failure.unsafeDirectory
        }
        return staging
    }

    /// A startup sweep shares the directory lock with stage creation and skips live payloads.
    static func recoverInterruptedStages(home: URL) throws {
        let directory = try openDirectory(home: home, create: false, allowMissing: true)
        defer { if directory >= 0 { close(directory) } }
        guard directory >= 0 else { return }
        let staging = try openStaging(in: directory, create: false)
        guard staging >= 0 else { return }
        defer { close(staging) }
        try forEachEntry(in: staging) { name in
            if isStageName(name) { try removeInterruptedStage(name, in: staging) }
        }
    }

    static func forEachEntry(in descriptor: Int32, _ visit: (String) throws -> Void) throws {
        let copy = dup(descriptor)
        guard copy >= 0 else { throw Failure.unsafeDirectory }
        guard let entries = fdopendir(copy) else { close(copy); throw Failure.unsafeDirectory }
        defer { closedir(entries) }
        while true {
            errno = 0
            guard let entry = readdir(entries) else {
                if errno != 0 { throw Failure.writeFailed }
                return
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            try visit(name)
        }
    }

    private static func isStageName(_ name: String) -> Bool {
        guard name.hasPrefix(stagePrefix), let id = UUID(uuidString: String(name.dropFirst(stagePrefix.count)))
        else { return false }
        return name == stagePrefix + id.uuidString
    }

    private static func ownsStage(_ name: String, file: Int32, in staging: Int32) -> Bool {
        var original = stat(), named = stat()
        return fstat(file, &original) == 0
            && fstatat(staging, name, &named, AT_SYMLINK_NOFOLLOW) == 0
            && original.st_dev == named.st_dev && original.st_ino == named.st_ino
    }

    private static func removeInterruptedStage(_ name: String, in staging: Int32) throws {
        var info = stat()
        guard fstatat(staging, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return }
            throw Failure.writeFailed
        }
        guard info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o7777 == 0o600,
              info.st_nlink == 1 else { return }
        let file = openat(staging, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else {
            if errno == ENOENT { return }
            throw Failure.writeFailed
        }
        defer { close(file) }
        guard flock(file, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK { return }
            throw Failure.writeFailed
        }
        guard Self.ownsStage(name, file: file, in: staging) else { return }
        guard unlinkat(staging, name, 0) == 0 || errno == ENOENT else { throw Failure.writeFailed }
    }

    func save(_ pcm: Data) throws { try stage(pcm).publish() }
}
#endif
