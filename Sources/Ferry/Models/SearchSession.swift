import Foundation
import FerryCore
import Observation

@Observable @MainActor
final class SearchSession: Identifiable {
    enum Mode: String, CaseIterable { case names = "File names", contents = "Inside files" }

    let id = UUID()
    let side: PaneSide
    let location: PaneLocation
    let root: String

    var query = ""
    var mode: Mode = .names
    var excludes: String { didSet { UserDefaults.standard.set(excludes, forKey: "searchExcludes") } }
    private(set) var results: [SearchHit] = []
    private(set) var foldersScanned = 0
    private(set) var running = false
    private(set) var error: String?
    private(set) var searchedQuery = ""
    let limit = 2000

    @ObservationIgnored private var task: Task<Void, Never>?

    init(pane: PaneModel) {
        side = pane.side
        location = pane.location
        root = pane.path
        excludes = UserDefaults.standard.string(forKey: "searchExcludes") ?? ".git, node_modules"
    }

    var limitReached: Bool { results.count >= limit }

    func relativeFolder(_ hit: SearchHit) -> String {
        let parent = SFTPConnection.parent(of: hit.path)
        if parent == root { return "." }
        if parent.hasPrefix(root + "/") { return String(parent.dropFirst(root.count + 1)) }
        if root == "/" { return String(parent.dropFirst()) }
        return parent
    }

    func start(pool: ConnectionPool) {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        task?.cancel()
        results = []
        foldersScanned = 0
        error = nil
        running = true
        searchedQuery = q
        let patterns = TreeScanner.parsePatterns(excludes)
        let loc = location, root = self.root, mode = self.mode, limit = self.limit
        flog.info("search", "Search \(mode == .names ? "names" : "contents") for \"\(q)\" in \(loc.logName):\(root)")

        task = Task {
            do {
                switch (mode, loc) {
                case (.names, .local):
                    try await Task.detached {
                        try FileSearch.searchLocal(root: root, query: q, exclude: patterns, limit: limit) { p in
                            Task { @MainActor in self.absorb(p) }
                        }
                    }.value
                case let (.names, .remote(server)):
                    let conn = try await pool.connection(for: server, purpose: .transfer)
                    try await FileSearch.searchRemote(conn, root: root, query: q, exclude: patterns, limit: limit) { p in
                        Task { @MainActor in self.absorb(p) }
                    }
                case (.contents, .local):
                    let paths = try await Self.grepLocal(root: root, text: q, exclude: patterns, limit: limit)
                    results = paths.compactMap { p in
                        FileItem.local(at: p, name: (p as NSString).lastPathComponent).map {
                            SearchHit(path: p, name: $0.name, isDirectory: false, size: $0.size, mtime: $0.modified)
                        }
                    }
                case let (.contents, .remote(server)) where server.isS3:
                    _ = server
                    throw NSError(domain: "Ferry", code: 3, userInfo: [NSLocalizedDescriptionKey:
                        "Searching inside files isn't available on S3. Use File names search, or download the files first."])
                case let (.contents, .remote(server)):
                    let cmd = FileSearch.remoteGrepCommand(root: root, text: q, exclude: patterns, limit: limit)
                    let out = try await SSHCommand.run(server.target, command: cmd, environment: ConnectionPool.environment(for: server))
                    let err = out.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    let lower = err.lowercased()
                    if lower.contains("only sftp") || lower.contains("sftp connections only") || lower.contains("internal-sftp")
                        || (out.status != 0 && out.stdout.isEmpty && lower.contains("not allowed")) {
                        throw NSError(domain: "Ferry", code: 1, userInfo: [NSLocalizedDescriptionKey:
                            "Searching inside files needs shell (ssh) access, and this login only allows file transfers. Use File names search instead."])
                    }
                    if out.status == 255 {
                        throw NSError(domain: "Ferry", code: 2, userInfo: [NSLocalizedDescriptionKey:
                            err.isEmpty ? "ssh couldn't run the search on the server." : err])
                    }
                    let paths = out.stdout.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
                    let conn = try? await pool.connection(for: server, purpose: .transfer)
                    let attrs = (try? await conn?.statMany(paths)) ?? Array(repeating: nil, count: paths.count)
                    results = zip(paths, attrs).map { p, a in
                        SearchHit(path: p, name: SFTPConnection.lastComponent(p), isDirectory: false,
                                  size: a??.size.map(Int64.init), mtime: a??.modified)
                    }
                }
                flog.info("search", "Search for \"\(q)\" found \(plural(results.count, "result"))")
            } catch {
                if !Task.isCancelled && !(error is CancellationError) {
                    flog.error("search", "Search for \"\(q)\" failed: \(error.localizedDescription)")
                    self.error = error.localizedDescription
                }
            }
            if !Task.isCancelled { running = false }
        }
    }

    func stop() {
        task?.cancel()
        running = false
    }

    private func absorb(_ p: FileSearch.Progress) {
        guard running else { return }
        results.append(contentsOf: p.hits)
        foldersScanned = max(foldersScanned, p.foldersScanned)
    }

    private nonisolated static func grepLocal(root: String, text: String, exclude: [String], limit: Int) async throws -> [String] {
        try await Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/grep")
            p.arguments = FileSearch.grepArguments(root: root, text: text, exclude: exclude)
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            try p.run()
            var lines: [String] = []
            var buffer = Data()
            while let chunk = try pipe.fileHandleForReading.read(upToCount: 65536), !chunk.isEmpty {
                if Task.isCancelled || lines.count >= limit { p.terminate(); break }
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: 10) {
                    lines.append(String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self))
                    buffer.removeSubrange(buffer.startIndex...nl)
                }
            }
            p.waitUntilExit()
            return Array(lines.prefix(limit))
        }.value
    }
}
