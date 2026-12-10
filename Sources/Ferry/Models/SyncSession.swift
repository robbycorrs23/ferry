import Foundation
import FerryCore
import Observation

/// State for one "Sync Folders" sheet: scans both pane folders, plans, previews.
@Observable @MainActor
final class SyncSession: Identifiable {
    enum Phase: Equatable {
        case idle
        case scanning(left: Int, right: Int)
        case ready
        case failed(String)
    }

    let id = UUID()
    let left: PaneLocation
    let right: PaneLocation
    let leftRoot: String
    let rightRoot: String

    var options: SyncOptions { didSet { saveOptions(); replan() } }
    var excludes: String { didSet { UserDefaults.standard.set(excludes, forKey: "syncExcludes") } }
    private(set) var phase: Phase = .idle
    private(set) var actions: [SyncAction] = []
    var enabled = Set<String>()
    /// Set when the exclusion list changed after scanning.
    private(set) var scannedExcludes = ""

    @ObservationIgnored private var leftTree: SyncTree?
    @ObservationIgnored private var rightTree: SyncTree?
    @ObservationIgnored private var scanTask: Task<Void, Never>?

    init(left: PaneModel, right: PaneModel) {
        self.left = left.location
        self.right = right.location
        self.leftRoot = left.path
        self.rightRoot = right.path
        var o = SyncOptions()
        let d = UserDefaults.standard
        if let dir = d.string(forKey: "syncDirection").flatMap(SyncDirection.init(rawValue:)) { o.direction = dir }
        o.compareDates = d.object(forKey: "compareDates") as? Bool ?? true
        // S3 dates are upload times, not the file's own date, so sizes are the only fair comparison.
        if left.location.server?.isS3 == true || right.location.server?.isS3 == true { o.compareDates = false }
        o.onlyNewer = d.object(forKey: "syncOnlyNewer") as? Bool ?? true
        o.deleteExtras = false   // never remembered: deleting must be a deliberate choice each time
        options = o
        excludes = d.string(forKey: "syncExcludes") ?? ".DS_Store, .git"
    }

    private func saveOptions() {
        let d = UserDefaults.standard
        d.set(options.direction.rawValue, forKey: "syncDirection")
        if left.server?.isS3 != true && right.server?.isS3 != true { d.set(options.compareDates, forKey: "compareDates") }
        d.set(options.onlyNewer, forKey: "syncOnlyNewer")
    }

    /// Which pairs of locations sync can handle.
    var unsupportedReason: String? {
        switch (left, right) {
        case (.local, .remote), (.remote, .local): return nil
        case (.local, .local): return "Sync needs a server in one pane. Open a server on one side and your Mac on the other."
        case (.remote, .remote): return "Sync between two servers isn't supported yet. Open your Mac in one pane."
        }
    }

    var needsRescan: Bool { phase == .ready && excludes != scannedExcludes }

    func scan(using pool: ConnectionPool) {
        scanTask?.cancel()
        guard unsupportedReason == nil else { phase = .failed(unsupportedReason!); return }
        let patterns = TreeScanner.parsePatterns(excludes)
        scannedExcludes = excludes
        phase = .scanning(left: 0, right: 0)
        actions = []
        let left = self.left, right = self.right, lr = leftRoot, rr = rightRoot
        scanTask = Task {
            do {
                async let l = Self.scanSide(left, lr, patterns, pool) { n in
                    Task { @MainActor in if case let .scanning(_, r) = self.phase { self.phase = .scanning(left: n, right: r) } }
                }
                async let r = Self.scanSide(right, rr, patterns, pool) { n in
                    Task { @MainActor in if case let .scanning(l, _) = self.phase { self.phase = .scanning(left: l, right: n) } }
                }
                let (lt, rt) = try await (l, r)
                guard !Task.isCancelled else { return }
                leftTree = lt
                rightTree = rt
                phase = .ready
                replan()
                flog.info("sync", "Scan done: \(plural(actions.count, "change")) found")
            } catch {
                if Task.isCancelled { return }
                flog.error("sync", "Scan failed: \(error.localizedDescription)")
                phase = .failed(error.localizedDescription)
            }
        }
    }

    func cancelScan() { scanTask?.cancel() }

    private static func scanSide(_ loc: PaneLocation, _ root: String, _ patterns: [String], _ pool: ConnectionPool,
                                 progress: @escaping @Sendable (Int) -> Void) async throws -> SyncTree {
        switch loc {
        case .local:
            return try await Task.detached { try TreeScanner.scanLocal(root, exclude: patterns, progress: progress) }.value
        case let .remote(server):
            let conn = try await pool.connection(for: server, purpose: .transfer)
            return try await TreeScanner.scanRemote(conn, root, exclude: patterns, progress: progress)
        }
    }

    private func replan() {
        guard let leftTree, let rightTree else { return }
        var o = options
        if o.direction == .both { o.deleteExtras = false }
        actions = SyncPlanner.plan(left: leftTree, right: rightTree, options: o)
        enabled = Set(actions.filter(\.enabledByDefault).map(\.id))
    }

    var chosen: [SyncAction] { actions.filter { enabled.contains($0.id) } }

    struct Summary {
        var toRight = 0, toLeft = 0, deletes = 0, bytesRight: Int64 = 0, bytesLeft: Int64 = 0
    }

    var summary: Summary {
        var s = Summary()
        for a in chosen {
            switch a.kind {
            case .copyToRight: if !a.isDirectory { s.toRight += 1; s.bytesRight += a.size }
            case .copyToLeft: if !a.isDirectory { s.toLeft += 1; s.bytesLeft += a.size }
            case .deleteLeft, .deleteRight: s.deletes += 1
            }
        }
        return s
    }

    func absolute(_ rel: String, onLeft: Bool) -> String {
        SFTPConnection.join(onLeft ? leftRoot : rightRoot, rel)
    }
}
