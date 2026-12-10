import Foundation
import FerryCore
import Observation

struct TransferRoot: Sendable {
    var source: String
    var destination: String
    var isDirectory: Bool
    var size: Int64
    var mtime: Date? = nil
}

struct TransferFile: Sendable {
    var source: String
    var destination: String
    var size: Int64
    var isDirectory: Bool
    var mtime: Date? = nil
}

@Observable @MainActor
final class TransferJob: Identifiable {
    enum Direction { case upload, download }
    enum State: Equatable {
        case queued, preparing, running, paused, completed, cancelled
        case failed(String)

        var isActive: Bool { self == .queued || self == .preparing || self == .running }
        var isFinished: Bool {
            switch self { case .completed, .cancelled, .failed: return true; default: return false }
        }
    }

    let id = UUID()
    let direction: Direction
    let server: Server
    let roots: [TransferRoot]
    let title: String
    let destinationDir: String
    let created = Date()

    var state: State = .queued {
        didSet {
            guard state != oldValue else { return }
            var extra = ""
            if state == .completed {
                let secs = max(0.001, Date().timeIntervalSince(created))
                extra = String(format: ", %@ in %.1fs", ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file), secs)
            }
            let line = "\(logName): \(oldValue.logName) → \(state.logName)\(extra)"
            if case .failed = state { flog.error("transfer", line) } else { flog.info("transfer", line) }
        }
    }
    var files: [TransferFile]?
    var totalBytes: Int64 = 0
    var completedBytes: Int64 = 0       // bytes of fully finished files
    var fileIndex = 0
    var fileOffset: Int64 = 0           // bytes done in the current file
    var currentName = ""
    var speed: Double = 0               // bytes/sec, smoothed
    var pausedByGlobal = false
    var finishedAt: Date?
    /// Extra context shown under the title, e.g. "Step 1 of 2" for server-to-server copies.
    var note: String?
    /// Hidden jobs (e.g. drag-to-Finder downloads that are later removed) still show progress.
    @ObservationIgnored var onFinish: ((TransferJob) -> Void)?

    @ObservationIgnored var task: Task<Void, Never>?
    @ObservationIgnored private var lastSample: (Date, Int64)?

    init(direction: Direction, server: Server, roots: [TransferRoot], destinationDir: String) {
        self.direction = direction
        self.server = server
        self.roots = roots
        self.destinationDir = destinationDir
        let first = SFTPConnection.lastComponent(roots.first?.source ?? "")
        self.title = roots.count == 1 ? first : "\(first) + \(roots.count - 1) more"
        self.totalBytes = roots.filter { !$0.isDirectory }.reduce(0) { $0 + $1.size }
    }

    /// A job whose file list is already known (used by Sync).
    init(direction: Direction, server: Server, files: [TransferFile], title: String, destinationDir: String) {
        self.direction = direction
        self.server = server
        self.roots = []
        self.destinationDir = destinationDir
        self.title = title
        self.files = files
        self.totalBytes = files.reduce(0) { $0 + $1.size }
    }

    var doneBytes: Int64 { completedBytes + fileOffset }

    var fraction: Double {
        if state == .completed { return 1 }
        guard totalBytes > 0 else { return files != nil && fileIndex >= (files?.count ?? 0) ? 1 : 0 }
        return min(1, Double(doneBytes) / Double(totalBytes))
    }

    var eta: TimeInterval? {
        guard state == .running, speed > 1 else { return nil }
        return Double(max(0, totalBytes - doneBytes)) / speed
    }

    var fileCountText: String {
        guard let files else { return "" }
        let n = files.filter { !$0.isDirectory }.count
        guard n > 1 else { return "" }
        let done = files.prefix(fileIndex).filter { !$0.isDirectory }.count
        return "\(min(done + 1, n)) of \(n) files"
    }

    func updateProgress(fileIndex i: Int, offset: Int64) {
        guard i == fileIndex, offset > fileOffset else { return }
        fileOffset = offset
        sampleSpeed()
    }

    func finishFile(_ i: Int) {
        guard let files, i == fileIndex else { return }
        if !files[i].isDirectory { completedBytes += files[i].size }
        fileOffset = 0
        fileIndex = i + 1
        sampleSpeed()
    }

    private func sampleSpeed() {
        let now = Date()
        let done = doneBytes
        if let (t, b) = lastSample {
            let dt = now.timeIntervalSince(t)
            guard dt >= 0.25 else { return }
            let inst = Double(done - b) / dt
            speed = speed == 0 ? inst : speed * 0.7 + inst * 0.3
        }
        lastSample = (now, done)
    }

    func resetSpeed() { speed = 0; lastSample = nil }
}

