import Foundation

public struct SFTPAttributes: Equatable, Sendable {
    static let flagSize: UInt32 = 0x1
    static let flagUIDGID: UInt32 = 0x2
    static let flagPermissions: UInt32 = 0x4
    static let flagACModTime: UInt32 = 0x8
    static let flagExtended: UInt32 = 0x8000_0000

    public var size: UInt64?
    public var uid: UInt32?
    public var gid: UInt32?
    public var permissions: UInt32?
    public var atime: UInt32?
    public var mtime: UInt32?

    public init(size: UInt64? = nil, uid: UInt32? = nil, gid: UInt32? = nil,
                permissions: UInt32? = nil, atime: UInt32? = nil, mtime: UInt32? = nil) {
        self.size = size; self.uid = uid; self.gid = gid
        self.permissions = permissions; self.atime = atime; self.mtime = mtime
    }

    public var fileType: UInt32? { permissions.map { $0 & 0o170000 } }
    public var isDirectory: Bool { fileType == 0o040000 }
    public var isSymlink: Bool { fileType == 0o120000 }
    public var isRegularFile: Bool { fileType == 0o100000 }
    public var modified: Date? { mtime.map { Date(timeIntervalSince1970: TimeInterval($0)) } }
}

public struct SFTPName: Sendable {
    public var filename: String
    public var longname: String
    public var attrs: SFTPAttributes

    /// Owner and group names parsed from the `ls -l` style longname, when the server supplies one.
    public var ownerAndGroup: (String, String)? {
        let parts = longname.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 4 else { return nil }
        return (String(parts[2]), String(parts[3]))
    }
}

public enum SFTPStatusCode: UInt32, Sendable {
    case ok = 0, eof, noSuchFile, permissionDenied, failure, badMessage, noConnection, connectionLost, opUnsupported
}

public enum SFTPError: Error, LocalizedError, Sendable {
    case status(code: UInt32, message: String)
    case protocolError(String)
    case connectionClosed(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case let .status(code, message):
            let base: String
            switch SFTPStatusCode(rawValue: code) {
            case .noSuchFile: base = "No such file or folder"
            case .permissionDenied: base = "Permission denied"
            case .eof: base = "End of file"
            case .opUnsupported: base = "Operation not supported by server"
            default: base = "Server error \(code)"
            }
            if message.isEmpty || message.lowercased() == base.lowercased() { return base }
            return "\(base): \(message)"
        case let .protocolError(m): return "SFTP protocol error: \(m)"
        case let .connectionClosed(m): return m
        case .cancelled: return "Cancelled"
        }
    }

    public var isNoSuchFile: Bool {
        if case let .status(code, _) = self { return code == SFTPStatusCode.noSuchFile.rawValue }
        return false
    }
}

public struct OpenFlags: OptionSet, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static let read = OpenFlags(rawValue: 0x1)
    public static let write = OpenFlags(rawValue: 0x2)
    public static let append = OpenFlags(rawValue: 0x4)
    public static let create = OpenFlags(rawValue: 0x8)
    public static let truncate = OpenFlags(rawValue: 0x10)
    public static let exclusive = OpenFlags(rawValue: 0x20)
}

enum PacketType: UInt8 {
    case initialize = 1, version = 2, open = 3, close = 4, read = 5, write = 6, lstat = 7, fstat = 8
    case setstat = 9, fsetstat = 10, opendir = 11, readdir = 12, remove = 13, mkdir = 14, rmdir = 15
    case realpath = 16, stat = 17, rename = 18, readlink = 19, symlink = 20
    case status = 101, handle = 102, data = 103, name = 104, attrs = 105
    case extended = 200, extendedReply = 201
}

struct Packet {
    let type: UInt8
    let payload: Data   // everything after the request id

    var reader: ByteReader { ByteReader(payload) }
}
