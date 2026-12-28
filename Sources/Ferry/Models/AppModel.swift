import AppKit
import FerryCore
import Observation
import UniformTypeIdentifiers

struct Toast: Identifiable, Equatable {
    let id = UUID()
    let message: String
    let systemImage: String
    let isError: Bool
}

@Observable @MainActor
final class AppModel {
    static let shared = AppModel()

    let servers = ServerStore()
    let pool = ConnectionPool()
    let transfers: TransferManager
    @ObservationIgnored private(set) var edits: EditManager!
    let left = PaneModel(side: .left)
    let right = PaneModel(side: .right)

    var activeSide: PaneSide = .left
    var showTransfers = UserDefaults.standard.object(forKey: "showTransfers") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showTransfers, forKey: "showTransfers") }
    }
    var toasts: [Toast] = []

    /// Compare mode tags each file with how it differs from the other pane.
    var compareMode = false {
        didSet { if compareMode != oldValue { flog.info("compare", compareMode ? "Compare on: \(left.logName) vs \(right.logName)" : "Compare off") } }
    }
    var syncSession: SyncSession?
    var searchSession: SearchSession?

    // Sheets
    var editingServer: Server?
    var showingAddServer = false
    var showingBulkAdd = false

    private init() {
        transfers = TransferManager(pool: pool)
        edits = EditManager(pool: pool, app: self)
        left.app = self
        right.app = self
        transfers.onJobFinished = { [weak self] job in self?.jobFinished(job) }
        if ProcessInfo.processInfo.environment["FERRY_SELFTEST"] == nil {
            left.restoreState()
            right.restoreState()
        } else {
            left.showLocal()
            right.showLocal()
        }
        badgeTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateDockBadge() }
        }
    }

    @ObservationIgnored private var badgeTimer: Timer?
    @ObservationIgnored private var lastBadge: String?

    private func updateDockBadge() {
        let n = transfers.jobs.filter { $0.state == .running || $0.state == .preparing || $0.state == .queued }.count
        let label: String? = n > 0 ? String(n) : nil
        if label != lastBadge {
            NSApp.dockTile.badgeLabel = label
            lastBadge = label
        }
    }

    var activePane: PaneModel { activeSide == .left ? left : right }
    var otherPane: PaneModel { activeSide == .left ? right : left }
    func pane(_ side: PaneSide) -> PaneModel { side == .left ? left : right }
    func other(_ side: PaneSide) -> PaneModel { side == .left ? right : left }

    // MARK: Connecting

    /// Opens a server in the active pane. If the active pane is already remote and
    /// the other pane is local, the server opens in the remote one, which keeps the
    /// familiar "local on one side, server on the other" layout.
    func open(_ server: Server, in side: PaneSide? = nil) {
        flog.info("connect", "Open \(server.name) [\(server.address)] in \((side ?? activeSide).rawValue) pane")
        pane(side ?? activeSide).connect(server)
        activeSide = side ?? activeSide
    }

    func quickConnect(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if let existing = servers.all.first(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            open(existing); return true
        }
        if let (settings, path) = S3Settings.parseURL(trimmed) {
            // s3://bucket uses the default AWS profile; save it with Edit to use other keys.
            var s = Server.s3(name: "s3://\(settings.bucket!)", settings: settings, initialPath: path, source: .quick)
            s.id = "quick:s3://\(settings.bucket!)"
            open(s)
            return true
        }
        guard let t = SSHTarget.parse(trimmed) else {
            flog.warn("connect", "Quick connect: couldn't understand \"\(trimmed)\"")
            return false
        }
        let s = Server(id: "quick:\(t.displayString)", name: t.displayString, target: t,
                       initialPath: nil, group: nil, source: .quick)
        open(s)
        return true
    }

    func disconnect(_ server: Server) {
        flog.info("connect", "Disconnect \(server.name)")
        pool.disconnect(server)
        for p in [left, right] where p.location.server?.id == server.id { p.showLocal() }
    }

    // MARK: Transfers

    /// Copies the active pane's selection into the other pane's folder.
    func copySelectionToOtherPane() {
        let src = activePane
        let items = src.selectedItems
        guard !items.isEmpty else {
            flog.info("transfer", "Copy to other pane: nothing selected in \(src.logName)")
            NSSound.beep(); return
        }
        flog.info("transfer", "Copy \(plural(items.count, "item")) from \(src.logName) to \(otherPane.logName)")
        transfer(items, from: src.location, to: otherPane)
    }

    func transfer(_ items: [FileItem], from srcLoc: PaneLocation, to dst: PaneModel) {
        let dstDir = dst.path
        flog.info("transfer", "Transfer \(plural(items.count, "item")) from \(srcLoc.logName) to \(dst.logName)")
        switch (srcLoc, dst.location) {
        case let (.local, .remote(server)):
            enqueue(.upload, server: server, items: items, dstDir: dstDir, existing: dst.items)
        case let (.remote(server), .local):
            enqueue(.download, server: server, items: items, dstDir: dstDir, existing: dst.items)
        case (.local, .local):
            copyLocally(items, to: dstDir, existing: dst.items)
            dst.reload()
        case let (.remote(a), .remote(b)):
            if a.id == b.id {
                flog.warn("transfer", "Not copied: both panes show \(a.name)")
                toast("Both panes show \(a.name); open your Mac in one pane to transfer.", systemImage: "info.circle")
            } else {
                relay(items, from: a, to: b, dstDir: dstDir, existing: dst.items)
            }
        }
    }

    static let scratchRoot = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/Ferry/Transfers", isDirectory: true)

    private static func makeScratchDir() -> String {
        let dir = scratchRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.path
    }

    /// Server-to-server copy: download into a scratch folder on this Mac, then upload.
    private func relay(_ items: [FileItem], from a: Server, to b: Server, dstDir: String, existing: [FileItem]) {
        guard let list = resolveConflicts(items, existing: existing) else { return }
        let scratch = Self.makeScratchDir()
        guard let down = enqueue(.download, server: a, items: list, dstDir: scratch, existing: [], askConflicts: false) else { return }
        down.note = "Step 1 of 2: \(a.name) → this Mac → \(b.name)"
        down.onFinish = { [weak self] job in
            guard let self else { return }
            if job.state == .cancelled { try? FileManager.default.removeItem(atPath: scratch); return }
            guard job.state == .completed else { return }
            let local = list.compactMap { FileItem.local(at: (scratch as NSString).appendingPathComponent($0.name), name: $0.name) }
            guard let up = self.enqueue(.upload, server: b, items: local, dstDir: dstDir, existing: [], askConflicts: false) else { return }
            up.note = "Step 2 of 2: from \(a.name)"
            up.onFinish = { j in
                if j.state == .completed || j.state == .cancelled { try? FileManager.default.removeItem(atPath: scratch) }
            }
        }
    }

    /// Downloads a remote item into a scratch folder (used when dragging from a server to Finder).
    func downloadForDrag(server: Server, item: FileItem, completion: @escaping (URL?, Error?) -> Void) {
        flog.info("drag", "Dropped \(item.path) from \(server.name) outside Ferry (Finder/Desktop); downloading it")
        let scratch = Self.makeScratchDir()
        guard let job = enqueue(.download, server: server, items: [item], dstDir: scratch, existing: [], askConflicts: false) else {
            flog.error("drag", "Couldn't start the download for \(item.name)")
            completion(nil, CocoaError(.userCancelled)); return
        }
        job.note = "Dragged to Finder"
        var called = false
        job.onFinish = { j in
            guard !called else { return }
            switch j.state {
            case .completed:
                called = true
                flog.info("drag", "Handed \(item.name) to the app it was dropped on")
                completion(URL(fileURLWithPath: (scratch as NSString).appendingPathComponent(item.name)), nil)
            case let .failed(msg):
                called = true
                flog.error("drag", "Drag-out of \(item.name) failed: \(msg)")
                completion(nil, NSError(domain: "Ferry", code: 1, userInfo: [NSLocalizedDescriptionKey: msg]))
            case .cancelled:
                called = true
                completion(nil, CocoaError(.userCancelled))
            default: break
            }
        }
        // A file promise must be fulfilled even while transfers are globally paused.
        if job.state == .paused { transfers.resume(job) }
    }

    /// Clears scratch folders left over from earlier sessions.
    static func cleanScratch() {
        try? FileManager.default.removeItem(at: scratchRoot)
    }

    /// Server files copied to this Mac for editing or previewing (which can include things like
    /// wp-config.php) are deleted at launch and quit, and kept in a private folder meanwhile.
    static func wipeLocalCopies() {
        let fm = FileManager.default
        try? fm.removeItem(at: EditManager.cacheRoot)
        try? fm.removeItem(at: QuickLookController.cacheRoot)
        let base = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/Ferry", isDirectory: true)
        try? fm.createDirectory(at: base, withIntermediateDirectories: true)
        chmod(base.path, 0o700)
    }

    enum ConflictChoice { case replace, skip, cancel }

    private func askConflicts(_ names: [String]) -> ConflictChoice {
        guard !names.isEmpty else { return .replace }
        let summary = "\(plural(names.count, "name")) already exist (\(names.prefix(5).joined(separator: ", "))\(names.count > 5 ? " …" : ""))"
        // Finder is still the active app right after a drop from it.
        NSApp.activate(ignoringOtherApps: true)
        for _ in 0..<3 {
            let a = NSAlert()
            a.messageText = names.count == 1 ? "“\(names[0])” already exists here." : "\(names.count) items already exist here."
            a.informativeText = (names.count > 1 ? names.prefix(6).joined(separator: ", ") + (names.count > 6 ? "…" : "") + "\n\n" : "")
                + "Replacing a folder merges into it and overwrites files with the same name."
            a.addButton(withTitle: "Replace")
            a.addButton(withTitle: "Skip Existing")
            a.addButton(withTitle: "Cancel")
            let opened = Date()
            let response = a.runModal()
            let elapsed = Date().timeIntervalSince(opened)
            let choice: ConflictChoice?
            switch response {
            case .alertFirstButtonReturn: choice = .replace
            case .alertSecondButtonReturn: choice = .skip
            // Nobody cancels this fast: macOS closed the alert, so it isn't an answer.
            case .alertThirdButtonReturn where elapsed >= 0.15: choice = .cancel
            default: choice = nil
            }
            if let choice {
                flog.info("transfer", "\(summary); chose \(choice)")
                return choice
            }
            flog.warn("transfer", "\(summary); the prompt closed by itself after \(Int(elapsed * 1000)) ms (response \(response.rawValue))")
        }
        toast("Nothing was copied: macOS kept closing the Replace/Skip prompt. Try again, or select the files and press ⇧⌘C.",
              systemImage: "exclamationmark.triangle.fill", isError: true)
        return .cancel
    }

    /// Returns the items to transfer after asking about name clashes, or nil if cancelled.
    private func resolveConflicts(_ items: [FileItem], existing: [FileItem]) -> [FileItem]? {
        let existingNames = Set(existing.map(\.name))
        var list = items
        let conflicts = list.map(\.name).filter { existingNames.contains($0) }
        switch conflictOverride ?? askConflicts(conflicts) {
        case .cancel:
            flog.info("transfer", "Cancelled at the name-clash prompt")
            return nil
        case .skip: list.removeAll { existingNames.contains($0.name) }
        case .replace: break
        }
        if list.isEmpty {
            flog.info("transfer", "Nothing to copy: all \(plural(items.count, "item")) already exist there and were skipped")
            toast("Nothing copied: \(items.count == 1 ? "it already exists" : "they all already exist") there.", systemImage: "info.circle")
            return nil
        }
        return list
    }

    /// Set by the self-test to answer conflict prompts without a dialog.
    @ObservationIgnored var conflictOverride: ConflictChoice?

    @discardableResult
    private func enqueue(_ dir: TransferJob.Direction, server: Server, items: [FileItem], dstDir: String,
                         existing: [FileItem], askConflicts ask: Bool = true) -> TransferJob? {
        var list = items
        if ask {
            guard let l = resolveConflicts(items, existing: existing) else { return nil }
            list = l
        }
        guard !list.isEmpty else {
            flog.info("transfer", "Nothing to \(dir == .upload ? "upload" : "download")")
            return nil
        }

        let roots = list.map { item -> TransferRoot in
            let dest = dir == .upload ? SFTPConnection.join(dstDir, item.name)
                                      : (dstDir as NSString).appendingPathComponent(item.name)
            return TransferRoot(source: item.path, destination: dest, isDirectory: item.isDirectory, size: item.size, mtime: item.modified)
        }
        let job = TransferJob(direction: dir, server: server, roots: roots, destinationDir: dstDir)
        transfers.enqueue(job)
        if !showTransfers { showTransfers = true }
        if transfers.isPaused && ask {
            // A paused queue looks exactly like "nothing happened" unless we say so.
            toast("Transfers are paused. Press ⇧⌘P to resume.", systemImage: "pause.circle.fill", isError: true)
        }
        return job
    }

    private func copyLocally(_ items: [FileItem], to dir: String, existing: [FileItem]) {
        let existingNames = Set(existing.map(\.name))
        var list = items.filter { SFTPConnection.parent(of: $0.path) != dir }
        let conflicts = list.map(\.name).filter { existingNames.contains($0) }
        switch conflictOverride ?? askConflicts(conflicts) {
        case .cancel: return
        case .skip: list.removeAll { existingNames.contains($0.name) }
        case .replace: break
        }
        if list.isEmpty {
            flog.info("transfer", "Local copy: nothing to copy")
            if !items.isEmpty { toast("Nothing copied: already there.", systemImage: "info.circle") }
            return
        }
        for i in list {
            let dst = (dir as NSString).appendingPathComponent(i.name)
            do {
                if FileManager.default.fileExists(atPath: dst) {
                    try FileManager.default.trashItem(at: URL(fileURLWithPath: dst), resultingItemURL: nil)
                    flog.info("transfer", "Moved existing \(dst) to the Trash before replacing it")
                }
                try FileManager.default.copyItem(atPath: i.path, toPath: dst)
                flog.info("transfer", "Copied \(i.path) → \(dst) on this Mac")
            } catch { showError("Couldn't copy \(i.name)", error) }
        }
    }

    private func jobFinished(_ job: TransferJob) {
        switch job.direction {
        case .upload: refreshPanes(server: job.server, dir: job.destinationDir)
        case .download:
            for p in [left, right] where p.location.isLocal && p.path == job.destinationDir { p.reload() }
        }
        if case let .failed(msg) = job.state {
            toast("\(job.title): \(msg)", systemImage: "exclamationmark.triangle.fill", isError: true)
        } else if job.state == .completed && !NSApp.isActive {
            NSApp.requestUserAttention(.informationalRequest)
        }
    }

    func refreshPanes(server: Server, dir: String) {
        for p in [left, right] where p.location.server?.id == server.id && p.path == dir { p.reload() }
    }

    // MARK: Search

    func beginSearch(in side: PaneSide? = nil) {
        flog.info("search", "Open Find in \(pane(side ?? activeSide).logName)")
        let p = pane(side ?? activeSide)
        guard !p.isConnecting, p.error == nil else { NSSound.beep(); return }
        searchSession = SearchSession(pane: p)
    }

    /// Shows a search result in its pane: opens the containing folder and selects it.
    func reveal(_ hit: SearchHit, from s: SearchSession) {
        let p = pane(s.side)
        activeSide = s.side
        let parent = SFTPConnection.parent(of: hit.path)
        if p.location.sameLocation(s.location) {
            p.navigate(to: parent)
        } else if let server = s.location.server {
            p.connect(server, path: parent)
        } else {
            p.showLocal(path: parent)
        }
        p.pendingSelection = hit.path
    }

    func item(for hit: SearchHit) -> FileItem {
        FileItem(name: hit.name, path: hit.path, isDirectory: hit.isDirectory, isSymlink: false,
                 size: hit.size ?? 0, modified: hit.mtime, permissions: nil, owner: nil)
    }

    // MARK: Compare & sync

    /// Status of every item in `side` compared with the other pane's current folder.
    func compareStatuses(for side: PaneSide) -> [String: CompareStatus] {
        guard compareMode else { return [:] }
        let here = pane(side), there = other(side)
        guard !there.isConnecting, there.error == nil else { return [:] }
        // S3 dates are upload times, so compare S3 by size only.
        let compareDates = (UserDefaults.standard.object(forKey: "compareDates") as? Bool ?? true)
            && here.location.server?.isS3 != true && there.location.server?.isS3 != true
        var others: [String: SyncEntry] = [:]
        for i in there.items { others[i.name] = i.syncEntry }
        var out: [String: CompareStatus] = [:]
        for i in here.items {
            out[i.id] = SyncPlanner.status(i.syncEntry, others[i.name], compareDates: compareDates)
        }
        return out
    }

    /// Selects the items that are missing from, newer than, or different from the other pane.
    func selectChanges(in side: PaneSide) {
        let st = compareStatuses(for: side)
        let p = pane(side)
        p.selection = Set(p.displayed.filter { [.onlyHere, .newer, .differs].contains(st[$0.id] ?? .same) }.map(\.id))
        activeSide = side
    }

    func beginSync() {
        flog.info("sync", "Sync: \(left.logName) ↔ \(right.logName)")
        let s = SyncSession(left: left, right: right)
        syncSession = s
        s.scan(using: pool)
    }

    func runSync(_ s: SyncSession) {
        let chosen = s.chosen
        flog.info("sync", "Run sync with \(plural(chosen.count, "action")) (\(s.options))")
        guard !chosen.isEmpty else { return }
        let server: Server
        let leftIsLocal: Bool
        switch (s.left, s.right) {
        case let (.local, .remote(srv)): server = srv; leftIsLocal = true
        case let (.remote(srv), .local): server = srv; leftIsLocal = false
        default: return
        }

        func files(_ kind: SyncAction.Kind, fromLeft: Bool) -> [TransferFile] {
            chosen.filter { $0.kind == kind }.map { a in
                TransferFile(source: s.absolute(a.path, onLeft: fromLeft), destination: s.absolute(a.path, onLeft: !fromLeft),
                             size: a.size, isDirectory: a.isDirectory,
                             mtime: a.mtime.map { Date(timeIntervalSince1970: TimeInterval($0)) })
            }
        }
        let name = SFTPConnection.lastComponent(s.leftRoot)
        var jobs: [TransferJob] = []
        let toRight = files(.copyToRight, fromLeft: true)
        if !toRight.isEmpty {
            let j = TransferJob(direction: leftIsLocal ? .upload : .download, server: server, files: toRight,
                                title: "Sync \(name)", destinationDir: s.rightRoot)
            j.note = "Sync → \(s.right.title)"
            jobs.append(j)
        }
        let toLeft = files(.copyToLeft, fromLeft: false)
        if !toLeft.isEmpty {
            let j = TransferJob(direction: leftIsLocal ? .download : .upload, server: server, files: toLeft,
                                title: "Sync \(SFTPConnection.lastComponent(s.rightRoot))", destinationDir: s.leftRoot)
            j.note = "Sync → \(s.left.title)"
            jobs.append(j)
        }
        let deletes = chosen.filter { $0.kind == .deleteLeft || $0.kind == .deleteRight }

        var remaining = jobs.count
        let finishAll = { [weak self] in
            guard let self else { return }
            let allOK = jobs.allSatisfy { $0.state == .completed }
            if !deletes.isEmpty {
                if allOK { self.performSyncDeletes(deletes, session: s, server: server, leftIsLocal: leftIsLocal) }
                else { self.toast("Sync had errors, so nothing was deleted.", systemImage: "exclamationmark.triangle.fill", isError: true) }
            } else if allOK {
                self.toast("Sync complete", systemImage: "checkmark.circle.fill")
            }
            self.left.reload()
            self.right.reload()
        }
        for j in jobs {
            j.onFinish = { job in
                guard job.state.isFinished else { return }
                // A failed job may be retried; only count it once it's done for good.
                if job.state.isFailed { return }
                remaining -= 1
                if remaining == 0 { finishAll() }
            }
            transfers.enqueue(j)
        }
        if jobs.isEmpty { finishAll() }
        if !showTransfers && !jobs.isEmpty { showTransfers = true }
    }

    private func performSyncDeletes(_ deletes: [SyncAction], session s: SyncSession, server: Server, leftIsLocal: Bool) {
        Task {
            var failed: [String] = []
            for d in deletes {
                let onLeft = d.kind == .deleteLeft
                let path = s.absolute(d.path, onLeft: onLeft)
                let isLocal = onLeft == leftIsLocal
                do {
                    if isLocal {
                        try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
                    } else {
                        let conn = try await pool.connection(for: server, purpose: .browse)
                        if d.isDirectory { try await conn.removeRecursive(path) } else { try await conn.remove(path) }
                    }
                } catch { failed.append(d.path) }
            }
            if failed.isEmpty {
                toast("Sync complete, removed \(deletes.count) item\(deletes.count == 1 ? "" : "s")", systemImage: "checkmark.circle.fill")
            } else {
                toast("Sync done, but \(failed.count) item\(failed.count == 1 ? "" : "s") couldn't be deleted", systemImage: "exclamationmark.triangle.fill", isError: true)
            }
            left.reload()
            right.reload()
        }
    }

    // MARK: Drag and drop

    func handleDrop(_ providers: [NSItemProvider], on dst: PaneModel) -> Bool {
        // Record exactly what arrived: when a drop "does nothing", the offered types usually explain why.
        let typeSets = providers.map { $0.registeredTypeIdentifiers.joined(separator: ", ") }
        let uniqueTypes = Array(Set(typeSets)).sorted().prefix(4).map { "[\($0)]" }.joined(separator: " ")
        flog.info("drop", "Drop on \(dst.logName): \(plural(providers.count, "item")); types: \(uniqueTypes)")

        let rowProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.ferryRows.identifier) }
        if !rowProviders.isEmpty {
            // Each dragged row arrives as its own provider; gather them into one transfer.
            let group = DispatchGroup()
            let lock = NSLock()
            var payloads: [RowDragPayload] = []
            var problems: [String] = []
            for p in rowProviders {
                group.enter()
                _ = p.loadDataRepresentation(for: .ferryRows) { data, error in
                    do {
                        guard let data else { throw error ?? CocoaError(.fileReadUnknown) }
                        let payload = try JSONDecoder().decode(RowDragPayload.self, from: data)
                        lock.withLock { payloads.append(payload) }
                    } catch {
                        lock.withLock { problems.append(error.localizedDescription) }
                    }
                    group.leave()
                }
            }
            group.notify(queue: .main) {
                for p in problems { flog.error("drop", "Couldn't read a dragged Ferry row: \(p)") }
                guard let first = payloads.first else {
                    self.dropFailed("Couldn't read the dragged items", detail: problems.first)
                    return
                }
                guard let server = first.server else {
                    let paths = payloads.filter { $0.server == nil }.flatMap(\.items).map(\.path)
                    self.dropLocalFiles(paths.map { URL(fileURLWithPath: $0) }, problems: problems, on: dst)
                    return
                }
                var seen = Set<String>()
                let fromOtherServers = payloads.filter { $0.server?.id != server.id }.count
                if fromOtherServers > 0 { flog.warn("drop", "Ignored \(plural(fromOtherServers, "row")) from a different server than \(server.name)") }
                let items = payloads.filter { $0.server?.id == server.id }.flatMap(\.items)
                    .filter { seen.insert($0.path).inserted }
                    .map { FileItem(name: $0.name, path: $0.path, isDirectory: $0.isDirectory, isSymlink: false,
                                    size: $0.size, modified: $0.modified, permissions: nil, owner: nil) }
                flog.info("drop", "Rows from \(server.name): \(items.map(\.path).prefix(10).joined(separator: ", "))\(items.count > 10 ? " …" : "")")
                if dst.location.server?.id == server.id && items.allSatisfy({ SFTPConnection.parent(of: $0.path) == dst.path }) {
                    self.dropIgnoredSameFolder(dst)
                    return
                }
                self.afterDrop { self.transfer(items, from: .remote(server), to: dst) }
            }
            return true
        }

        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else {
            flog.warn("drop", "Rejected: nothing in the drop is a file on disk")
            toast("Ferry can only take files from Finder. Save it to a folder first, then drag it in.",
                  systemImage: "exclamationmark.triangle.fill", isError: true)
            return false
        }
        if fileProviders.count < providers.count {
            flog.warn("drop", "\(plural(providers.count - fileProviders.count, "item")) in the drop aren't files on disk and were skipped")
        }
        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [URL] = []
        var problems: [String] = []
        for p in fileProviders {
            group.enter()
            _ = p.loadObject(ofClass: URL.self) { url, error in
                lock.withLock {
                    // A URL with no path would otherwise turn into a nameless "isn't readable".
                    if let url, !url.path.isEmpty { urls.append(url) } else { problems.append(error?.localizedDescription ?? "macOS didn't pass along its location") }
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            for p in problems { flog.error("drop", "Couldn't read a dropped file: \(p)") }
            self.dropLocalFiles(urls, problems: problems, on: dst)
        }
        return true
    }

    private func dropLocalFiles(_ urls: [URL], problems: [String], on dst: PaneModel) {
        var problems = problems
        var items: [FileItem] = []
        for url in urls {
            if let item = FileItem.local(at: url.path, name: url.lastPathComponent) {
                items.append(item)
            } else {
                flog.error("drop", "Dropped file isn't readable: \(url.path) (\(String(cString: strerror(errno))))")
                problems.append("\(url.lastPathComponent) isn't readable")
            }
        }
        flog.info("drop", "Files: \(items.map(\.path).prefix(10).joined(separator: ", "))\(items.count > 10 ? " …" : "")")
        guard !items.isEmpty else {
            if urls.isEmpty {
                dropFailed("Couldn't tell which file was dropped. Select it in Ferry and press ⇧⌘C to copy it to the other pane", detail: nil)
            } else {
                dropFailed("Couldn't read the dropped files", detail: problems.last)
            }
            return
        }
        if !problems.isEmpty {
            toast("\(plural(problems.count, "item")) couldn't be read and were skipped", systemImage: "exclamationmark.triangle.fill", isError: true)
        }
        if dst.location.isLocal && items.allSatisfy({ SFTPConnection.parent(of: $0.path) == dst.path }) {
            dropIgnoredSameFolder(dst)
            return
        }
        afterDrop { self.transfer(items, from: .local, to: dst) }
    }

    /// Runs `work` once macOS has finished with the drag. A transfer may ask about name clashes, and an alert
    /// opened while the drop is still being wrapped up can be closed again before anyone sees it.
    private func afterDrop(_ work: @escaping @MainActor () -> Void) {
        let t = Timer(timeInterval: 0.15, repeats: false) { _ in MainActor.assumeIsolated(work) }
        RunLoop.main.add(t, forMode: .default) // not .common: that would fire during drag tracking
    }

    private func dropFailed(_ message: String, detail: String?) {
        flog.error("drop", "\(message)\(detail.map { ": \($0)" } ?? "")")
        toast(detail.map { "\(message): \($0)" } ?? message, systemImage: "exclamationmark.triangle.fill", isError: true)
    }

    /// Drops always go into the folder a pane shows (not onto the folder row under the pointer),
    /// so dropping items back into the folder they came from changes nothing. Say so instead of silently ignoring it.
    private func dropIgnoredSameFolder(_ dst: PaneModel) {
        flog.info("drop", "Ignored: items are already in \(dst.logName)")
        toast("Already in “\(SFTPConnection.lastComponent(dst.path))”. Drops go into the folder the pane shows; drop on the other pane to copy.",
              systemImage: "info.circle")
    }

    // MARK: Editor / terminal

    func openInEditor(_ url: URL, fromServer: Bool = false) {
        flog.info("open", "Open \(url.path)\(fromServer ? " (server copy)" : "")")
        if ProcessInfo.processInfo.environment["FERRY_SELFTEST"] != nil { return }
        let path = UserDefaults.standard.string(forKey: "editorPath") ?? EditorChoice.defaultPath
        if path.isEmpty {
            // "Default app" for a .command, .app, script… means running it. Never do that on a double-click.
            if FileSafety.canRunCode(url) {
                let a = NSAlert()
                a.messageText = "“\(url.lastPathComponent)” can run code"
                a.informativeText = fromServer
                    ? "Ferry won't open files like this from a server directly. Choose a text editor in Settings to view it, or download it and inspect it first."
                    : "Opening it would run it. Only do that if you trust where it came from."
                a.alertStyle = .warning
                a.addButton(withTitle: "Show in Finder")
                if !fromServer { a.addButton(withTitle: "Open Anyway") }
                a.addButton(withTitle: "Cancel")
                switch a.runModal() {
                case .alertFirstButtonReturn: NSWorkspace.shared.activateFileViewerSelecting([url])
                case .alertSecondButtonReturn where !fromServer: NSWorkspace.shared.open(url)
                default: break
                }
                return
            }
            NSWorkspace.shared.open(url)
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open([url], withApplicationAt: URL(fileURLWithPath: path), configuration: config) { _, error in
            if let error {
                Task { @MainActor in self.showError("Couldn't open the editor", error) }
            }
        }
    }

    func runInTerminal(_ command: String) {
        flog.info("terminal", "Open Terminal: \(command)")
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("ferry-\(UUID().uuidString.prefix(8)).command")
        let body = "#!/bin/zsh -l\nrm -f \(SSHCommand.shellQuote(script.path))\n\(command)\n"
        do {
            try body.write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            NSWorkspace.shared.open(script)
        } catch { showError("Couldn't open Terminal", error) }
    }

    // MARK: Feedback

    func toast(_ message: String, systemImage: String = "info.circle", isError: Bool = false) {
        if isError { flog.warn("toast", message) } else { flog.info("toast", message) }
        let t = Toast(message: message, systemImage: systemImage, isError: isError)
        toasts.append(t)
        if toasts.count > 4 { toasts.removeFirst() }
        Task {
            try? await Task.sleep(nanoseconds: isError ? 7_000_000_000 : 3_500_000_000)
            toasts.removeAll { $0.id == t.id }
        }
    }

    func showError(_ title: String, _ error: Error) {
        flog.error("error", "\(title): \(error.localizedDescription) [\(String(describing: error))]")
        let a = NSAlert()
        a.messageText = title
        a.informativeText = error.localizedDescription
        a.alertStyle = .warning
        a.runModal()
    }
}

enum EditorChoice {
    static let known: [(name: String, bundleID: String)] = [
        ("Visual Studio Code", "com.microsoft.VSCode"),
        ("Cursor", "com.todesktop.230313mzl4w4u92"),
        ("Windsurf", "com.exafunction.windsurf"),
        ("Zed", "dev.zed.Zed"),
        ("Sublime Text", "com.sublimetext.4"),
        ("BBEdit", "com.barebones.bbedit"),
        ("Nova", "com.panic.Nova"),
        ("PhpStorm", "com.jetbrains.PhpStorm"),
        ("TextEdit", "com.apple.TextEdit"),
    ]

    static var installed: [(name: String, path: String)] {
        known.compactMap { e in
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: e.bundleID).map { (e.name, $0.path) }
        }
    }

    /// First run: VS Code if installed, otherwise the system default app.
    static var defaultPath: String {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.microsoft.VSCode")?.path ?? ""
    }

    static func displayName(for path: String) -> String {
        if path.isEmpty { return "Default app for the file type" }
        return FileManager.default.displayName(atPath: path).replacingOccurrences(of: ".app", with: "")
    }
}
