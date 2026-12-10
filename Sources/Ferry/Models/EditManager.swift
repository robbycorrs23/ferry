import AppKit
import FerryCore
import Observation

/// Double-click a remote file: download it to a local cache, open it in the
/// user's editor, and upload it back every time it is saved.
@Observable @MainActor
final class EditManager {
    struct Session: Identifiable {
        var id: String { "\(server.id)|\(remotePath)" }
        let server: Server
        let remotePath: String
        let localURL: URL
        var localMTime: Date
        var remoteMTime: UInt32?
        var remoteSize: UInt64?
        var lastUploaded: Date?
        var uploading = false
        var error: String?
        var name: String { SFTPConnection.lastComponent(remotePath) }
    }

    private(set) var sessions: [String: Session] = [:]
    private(set) var opening: Set<String> = []

    private let pool: ConnectionPool
    private weak var app: AppModel?
    @ObservationIgnored private var timer: Timer?

    static let cacheRoot: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/Ferry/Edits", isDirectory: true)

    init(pool: ConnectionPool, app: AppModel) {
        self.pool = pool
        self.app = app
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
    }

    var sortedSessions: [Session] {
        sessions.values.sorted { ($0.lastUploaded ?? .distantPast, $0.name) > ($1.lastUploaded ?? .distantPast, $1.name) }
    }

    private func localURL(for server: Server, path: String) -> URL {
        let safeServer = server.id.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        var rel = path
        while rel.hasPrefix("/") { rel.removeFirst() }
        return Self.cacheRoot.appendingPathComponent(safeServer, isDirectory: true).appendingPathComponent(rel)
    }

    func open(server: Server, item: FileItem) {
        let key = "\(server.id)|\(item.path)"
        guard !opening.contains(key) else { return }

        if item.size > 50_000_000 {
            let a = NSAlert()
            a.messageText = "Open \(item.name)?"
            a.informativeText = "This file is \(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file)). It will be downloaded before opening."
            a.addButton(withTitle: "Download and Open")
            a.addButton(withTitle: "Cancel")
            guard a.runModal() == .alertFirstButtonReturn else { return }
        }

        opening.insert(key)
        flog.info("edit", "Open \(server.name):\(item.path) for editing")
        Task {
            defer { opening.remove(key) }
            do {
                let conn = try await pool.connection(for: server, purpose: .transfer)
                let remote = try await conn.stat(item.path)
                let url = localURL(for: server, path: item.path)

                // Reuse the cached copy if nothing changed on either side.
                if let s = sessions[key], s.remoteMTime == remote.mtime, s.remoteSize == remote.size,
                   FileManager.default.fileExists(atPath: url.path) {
                    flog.info("edit", "Reusing the local copy of \(item.path) (unchanged on the server)")
                    app?.openInEditor(url, fromServer: true)
                    return
                }
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try await conn.get(remote: item.path, to: url) { _ in }
                FileSafety.markDownloaded(url, server: server, remotePath: item.path)
                let mtime = Self.mtime(url) ?? Date()
                sessions[key] = Session(server: server, remotePath: item.path, localURL: url,
                                        localMTime: mtime, remoteMTime: remote.mtime, remoteSize: remote.size)
                app?.openInEditor(url, fromServer: true)
            } catch {
                app?.showError("Couldn't open \(item.name)", error)
            }
        }
    }

    func stop(_ s: Session) {
        flog.info("edit", "Stop watching \(s.server.name):\(s.remotePath)")
        sessions[s.id] = nil
        try? FileManager.default.removeItem(at: s.localURL)
    }

    func stopAll() {
        flog.info("edit", "Stop watching all \(plural(sessions.count, "edited file"))")
        for s in sessions.values { try? FileManager.default.removeItem(at: s.localURL) }
        sessions.removeAll()
    }

    func reveal(_ s: Session) { NSWorkspace.shared.activateFileViewerSelecting([s.localURL]) }

    func uploadNow(_ s: Session) {
        upload(key: s.id, newMTime: Self.mtime(s.localURL) ?? Date())
    }

    func reopen(_ s: Session) { app?.openInEditor(s.localURL, fromServer: true) }

    static func mtime(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private func poll() {
        for (key, s) in sessions where !s.uploading {
            guard let m = Self.mtime(s.localURL) else { continue }
            if m > s.localMTime { upload(key: key, newMTime: m) }
        }
    }

    private func upload(key: String, newMTime: Date) {
        guard var s = sessions[key] else { return }
        s.uploading = true
        s.error = nil
        sessions[key] = s
        flog.info("edit", "Saved locally; uploading \(s.server.name):\(s.remotePath)")
        Task {
            do {
                let conn = try await pool.connection(for: s.server, purpose: .transfer)
                // Don't silently clobber someone else's change on the server.
                if let current = try? await conn.stat(s.remotePath),
                   let known = s.remoteMTime, current.mtime != known || current.size != s.remoteSize {
                    let a = NSAlert()
                    a.messageText = "\(s.name) changed on \(s.server.name)"
                    a.informativeText = "The file on the server was modified after you opened it. Upload your version anyway?"
                    a.addButton(withTitle: "Overwrite Server Copy")
                    a.addButton(withTitle: "Don't Upload")
                    a.alertStyle = .warning
                    let overwrite = a.runModal() == .alertFirstButtonReturn
                    flog.warn("edit", "\(s.remotePath) changed on \(s.server.name) since it was opened; user chose \(overwrite ? "overwrite" : "don't upload")")
                    if !overwrite {
                        s.uploading = false
                        s.localMTime = newMTime
                        s.error = "Not uploaded (server copy changed)"
                        sessions[key] = s
                        return
                    }
                }
                try await conn.put(from: s.localURL, to: s.remotePath) { _ in }
                let after = try? await conn.stat(s.remotePath)
                s.remoteMTime = after?.mtime
                s.remoteSize = after?.size
                s.lastUploaded = Date()
                s.localMTime = newMTime
                s.uploading = false
                sessions[key] = s
                app?.toast("Saved \(s.name) to \(s.server.name)", systemImage: "checkmark.circle.fill")
                app?.refreshPanes(server: s.server, dir: SFTPConnection.parent(of: s.remotePath))
            } catch {
                s.uploading = false
                s.localMTime = newMTime
                s.error = error.localizedDescription
                sessions[key] = s
                app?.toast("Upload of \(s.name) failed: \(error.localizedDescription)", systemImage: "exclamationmark.triangle.fill", isError: true)
            }
        }
    }
}
