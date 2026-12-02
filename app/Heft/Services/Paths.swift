import Darwin
import Foundation

struct PathIdentity: Codable, Equatable, Sendable {
    let device: UInt64
    let inode: UInt64
    let kind: UInt16

    static func read(_ path: String) throws -> Self {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw posixError() }
        return .init(device: UInt64(UInt32(bitPattern: info.st_dev)), inode: info.st_ino,
                     kind: info.st_mode & UInt16(S_IFMT))
    }

    var isDirectory: Bool { kind == UInt16(S_IFDIR) }
    var isSymlink: Bool { kind == UInt16(S_IFLNK) }
}

enum SafePath {
    static func within(_ path: String, _ root: String) -> Bool {
        path == root || path.hasPrefix(root == "/" ? "/" : root + "/")
    }

    static func parent(of path: String) -> String {
        (path as NSString).deletingLastPathComponent
    }

    static func resolvingExisting(_ path: String) throws -> String {
        guard let resolved = realpath(path, nil) else { throw posixError() }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func canonical(_ path: String) throws {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.hasPrefix("/"), !path.utf8.contains(0),
              path == "/" || parts.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw OperationError("The path is not absolute and normalized.")
        }
    }

    // Reject symlinks in every ancestor. Only restore is allowed to create missing parents.
    static func checkParents(_ path: String, create: Bool = false) throws {
        try canonical(path)
        var componentPath = ""
        for component in parent(of: path).split(separator: "/") {
            componentPath += "/" + component
            let info: PathIdentity
            do {
                info = try PathIdentity.read(componentPath)
            } catch where create && posixCode(of: error) == .ENOENT {
                if mkdir(componentPath, 0o700) != 0, errno != EEXIST { throw posixError() }
                info = try PathIdentity.read(componentPath)
            }
            guard info.isDirectory else {
                throw OperationError("A parent path is a link or is no longer a directory: \(componentPath)")
            }
        }
    }

    static func renameExclusively(_ source: String, to destination: String) throws {
        guard renamex_np(source, destination, UInt32(RENAME_EXCL)) == 0 else { throw posixError() }
    }
}

func posixError() -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
}

func posixCode(of error: Error) -> POSIXErrorCode? {
    let failure = error as NSError
    guard failure.domain == NSPOSIXErrorDomain, let code = Int32(exactly: failure.code) else { return nil }
    return POSIXErrorCode(rawValue: code)
}
