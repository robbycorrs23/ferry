import Foundation

/// One file or folder in a scanned tree, keyed elsewhere by its path relative to the root.
public struct SyncEntry: Equatable, Sendable {
    public var isDirectory: Bool
    public var size: Int64
    public var mtime: Int64     // whole seconds since 1970

    public init(isDirectory: Bool, size: Int64, mtime: Int64) {
        self.isDirectory = isDirectory; self.size = size; self.mtime = mtime
    }
}

public typealias SyncTree = [String: SyncEntry]

public enum SyncDirection: String, CaseIterable, Sendable {
    case leftToRight, rightToLeft, both
}

public struct SyncOptions: Equatable, Sendable {
    public var direction: SyncDirection = .leftToRight
    /// When false only sizes are compared (useful when dates weren't preserved).
    public var compareDates = true
    /// Only overwrite a file when the source copy is newer. Otherwise any difference overwrites.
    public var onlyNewer = true
    /// Remove files on the destination that aren't in the source (one-way only).
    public var deleteExtras = false
    /// Seconds of clock/rounding slack when comparing dates.
    public var tolerance: Int64 = 2

    public init() {}
}

public struct SyncAction: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case copyToRight, copyToLeft, deleteRight, deleteLeft }

    public var id: String { "\(kind)|\(path)" }
    public var kind: Kind
    public var path: String          // relative, "/" separated
    public var isDirectory: Bool
    public var size: Int64           // bytes to transfer (0 for folders/deletes)
    public var mtime: Int64?         // source modification time, for copies
    public var reason: String
    /// Risky or ambiguous actions start unticked in the preview.
    public var enabledByDefault: Bool

    public var isCopy: Bool { kind == .copyToRight || kind == .copyToLeft }
}

public enum CompareStatus: Equatable, Sendable {
    case same, onlyHere, newer, older, differs
}

public enum SyncPlanner {
    /// Status of one item relative to the item with the same name in the other folder.
    public static func status(_ here: SyncEntry?, _ there: SyncEntry?, compareDates: Bool = true, tolerance: Int64 = 2) -> CompareStatus {
        guard let here else { return .same }
        guard let there else { return .onlyHere }
        if here.isDirectory || there.isDirectory {
            return here.isDirectory == there.isDirectory ? .same : .differs
        }
        let dt = here.mtime - there.mtime
        if compareDates && abs(dt) > tolerance { return dt > 0 ? .newer : .older }
        if here.size != there.size { return .differs }
        return .same
    }

    public static func plan(left: SyncTree, right: SyncTree, options o: SyncOptions) -> [SyncAction] {
        var actions: [SyncAction] = []
        let allPaths = Set(left.keys).union(right.keys).sorted()
        // Paths under a folder that is itself being created or deleted are handled by that folder.
        var deletedDirs: [String] = []

        func under(_ path: String, _ dirs: [String]) -> Bool {
            dirs.contains { path.hasPrefix($0 + "/") }
        }

        func copy(_ e: SyncEntry, _ path: String, toRight: Bool, reason: String, enabled: Bool = true) {
            actions.append(SyncAction(kind: toRight ? .copyToRight : .copyToLeft, path: path, isDirectory: e.isDirectory,
                                      size: e.isDirectory ? 0 : e.size, mtime: e.mtime, reason: reason, enabledByDefault: enabled))
        }

        for path in allPaths {
            if under(path, deletedDirs) { continue }
            let l = left[path], r = right[path]

            switch (l, r) {
            case let (l?, nil):
                switch o.direction {
                case .leftToRight, .both: copy(l, path, toRight: true, reason: l.isDirectory ? "New folder" : "Only on left")
                case .rightToLeft:
                    if o.deleteExtras {
                        actions.append(SyncAction(kind: .deleteLeft, path: path, isDirectory: l.isDirectory, size: 0, mtime: nil,
                                                  reason: "Not on right", enabledByDefault: true))
                        if l.isDirectory { deletedDirs.append(path) }
                    }
                }
            case let (nil, r?):
                switch o.direction {
                case .rightToLeft, .both: copy(r, path, toRight: false, reason: r.isDirectory ? "New folder" : "Only on right")
                case .leftToRight:
                    if o.deleteExtras {
                        actions.append(SyncAction(kind: .deleteRight, path: path, isDirectory: r.isDirectory, size: 0, mtime: nil,
                                                  reason: "Not on left", enabledByDefault: true))
                        if r.isDirectory { deletedDirs.append(path) }
                    }
                }
            case let (l?, r?):
                if l.isDirectory && r.isDirectory { continue }
                if l.isDirectory != r.isDirectory {
                    // A file on one side and a folder on the other: never resolve automatically.
                    switch o.direction {
                    case .leftToRight: copy(l, path, toRight: true, reason: "File on one side, folder on the other", enabled: false)
                    case .rightToLeft: copy(r, path, toRight: false, reason: "File on one side, folder on the other", enabled: false)
                    case .both: break
                    }
                    continue
                }
                let s = status(l, r, compareDates: o.compareDates, tolerance: o.tolerance)
                if s == .same { continue }
                let dt = l.mtime - r.mtime
                let leftNewer = dt > o.tolerance, rightNewer = -dt > o.tolerance

                switch o.direction {
                case .leftToRight:
                    if rightNewer && o.onlyNewer {
                        copy(l, path, toRight: true, reason: "Right is newer", enabled: false)
                    } else {
                        copy(l, path, toRight: true, reason: leftNewer ? "Left is newer" : "Different size")
                    }
                case .rightToLeft:
                    if leftNewer && o.onlyNewer {
                        copy(r, path, toRight: false, reason: "Left is newer", enabled: false)
                    } else {
                        copy(r, path, toRight: false, reason: rightNewer ? "Right is newer" : "Different size")
                    }
                case .both:
                    if leftNewer { copy(l, path, toRight: true, reason: "Left is newer") }
                    else if rightNewer { copy(r, path, toRight: false, reason: "Right is newer") }
                    else { copy(l, path, toRight: true, reason: "Same date, different size", enabled: false) }
                }
            case (nil, nil):
                break
            }
        }
        return actions
    }
}