@Observable @MainActor
final class TransferManager {
    private(set) var jobs: [TransferJob] = []
    var isPaused = false
    var maxConcurrent: Int {
        let v = UserDefaults.standard.integer(forKey: "maxConcurrentTransfers")
        return v > 0 ? v : 3
    }

    private let pool: ConnectionPool
    /// Called after a job finishes so panes showing the destination can refresh.
    var onJobFinished: ((TransferJob) -> Void)?

    init(pool: ConnectionPool) { self.pool = pool }

    var activeCount: Int { jobs.filter { $0.state.isActive }.count }
    var runningCount: Int { jobs.filter { $0.state == .running || $0.state == .preparing }.count }
    var hasUnfinished: Bool { jobs.contains { !$0.state.isFinished } }

    /// Combined progress of everything not yet finished (for the toolbar ring).
    var overallFraction: Double? {
        let live = jobs.filter { !$0.state.isFinished }
        guard !live.isEmpty else { return nil }
        let total = live.reduce(Int64(0)) { $0 + $1.totalBytes }
        guard total > 0 else { return 0 }
        return Double(live.reduce(Int64(0)) { $0 + $1.doneBytes }) / Double(total)
    }

    var overallSpeed: Double { jobs.filter { $0.state == .running }.reduce(0) { $0 + $1.speed } }

    func enqueue(_ job: TransferJob) {
        let files = job.roots.isEmpty ? (job.files?.count ?? 0) : job.roots.count
        flog.info("transfer", "Queued \(job.logName): \(plural(files, "item"))\(isPaused ? " (all transfers are paused)" : "")")
        jobs.insert(job, at: 0)
        if isPaused { job.state = .paused; job.pausedByGlobal = true }
        schedule()
    }

    func schedule() {
        guard !isPaused else { return }
        var running = runningCount
        // Oldest first.
        for job in jobs.reversed() where job.state == .queued && running < maxConcurrent {
            start(job)
            running += 1
        }
    }

    func pause(_ job: TransferJob) {
        guard job.state.isActive else { return }
        flog.info("transfer", "Pause \(job.logName)")
        job.state = .paused
        job.task?.cancel()
        job.resetSpeed()
        schedule()
    }

    func resume(_ job: TransferJob) {
        guard job.state == .paused || { if case .failed = job.state { return true }; return false }() else { return }
        flog.info("transfer", "Resume \(job.logName)")
        job.state = .queued
        job.pausedByGlobal = false
        schedule()
    }

    func cancel(_ job: TransferJob) {
        guard !job.state.isFinished else { return }
        flog.info("transfer", "Cancel \(job.logName)")
        job.task?.cancel()
        job.state = .cancelled
        job.finishedAt = Date()
        notifyFinished(job)
        schedule()
    }

    private func notifyFinished(_ job: TransferJob) {
        let f = job.onFinish
        // Failed jobs can be retried, so keep the callback until they finish for good.
        if job.state == .completed || job.state == .cancelled { job.onFinish = nil }
        f?(job)
        onJobFinished?(job)
    }

    func remove(_ job: TransferJob) {
        if !job.state.isFinished { cancel(job) }
        jobs.removeAll { $0.id == job.id }
    }

