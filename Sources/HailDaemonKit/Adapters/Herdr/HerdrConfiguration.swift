import Darwin
import Foundation

public struct HerdrConfiguration: Sendable {
    let socketPath: String

    init?(environment: [String: String], home: @autoclosure () -> String) throws {
        guard environment["HAIL_HERDR"] == "1" else { return nil }
        if let override = environment["HAIL_HERDR_SOCKET"] {
            socketPath = override
            return
        }
        let base = (environment["XDG_CONFIG_HOME"] ?? (home() + "/.config")) + "/herdr"
        let session = environment["HAIL_HERDR_SESSION"] ?? "default"
        guard Self.validSession(session) else { throw HerdrFailure.unsafePath }
        socketPath = session == "default" ? base + "/herdr.sock" : base + "/sessions/" + session + "/herdr.sock"
    }

    private static func validSession(_ name: String) -> Bool {
        let bytes = name.utf8
        return !bytes.isEmpty && bytes.count <= 64 && name != "." && name != ".." && bytes.allSatisfy {
            switch $0 {
            case 45, 46, 48...57, 65...90, 95, 97...122: true
            default: false
            }
        }
    }

    /// The opt-in is evaluated before home lookup, constructing an adapter, or opening any socket.
    public static func registerIfEnabled(
        in registry: Registry, environment: [String: String],
        log: @escaping @Sendable (_ event: String, _ reason: String) -> Void
    ) async throws {
        guard let config = try Self(environment: environment, home: NSHomeDirectory()) else { return }
        try await registry.register(HerdrAdapter(transport: HerdrSocketClient(path: config.socketPath), log: log))
    }
}

struct HerdrSocketIdentity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
}

/// Walk from a trusted root using directory descriptors. Each parent prevents another UID from
/// replacing its child after inspection. Darwin's connect takes a path, so the caller also checks
/// the peer UID and rechecks the socket identity before sending any bytes.
enum HerdrSocketPath {
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    private static let writablePermissions: [acl_perm_t] = [
        ACL_ADD_FILE, ACL_ADD_SUBDIRECTORY, ACL_DELETE, ACL_DELETE_CHILD,
        ACL_WRITE_ATTRIBUTES, ACL_WRITE_EXTATTRIBUTES, ACL_WRITE_SECURITY, ACL_CHANGE_OWNER
    ]

    static func inspect(_ path: String) throws -> HerdrSocketIdentity {
        let bytes = path.utf8
        guard bytes.first == 47, bytes.last != 47 else { throw HerdrFailure.unsafePath }
        let components = try bytes.split(separator: 47).map { component in
            guard let name = String(bytes: component, encoding: .utf8) else { throw HerdrFailure.unsafePath }
            return name
        }
        let root = open("/", directoryFlags)
        guard root >= 0 else { throw HerdrFailure.unsafePath }
        defer { close(root) }
        return try inspect(components, relativeTo: root, uid: getuid())
    }

    static func inspect(_ components: [String], relativeTo root: Int32, uid: uid_t) throws -> HerdrSocketIdentity {
        guard let leaf = components.last, components.allSatisfy({
            !$0.isEmpty && $0 != "." && $0 != ".." && !$0.utf8.contains(0) && !$0.utf8.contains(47)
        }) else { throw HerdrFailure.unsafePath }
        try checkDirectory(root, uid: uid, isParent: components.count == 1)
        var directory = root
        defer { if directory != root { close(directory) } }
        for (index, component) in components.dropLast().enumerated() {
            let child = openat(directory, component, directoryFlags)
            guard child >= 0 else { throw HerdrFailure.unsafePath }
            if directory != root { close(directory) }
            directory = child
            try checkDirectory(directory, uid: uid, isParent: index == components.count - 2)
        }

        var info = stat()
        guard fstatat(directory, leaf, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw HerdrFailure.unsafePath
        }
        try checkSocket(info, uid: uid)
        return HerdrSocketIdentity(device: info.st_dev, inode: info.st_ino)
    }

    static func checkSocket(_ info: stat, uid: uid_t) throws {
        guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == uid,
              info.st_mode & 0o7777 & ~0o600 == 0 else { throw HerdrFailure.unsafePath }
    }

    static func checkAncestor(_ info: stat, uid: uid_t) throws {
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == uid || info.st_uid == 0,
              info.st_mode & 0o022 == 0 else { throw HerdrFailure.unsafePath }
    }

    static func checkPrivateParent(_ info: stat, uid: uid_t) throws {
        guard info.st_uid == uid, info.st_mode & 0o077 == 0 else { throw HerdrFailure.unsafePath }
    }

    private static func checkDirectory(_ descriptor: Int32, uid: uid_t, isParent: Bool) throws {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw HerdrFailure.unsafePath }
        try checkAncestor(info, uid: uid)
        if isParent { try checkPrivateParent(info, uid: uid) }
        guard let acl = acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED) else {
            guard errno == ENOENT else { throw HerdrFailure.unsafePath }
            return
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        var position = Int32(ACL_FIRST_ENTRY.rawValue)
        while acl_get_entry(acl, position, &entry) == 0 {
            guard let entry else { throw HerdrFailure.unsafePath }
            try checkACLEntry(entry)
            position = Int32(ACL_NEXT_ENTRY.rawValue)
        }
    }

    private static func checkACLEntry(_ entry: acl_entry_t) throws {
        var tag = ACL_UNDEFINED_TAG
        var permissions: acl_permset_t?
        guard acl_get_tag_type(entry, &tag) == 0, acl_get_permset(entry, &permissions) == 0,
              let permissions else { throw HerdrFailure.unsafePath }
        if tag == ACL_EXTENDED_ALLOW, writablePermissions.contains(where: { acl_get_perm_np(permissions, $0) != 0 }) {
            throw HerdrFailure.unsafePath
        }
    }
}