/// Builds SyncTrees by walking a local folder or a remote one over SFTP.
public enum TreeScanner {
    public static func isExcluded(_ name: String, _ patterns: [String]) -> Bool {
        patterns.contains { fnmatch($0, name, 0) == 0 }
    }

    public static func parsePatterns(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    public static func scanLocal(_ root: String, exclude: [String], progress: ((Int) -> Void)? = nil) throws -> SyncTree {
        var tree: SyncTree = [:]
        let fm = FileManager.default
        let realRoot: String = {
            guard let r = realpath(root, nil) else { return root }
            defer { free(r) }
            return String(cString: r)
        }()
        func insideRoot(_ path: String) -> Bool {
            guard let r = realpath(path, nil) else { return false }
            defer { free(r) }
            return String(cString: r).hasPrefix(realRoot + "/")
        }
        func walk(_ dir: String, _ rel: String) throws {
            try Task.checkCancellation()
            for name in try fm.contentsOfDirectory(atPath: dir) where !isExcluded(name, exclude) {
                let full = (dir as NSString).appendingPathComponent(name)
                let r = rel.isEmpty ? name : rel + "/" + name
                var st = stat()
                guard stat(full, &st) == 0 else { continue }   // follows file symlinks; dangling ones are skipped
                var lst = stat()
                lstat(full, &lst)
                let isDir = (st.st_mode & S_IFMT) == S_IFDIR
                let isLink = (lst.st_mode & S_IFMT) == S_IFLNK
                if isDir && isLink { continue }                   // don't follow folder links
                if isLink && !insideRoot(full) { continue }       // nor links that point outside the folder
                tree[r] = SyncEntry(isDirectory: isDir, size: isDir ? 0 : Int64(st.st_size), mtime: Int64(st.st_mtimespec.tv_sec))
                if tree.count % 500 == 0 { progress?(tree.count) }
                if isDir { try walk(full, r) }
            }
        }
        try walk(root, "")
        progress?(tree.count)
        return tree
    }

    /// Lists folders several at a time (SFTP requests are pipelined), which is much faster on big sites.
    public static func scanRemote(_ conn: any RemoteFileSystem, _ root: String, exclude: [String],
                                  concurrency: Int = 8, progress: (@Sendable (Int) -> Void)? = nil) async throws -> SyncTree {
        var tree: SyncTree = [:]
        var queue: [String] = [""]   // relative folder paths still to list

        func absolute(_ rel: String) -> String { rel.isEmpty ? root : SFTPConnection.join(root, rel) }

        while !queue.isEmpty {
            try Task.checkCancellation()
            let batch = Array(queue.prefix(concurrency))
            queue.removeFirst(batch.count)
            let results = try await withThrowingTaskGroup(of: (String, [SFTPName], [String: SFTPAttributes]).self) { group in
                for rel in batch {
                    group.addTask {
                        let dir = absolute(rel)
                        let names = try await conn.listDirectory(dir)
                        let links = names.filter { $0.attrs.isSymlink && !isExcluded($0.filename, exclude) }
                        let attrs = try await conn.statMany(links.map { SFTPConnection.join(dir, $0.filename) })
                        var map: [String: SFTPAttributes] = [:]
                        for (l, a) in zip(links, attrs) { if let a { map[l.filename] = a } }
                        return (rel, names, map)
                    }
                }
                var out: [(String, [SFTPName], [String: SFTPAttributes])] = []
                for try await r in group { out.append(r) }
                return out
            }
            for (rel, names, linkTargets) in results {
                for n in names where !isExcluded(n.filename, exclude) {
                    let r = rel.isEmpty ? n.filename : rel + "/" + n.filename
                    var a = n.attrs
                    if a.isSymlink {
                        guard let t = linkTargets[n.filename], !t.isDirectory else { continue }
                        a = t
                    }
                    let isDir = a.isDirectory
                    tree[r] = SyncEntry(isDirectory: isDir, size: isDir ? 0 : Int64(a.size ?? 0), mtime: Int64(a.mtime ?? 0))
                    if isDir { queue.append(r) }
                }
            }
            progress?(tree.count)
        }
        return tree
    }
}
