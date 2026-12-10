import Foundation

public struct SearchHit: Identifiable, Hashable, Sendable {
    public var id: String { path }
    public var path: String
    public var name: String
    public var isDirectory: Bool
    public var size: Int64?
    public var mtime: Date?

    public init(path: String, name: String, isDirectory: Bool, size: Int64?, mtime: Date?) {
        self.path = path; self.name = name; self.isDirectory = isDirectory; self.size = size; self.mtime = mtime
    }
}

public enum FileSearch {
    /// "*.php" / "wp-?" use shell-style wildcards; anything else is a case-insensitive "contains".
    public static func matcher(_ query: String) -> @Sendable (String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces)
        if q.contains("*") || q.contains("?") || q.contains("[") {
            return { fnmatch(q, $0, FNM_CASEFOLD) == 0 }
        }
        return { $0.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    public struct Progress: Sendable {
        public var hits: [SearchHit]
        public var foldersScanned: Int
    }

    /// Walks a remote folder tree several folders at a time and reports matching names in batches.
    public static func searchRemote(_ conn: any RemoteFileSystem, root: String, query: String, exclude: [String],
                                    limit: Int = 2000, concurrency: Int = 8,
                                    onProgress: @Sendable (Progress) -> Void) async throws {
        let match = matcher(query)
        var queue = [root]
        var found = 0
        var folders = 0
        while !queue.isEmpty && found < limit {
            try Task.checkCancellation()
            let batch = Array(queue.prefix(concurrency))
            queue.removeFirst(batch.count)
            let listed = try await withThrowingTaskGroup(of: (String, [SFTPName]).self) { group in
                for dir in batch {
                    group.addTask {
                        // Unreadable folders are skipped rather than failing the whole search.
                        (dir, (try? await conn.listDirectory(dir)) ?? [])
                    }
                }
                var out: [(String, [SFTPName])] = []
                for try await r in group { out.append(r) }
                return out
            }
            var hits: [SearchHit] = []
            for (dir, names) in listed {
                folders += 1
                for n in names where !TreeScanner.isExcluded(n.filename, exclude) {
                    let path = SFTPConnection.join(dir, n.filename)
                    let isDir = n.attrs.isDirectory
                    if isDir { queue.append(path) }
                    if match(n.filename) && found < limit {
                        found += 1
                        hits.append(SearchHit(path: path, name: n.filename, isDirectory: isDir,
                                              size: isDir ? nil : n.attrs.size.map(Int64.init), mtime: n.attrs.modified))
                    }
                }
            }
            onProgress(Progress(hits: hits, foldersScanned: folders))
        }
    }

    public static func searchLocal(root: String, query: String, exclude: [String], limit: Int = 2000,
                                   onProgress: (Progress) -> Void) throws {
        let match = matcher(query)
        var queue = [root]
        var found = 0
        var folders = 0
        let fm = FileManager.default
        while let dir = queue.first, found < limit {
            queue.removeFirst()
            try Task.checkCancellation()
            folders += 1
            var hits: [SearchHit] = []
            for name in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where !TreeScanner.isExcluded(name, exclude) {
                let path = (dir as NSString).appendingPathComponent(name)
                var st = stat()
                guard lstat(path, &st) == 0 else { continue }
                let isDir = (st.st_mode & S_IFMT) == S_IFDIR
                if isDir { queue.append(path) }
                if match(name) && found < limit {
                    found += 1
                    hits.append(SearchHit(path: path, name: name, isDirectory: isDir,
                                          size: isDir ? nil : Int64(st.st_size),
                                          mtime: Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))))
                }
            }
            if !hits.isEmpty || folders % 200 == 0 { onProgress(Progress(hits: hits, foldersScanned: folders)) }
        }
        onProgress(Progress(hits: [], foldersScanned: folders))
    }

    /// grep arguments that list files containing `text` (case-insensitive, plain text, binaries skipped).
    public static func grepArguments(root: String, text: String, exclude: [String]) -> [String] {
        var args = ["-rIlFi"]
        for e in exclude { args += ["--exclude-dir=\(e)", "--exclude=\(e)"] }
        args += ["-e", text, "--", root]
        return args
    }

    /// Shell command for running the content search on a server over ssh.
    public static func remoteGrepCommand(root: String, text: String, exclude: [String], limit: Int) -> String {
        let args = grepArguments(root: root, text: text, exclude: exclude).map(SSHCommand.shellQuote).joined(separator: " ")
        return "LC_ALL=C grep \(args) 2>/dev/null | head -n \(limit)"
    }
}

extension SSHCommand {
    public struct Output: Sendable {
        public var stdout: String
        public var stderr: String
        public var status: Int32
    }

    /// Runs a command on the server (needs shell access; SFTP-only accounts will refuse).
    public static func run(_ target: SSHTarget, command: String, environment: [String: String]? = nil) async throws -> Output {
        try await runProcess(sshPath, baseOptions(for: target) + ["--", target.host, command], environment: environment)
    }

    /// Runs a program and collects its output (no shell involved).
    public static func runProcess(_ executable: String, _ arguments: [String], environment: [String: String]? = nil) async throws -> Output {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = arguments
        if let environment { p.environment = environment }
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Output, Error>) in
                let outData = LockedData(), errData = LockedData()
                out.fileHandleForReading.readabilityHandler = { h in
                    let d = h.availableData
                    if d.isEmpty { h.readabilityHandler = nil } else { outData.append(d) }
                }
                err.fileHandleForReading.readabilityHandler = { h in
                    let d = h.availableData
                    if d.isEmpty { h.readabilityHandler = nil } else { errData.append(d) }
                }
                p.terminationHandler = { proc in
                    // Collect anything still buffered in the stdout pipe.
                    out.fileHandleForReading.readabilityHandler = nil
                    if let rest = try? out.fileHandleForReading.readToEnd() { outData.append(rest) }
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
                        cont.resume(returning: Output(stdout: String(decoding: outData.data, as: UTF8.self),
                                                      stderr: String(decoding: errData.data, as: UTF8.self),
                                                      status: proc.terminationStatus))
                    }
                }
                do { try p.run() } catch { cont.resume(throwing: error) }
            }
        } onCancel: {
            if p.isRunning { p.terminate() }
        }
    }
}

final class LockedData: @unchecked Sendable {
    private let lock = NSLock()
    private var buf = Data()
    func append(_ d: Data) { lock.withLock { buf.append(d) } }
    var data: Data { lock.withLock { buf } }
}