    func clearFinished() {
        flog.info("transfer", "Clear finished transfers")
        jobs.removeAll { $0.state.isFinished }
    }

    func setPaused(_ paused: Bool) {
        flog.info("transfer", paused ? "Pause ALL transfers" : "Resume all transfers")
        isPaused = paused
        if paused {
            for j in jobs where j.state.isActive {
                j.pausedByGlobal = true
                j.state = .paused
                j.task?.cancel()
                j.resetSpeed()
            }
        } else {
            for j in jobs where j.state == .paused && j.pausedByGlobal {
                j.pausedByGlobal = false
                j.state = .queued
            }
            schedule()
        }
    }

    // MARK: - Worker

    private func start(_ job: TransferJob) {
        job.state = job.files == nil ? .preparing : .running
        job.resetSpeed()
        let pool = self.pool
        let server = job.server
        let direction = job.direction
        let roots = job.roots
        let prepared = job.files
        let startIndex = job.fileIndex
        let startOffset = job.fileOffset

        let previous = job.task
        job.task = Task { [weak self] in
            // A paused run may still be winding down; never let two runs touch the same file.
            await previous?.value
            do {
                let conn = try await pool.connection(for: server, purpose: .transfer)
                let files: [TransferFile]
                if let prepared {
                    files = prepared
                } else {
                    files = try await Self.prepare(direction: direction, roots: roots, conn: conn)
                    guard !Task.isCancelled else { return }
                    job.files = files
                    job.totalBytes = files.reduce(0) { $0 + $1.size }
                }
                guard !Task.isCancelled else { return }
                job.state = .running

                try await Self.transfer(files: files, from: startIndex, offset: startOffset,
                                        direction: direction, conn: conn, job: job)
                guard !Task.isCancelled else { return }
                job.state = .completed
                job.finishedAt = Date()
                job.speed = 0
            } catch {
                if Task.isCancelled || error is CancellationError { return }
                job.state = .failed(error.localizedDescription)
                job.finishedAt = Date()
            }
            self?.notifyFinished(job)
            self?.schedule()
        }
    }

    /// Expands folders into a flat list of files (and folders to create).
    nonisolated private static func prepare(direction: TransferJob.Direction, roots: [TransferRoot],
                                            conn: any RemoteFileSystem) async throws -> [TransferFile] {
        var out: [TransferFile] = []
        for r in roots {
            if !r.isDirectory {
                var size = r.size
                if direction == .upload,
                   let s = (try? FileManager.default.attributesOfItem(atPath: r.source))?[.size] as? NSNumber {
                    size = s.int64Value
                }
                out.append(TransferFile(source: r.source, destination: r.destination, size: size, isDirectory: false, mtime: r.mtime))
                continue
            }
            switch direction {
            case .download:
                try await walkRemote(conn, r.source, r.destination, &out)
            case .upload:
                walkLocal(r.source, r.destination, &out, root: FileSafety.realPath(r.source))
            }
        }
        return out
    }

    nonisolated private static func walkRemote(_ conn: any RemoteFileSystem, _ src: String, _ dst: String,
                                               _ out: inout [TransferFile]) async throws {
        try Task.checkCancellation()
        out.append(TransferFile(source: src, destination: dst, size: 0, isDirectory: true))
        let entries = try await conn.listDirectory(src)
        let links = entries.filter { $0.attrs.isSymlink }
        let linkAttrs = try await conn.statMany(links.map { SFTPConnection.join(src, $0.filename) })
        var linkMap: [String: SFTPAttributes] = [:]
        for (l, a) in zip(links, linkAttrs) { if let a { linkMap[l.filename] = a } }

        for e in entries.sorted(by: { $0.filename < $1.filename }) {
            let s = SFTPConnection.join(src, e.filename)
            let d = (dst as NSString).appendingPathComponent(e.filename)
            let a = e.attrs.isSymlink ? linkMap[e.filename] : e.attrs
            guard let a else { continue } // dangling symlink
            if a.isDirectory {
                if e.attrs.isSymlink { continue } // don't follow directory links (avoids loops)
                try await walkRemote(conn, s, d, &out)
            } else {
                out.append(TransferFile(source: s, destination: d, size: Int64(a.size ?? 0), isDirectory: false, mtime: a.modified))
            }
        }
    }

