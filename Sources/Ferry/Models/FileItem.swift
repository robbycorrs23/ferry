import Foundation
import FerryCore
import UniformTypeIdentifiers
import AppKit

struct FileItem: Identifiable, Hashable, Sendable {
    var id: String { path }
    let name: String
    let path: String
    let isDirectory: Bool
    let isSymlink: Bool
    let size: Int64
    let modified: Date?
    let permissions: UInt32?
    let owner: String?

    var isHidden: Bool { name.hasPrefix(".") }

    var syncEntry: SyncEntry {
        SyncEntry(isDirectory: isDirectory, size: isDirectory ? 0 : size,
                  mtime: Int64((modified ?? .distantPast).timeIntervalSince1970.rounded(.down)))
    }

    // Sort keys (Table sorting needs Comparable non-optional values).
    var sortName: String { name.lowercased() }
    var sortSize: Int64 { isDirectory ? -1 : size }
    var sortDate: Date { modified ?? .distantPast }
    var kind: String {
        if isDirectory { return "Folder" }
        let ext = (name as NSString).pathExtension
        if ext.isEmpty { return "Document" }
        return UTType(filenameExtension: ext)?.localizedDescription ?? ext.uppercased()
    }

    var permissionString: String {
        guard let p = permissions else { return "" }
        let chars: [Character] = ["r", "w", "x"]
        var s = isSymlink ? "l" : (isDirectory ? "d" : "-")
        for i in 0..<9 {
            let bit = UInt32(1) << UInt32(8 - i)
            s.append(p & bit != 0 ? chars[i % 3] : "-")
        }
        return s
    }

    var octalPermissions: String {
        guard let p = permissions else { return "" }
        return String(p & 0o7777, radix: 8)
    }

    static func fromRemote(_ n: SFTPName, dir: String, linkTarget: SFTPAttributes? = nil) -> FileItem {
        let a = n.attrs
        let isLink = a.isSymlink
        let isDir = isLink ? (linkTarget?.isDirectory ?? false) : a.isDirectory
        return FileItem(name: n.filename, path: SFTPConnection.join(dir, n.filename),
                        isDirectory: isDir, isSymlink: isLink,
                        size: Int64(isLink ? (linkTarget?.size ?? a.size ?? 0) : (a.size ?? 0)),
                        modified: a.modified, permissions: a.permissions,
                        owner: n.ownerAndGroup.map { "\($0.0):\($0.1)" })
    }

    static func local(at path: String, name: String) -> FileItem? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        let isLink = (st.st_mode & S_IFMT) == S_IFLNK
        var target = st
        if isLink { _ = stat(path, &target) }
        let isDir = (target.st_mode & S_IFMT) == S_IFDIR
        let mtime = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
        var owner: String?
        if let pw = getpwuid(st.st_uid) { owner = String(cString: pw.pointee.pw_name) }
        return FileItem(name: name, path: path, isDirectory: isDir, isSymlink: isLink,
                        size: Int64(target.st_size), modified: mtime,
                        permissions: UInt32(st.st_mode), owner: owner)
    }

    @MainActor var icon: NSImage {
        if isDirectory { return FileIcons.folder }
        return FileIcons.icon(forExtension: (name as NSString).pathExtension)
    }
}

@MainActor
enum FileIcons {
    static let folder: NSImage = NSWorkspace.shared.icon(for: .folder)
    private static var cache: [String: NSImage] = [:]

    static func icon(forExtension ext: String) -> NSImage {
        let key = ext.lowercased()
        if let i = cache[key] { return i }
        let type = UTType(filenameExtension: key) ?? .data
        let i = NSWorkspace.shared.icon(for: type)
        cache[key] = i
        return i
    }
}

/// Payload for dragging rows into the other pane.
struct RowDragPayload: Codable {
    /// nil when the row is from a pane showing this Mac.
    var server: Server?
    var items: [Item]
    struct Item: Codable { var path: String; var name: String; var isDirectory: Bool; var size: Int64; var modified: Date? }
}

extension UTType {
    static let ferryRows = UTType(exportedAs: "com.didit.ferry.remote-items", conformingTo: .data)
}
