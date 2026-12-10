import Foundation

/// What Ferry needs from a remote location: an SFTP server or an S3 bucket.
/// Paths are always absolute and `/`-separated. Errors use `SFTPError` codes (e.g. `.noSuchFile`)
/// so callers can treat both kinds alike.
public protocol RemoteFileSystem: AnyObject, Sendable {
    var isClosed: Bool { get }
    func close()

    /// What this kind of storage can do beyond plain files and folders.
    var capabilities: RemoteCapabilities { get }

    func realpath(_ path: String) async throws -> String
    func stat(_ path: String) async throws -> SFTPAttributes
    func statMany(_ paths: [String]) async throws -> [SFTPAttributes?]
    func exists(_ path: String) async throws -> Bool
    func listDirectory(_ path: String) async throws -> [SFTPName]

    func mkdir(_ path: String, permissions: UInt32?) async throws
    /// Creates `path` and any missing parents (a no-op where folders don't really exist, like S3).
    func mkdirs(_ path: String) async throws
    func remove(_ path: String) async throws
    func removeRecursive(_ path: String) async throws
    func rename(_ from: String, to: String) async throws
    func setPermissions(_ path: String, _ mode: UInt32) async throws
    func setModificationTime(_ path: String, _ date: Date) async throws

    /// Downloads to `local`; with `offset` > 0 the local file is appended to. `progress` gets bytes present locally.
    func get(remote: String, to local: URL, offset: UInt64, progress: @escaping (UInt64) -> Void) async throws
    /// Uploads `local`; `offset` > 0 continues an earlier upload where the storage supports it.
    func put(from local: URL, to remote: String, offset: UInt64, progress: @escaping (UInt64) -> Void) async throws
}

public struct RemoteCapabilities: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    /// Unix permissions (chmod).
    public static let permissions = RemoteCapabilities(rawValue: 1 << 0)
    /// Setting modification dates, so Compare/Sync can rely on them.
    public static let modificationTimes = RemoteCapabilities(rawValue: 1 << 1)
    /// A shell over ssh (Terminal, searching inside files).
    public static let shell = RemoteCapabilities(rawValue: 1 << 2)
}

public extension RemoteFileSystem {
    func mkdir(_ path: String) async throws { try await mkdir(path, permissions: nil) }
    func get(remote: String, to local: URL, progress: @escaping (UInt64) -> Void) async throws {
        try await get(remote: remote, to: local, offset: 0, progress: progress)
    }
    func put(from local: URL, to remote: String, progress: @escaping (UInt64) -> Void) async throws {
        try await put(from: local, to: remote, offset: 0, progress: progress)
    }
}

extension SFTPConnection: RemoteFileSystem {
    public var capabilities: RemoteCapabilities { [.permissions, .modificationTimes, .shell] }

    public func get(remote: String, to local: URL, offset: UInt64, progress: @escaping (UInt64) -> Void) async throws {
        try await download(remote: remote, to: local, offset: offset, progress: progress)
    }

    public func put(from local: URL, to remote: String, offset: UInt64, progress: @escaping (UInt64) -> Void) async throws {
        try await upload(from: local, to: remote, offset: offset, progress: progress)
    }
}

public extension SFTPName {
    init(filename: String, attrs: SFTPAttributes, longname: String = "") {
        self.init(filename: filename, longname: longname, attrs: attrs)
    }
}