    nonisolated private static func walkLocal(_ src: String, _ dst: String, _ out: inout [TransferFile], root: String) {
        out.append(TransferFile(source: src, destination: dst, size: 0, isDirectory: true))
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: src) else { return }
        for name in names.sorted() where name != ".DS_Store" {
            let s = (src as NSString).appendingPathComponent(name)
            let d = SFTPConnection.join(dst, name)
            guard let item = FileItem.local(at: s, name: name) else { continue }
            // A link inside the folder pointing elsewhere (e.g. to ~/.ssh/id_ed25519) is not uploaded.
            if item.isSymlink && !FileSafety.realPath(s).hasPrefix(root + "/") { continue }
            if item.isDirectory {
                if item.isSymlink { continue }
                walkLocal(s, d, &out, root: root)
            } else {
                out.append(TransferFile(source: s, destination: d, size: item.size, isDirectory: false, mtime: item.modified))
            }
        }
    }

    nonisolated private static func transfer(files: [TransferFile], from startIndex: Int, offset startOffset: Int64,
                                             direction: TransferJob.Direction, conn: any RemoteFileSystem,
                                             job: TransferJob) async throws {
        let preserveDates = UserDefaults.standard.object(forKey: "preserveDates") as? Bool ?? true
        let markDownloads = UserDefaults.standard.object(forKey: "markDownloads") as? Bool ?? true
        let server = await MainActor.run { job.server }
        for i in startIndex..<files.count {
            try Task.checkCancellation()
            let f = files[i]
            let name = SFTPConnection.lastComponent(f.source)
            await MainActor.run { job.currentName = name }
            let offset = UInt64(i == startIndex ? max(0, startOffset) : 0)

            if f.isDirectory {
                switch direction {
                case .download:
                    try FileManager.default.createDirectory(atPath: f.destination, withIntermediateDirectories: true)
                case .upload:
                    try await conn.mkdirs(f.destination)
                }
            } else {
                var lastUI = Date.distantPast
                let report: (UInt64) -> Void = { done in
                    let now = Date()
                    guard now.timeIntervalSince(lastUI) >= 0.1 else { return }
                    lastUI = now
                    let d = Int64(done)
                    Task { @MainActor in job.updateProgress(fileIndex: i, offset: d) }
                }
                switch direction {
                case .download:
                    let url = URL(fileURLWithPath: f.destination)
                    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try await conn.get(remote: f.source, to: url, offset: offset, progress: report)
                    if markDownloads { FileSafety.markDownloaded(url, server: server, remotePath: f.source) }
                    if preserveDates, let m = f.mtime {
                        try? FileManager.default.setAttributes([.modificationDate: m], ofItemAtPath: f.destination)
                    }
                case .upload:
                    do {
                        try await conn.put(from: URL(fileURLWithPath: f.source), to: f.destination,
                                              offset: offset, progress: report)
                    } catch let e as SFTPError where e.isNoSuchFile {
                        // The destination folder doesn't exist yet: create it and try once more.
                        try await conn.mkdirs(SFTPConnection.parent(of: f.destination))
                        try await conn.put(from: URL(fileURLWithPath: f.source), to: f.destination,
                                              offset: offset, progress: report)
                    }
                    if preserveDates,
                       let m = (try? FileManager.default.attributesOfItem(atPath: f.source))?[.modificationDate] as? Date {
                        // Some servers refuse to set times; that's not worth failing the transfer over.
                        try? await conn.setModificationTime(f.destination, m)
                    }
                }
            }
            try Task.checkCancellation()
            await MainActor.run { job.finishFile(i) }
        }
    }
}
