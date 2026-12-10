import AppKit
import FerryCore
import Observation

enum PaneSide: String { case left, right }

enum PaneLocation: Hashable {
    case local
    case remote(Server)

    var server: Server? { if case let .remote(s) = self { return s }; return nil }
    var isLocal: Bool { self == .local }
    var title: String { server?.name ?? "This Mac" }
    var iconName: String { isLocal ? "laptopcomputer" : server?.isS3 == true ? "cloud" : "server.rack" }

    func sameLocation(_ other: PaneLocation) -> Bool {
        switch (self, other) {
        case (.local, .local): return true
        case let (.remote(a), .remote(b)): return a.id == b.id
        default: return false
        }
    }
}

@Observable @MainActor
final class PaneModel {
    let side: PaneSide
    @ObservationIgnored weak var app: AppModel?

    var location: PaneLocation = .local
    var path: String
    var items: [FileItem] = [] { didSet { recompute() } }
    var selection = Set<String>()
    var sortOrder = [KeyPathComparator(\FileItem.sortName)] { didSet { recompute() } }
    var filter = "" { didSet { recompute() } }
    var showHidden = UserDefaults.standard.bool(forKey: "showHiddenFiles") { didSet { recompute() } }
    private(set) var displayed: [FileItem] = []
    var isLoading = false
    var isConnecting = false
    var error: String?
    /// Selected (and scrolled to) once the next listing loads, e.g. after "Show in pane" from search.
    @ObservationIgnored var pendingSelection: String?
    private(set) var back: [String] = []
    private(set) var forward: [String] = []

    @ObservationIgnored private var loadGeneration = 0
    @ObservationIgnored private var lastPaths: [String: String] = [:]

    init(side: PaneSide) {
        self.side = side
        self.path = FileManager.default.homeDirectoryForCurrentUser.path
        lastPaths = (UserDefaults.standard.dictionary(forKey: "lastPaths.\(side.rawValue)") as? [String: String]) ?? [:]
    }

    private func recompute() {
        var list = items
        if !showHidden { list.removeAll { $0.isHidden } }
        if !filter.isEmpty { list.removeAll { !$0.name.localizedCaseInsensitiveContains(filter) } }
        list.sort(using: sortOrder)
        // Folders always on top.
        displayed = list.filter(\.isDirectory) + list.filter { !$0.isDirectory }
    }

    var selectedItems: [FileItem] { displayed.filter { selection.contains($0.id) } }

    var pathComponents: [(name: String, path: String)] {
        if path == "/" { return [("/", "/")] }
        var out: [(String, String)] = [("/", "/")]
        var acc = ""
        for c in path.split(separator: "/") {
            acc += "/" + c
            out.append((String(c), acc))
        }
        return out
    }

    // MARK: Location

    /// The self-test must not overwrite the user's saved panes.
    private static let persists = ProcessInfo.processInfo.environment["FERRY_SELFTEST"] == nil

    private func rememberPath() {
        guard Self.persists else { return }
        let key = location.server?.id ?? "local"
        lastPaths[key] = path
        UserDefaults.standard.set(lastPaths, forKey: "lastPaths.\(side.rawValue)")
    }

    /// Reopens whatever this pane showed when Ferry last quit.
    func restoreState() {
        if let id = UserDefaults.standard.string(forKey: "paneServer.\(side.rawValue)"),
           let server = app?.servers.server(id: id) {
            connect(server)
        } else {
            showLocal()
        }
    }

    private func saveState() {
        guard Self.persists else { return }
        UserDefaults.standard.set(location.server?.id, forKey: "paneServer.\(side.rawValue)")
    }

    func showLocal(path p: String? = nil) {
        flog.info("nav", "\(side.rawValue) pane: show This Mac\(p.map { " at \($0)" } ?? "")")
        rememberPath()
        location = .local
        saveState()
        back = []; forward = []
        error = nil
        path = p ?? lastPaths["local"] ?? FileManager.default.homeDirectoryForCurrentUser.path
        if !FileManager.default.fileExists(atPath: path) { path = FileManager.default.homeDirectoryForCurrentUser.path }
        reload()
    }

    func connect(_ server: Server, path explicit: String? = nil) {
        guard let app else { return }
        rememberPath()
        location = .remote(server)
        saveState()
        back = []; forward = []
        items = []
        selection = []
        error = nil
        isConnecting = true
        let generation = bump()
        let started = Date()
        flog.info("connect", "\(side.rawValue) pane: connecting to \(location.logName)")
        Task {
            defer { if generation == loadGeneration { isConnecting = false } }
            do {
                let conn = try await app.pool.connection(for: server, purpose: .browse)
                var start = explicit ?? lastPaths[server.id] ?? app.servers.startPath(for: server) ?? "."
                if start.hasPrefix("~") { start = "." + start.dropFirst() }
                let resolved: String
                do { resolved = try await conn.realpath(start) } catch { resolved = try await conn.realpath(".") }
                guard generation == loadGeneration else { return }
                path = resolved
                flog.info("connect", String(format: "Connected to %@ in %.1fs, at %@", server.name, Date().timeIntervalSince(started), resolved))
                app.servers.noteRecent(server)
                isConnecting = false
                reload()
            } catch {
                flog.error("connect", "Couldn't connect to \(server.name) [\(server.address)]: \(error.localizedDescription)")
                guard generation == loadGeneration else { return }
                self.error = Self.friendly(error, server: server)
            }
        }
    }

    private func bump() -> Int { loadGeneration += 1; return loadGeneration }

    // MARK: Navigation

    func navigate(to p: String, record: Bool = true) {
        guard p != path else { reload(); return }
        flog.info("nav", "\(side.rawValue) pane: \(location.logName): \(path) → \(p)")
        if record { back.append(path); forward = [] }
        path = p
        filter = ""
        selection = []
        reload()
    }

    func goBack() {
        guard let p = back.popLast() else { return }
        flog.info("nav", "\(side.rawValue) pane: back to \(p)")
        forward.append(path)
        path = p
        selection = []
        reload()
    }

    func goForward() {
        guard let p = forward.popLast() else { return }
        flog.info("nav", "\(side.rawValue) pane: forward to \(p)")
        back.append(path)
        path = p
        selection = []
        reload()
    }

    func goUp() {
        let parent = SFTPConnection.parent(of: path)
        let current = SFTPConnection.lastComponent(path)
        guard parent != path else { return }
        navigate(to: parent)
        selection = [SFTPConnection.join(parent, current)]
    }

    func goHome() {
        switch location {
        case .local: navigate(to: FileManager.default.homeDirectoryForCurrentUser.path)
        case let .remote(server):
            guard let app else { return }
            Task {
                do {
                    let conn = try await app.pool.connection(for: server, purpose: .browse)
                    navigate(to: try await conn.realpath("."))
                } catch {
                    flog.error("nav", "Couldn't find the home folder on \(server.name): \(error.localizedDescription)")
                }
            }
        }
    }

    func goTo(typed: String) {
        var p = typed.trimmingCharacters(in: .whitespaces)
        guard !p.isEmpty else { return }
        flog.info("nav", "\(side.rawValue) pane: go to \"\(typed)\"")
        if location.isLocal {
            p = (p as NSString).expandingTildeInPath
            if !p.hasPrefix("/") { p = (path as NSString).appendingPathComponent(p) }
            navigate(to: (p as NSString).standardizingPath)
        } else if let server = location.server, let app {
            if p.hasPrefix("~") { p = "." + p.dropFirst() }
            if !p.hasPrefix("/") && !p.hasPrefix(".") { p = SFTPConnection.join(path, p) }
            Task {
                do {
                    let conn = try await app.pool.connection(for: server, purpose: .browse)
                    navigate(to: try await conn.realpath(p))
                } catch { app.showError("Can't go to \(typed)", error) }
            }
        }
    }

    // MARK: Loading

    func reload(retry: Bool = true) {
        let generation = bump()
        let dir = path
        let loc = location
        isLoading = true
        error = nil
        Task {
            do {
                let list: [FileItem]
                switch loc {
                case .local:
                    list = try await Task.detached { try Self.listLocal(dir) }.value
                case let .remote(server):
                    guard let app else { return }
                    let conn = try await app.pool.connection(for: server, purpose: .browse)
                    list = try await Self.listRemote(conn, dir)
                }
                guard generation == loadGeneration else { return }
                if case .remote = loc {
                    flog.info("nav", "Listed \(loc.logName):\(dir) (\(plural(list.count, "item")))")
                }
                let keep = selection
                items = list
                if let want = pendingSelection, list.contains(where: { $0.id == want }) {
                    selection = [want]
                    pendingSelection = nil
                } else {
                    selection = keep.intersection(list.map(\.id))
                }
                isLoading = false
                rememberPath()
            } catch {
                guard generation == loadGeneration else { return }
                // A dropped connection reconnects transparently once.
                if retry, case SFTPError.connectionClosed = error, loc.server != nil {
                    flog.warn("connect", "Connection to \(loc.logName) closed while listing \(dir); reconnecting")
                    reload(retry: false)
                    return
                }
                flog.error("nav", "Couldn't list \(loc.logName):\(dir): \(error.localizedDescription)")
                isLoading = false
                items = []
                self.error = Self.friendly(error, server: loc.server)
            }
        }
    }

    nonisolated static func listLocal(_ dir: String) throws -> [FileItem] {
        let names = try FileManager.default.contentsOfDirectory(atPath: dir)
        return names.compactMap { FileItem.local(at: (dir as NSString).appendingPathComponent($0), name: $0) }
    }

    nonisolated static func listRemote(_ conn: any RemoteFileSystem, _ dir: String) async throws -> [FileItem] {
        let names = try await conn.listDirectory(dir)
        let links = names.filter { $0.attrs.isSymlink }
        let targets = try await conn.statMany(links.map { SFTPConnection.join(dir, $0.filename) })
        var map: [String: SFTPAttributes] = [:]
        for (l, t) in zip(links, targets) { if let t { map[l.filename] = t } }
        return names.map { FileItem.fromRemote($0, dir: dir, linkTarget: map[$0.filename]) }
    }

    static func friendly(_ error: Error, server: Server?) -> String {
        let msg = error.localizedDescription
        if msg.contains("Permission denied (") {
            return "\(msg)\n\nThe server rejected the login. Check the username, or add a key or password for this server."
        }
        if msg.contains("Could not resolve hostname") || msg.contains("Operation timed out") || msg.contains("Timed out") {
            return "\(msg)\n\nCan't reach the server. If it's a Tailscale host, make sure Tailscale is connected."
        }
        if msg.contains("Host key verification failed") {
            return "\(msg)\n\nThe server's identity changed or wasn't confirmed. Check ~/.ssh/known_hosts."
        }
        return msg
    }

    // MARK: File operations

    func open(_ item: FileItem) {
        if !item.isDirectory { flog.info("open", "Double-click \(item.path) in \(side.rawValue) pane (\(location.logName))") }
        if item.isDirectory { navigate(to: item.path); return }
        guard let app else { return }
        switch location {
        case .local: app.openInEditor(URL(fileURLWithPath: item.path))
        case let .remote(server): app.edits.open(server: server, item: item)
        }
    }

    func openWithDefaultApp(_ item: FileItem) {
        guard location.isLocal else { open(item); return }
        flog.info("open", "Open with default app: \(item.path)")
        NSWorkspace.shared.open(URL(fileURLWithPath: item.path))
    }

    func newFolder(named name: String) {
        guard !name.isEmpty, !name.contains("/"), let app else { return }
        let target = SFTPConnection.join(path, name)
        Task {
            do {
                switch location {
                case .local: try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: false)
                case let .remote(server):
                    try await app.pool.connection(for: server, purpose: .browse).mkdir(target)
                }
                flog.info("files", "New folder \(location.logName):\(target)")
                reload()
                selection = [target]
            } catch { app.showError("Couldn't create folder", error) }
        }
    }

    func newFile(named name: String) {
        guard !name.isEmpty, !name.contains("/"), let app else { return }
        let target = SFTPConnection.join(path, name)
        Task {
            do {
                switch location {
                case .local:
                    guard FileManager.default.createFile(atPath: target, contents: Data()) else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                case let .remote(server):
                    let conn = try await app.pool.connection(for: server, purpose: .browse)
                    if try await conn.exists(target) { throw CocoaError(.fileWriteFileExists) }
                    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    FileManager.default.createFile(atPath: tmp.path, contents: Data())
                    defer { try? FileManager.default.removeItem(at: tmp) }
                    try await conn.put(from: tmp, to: target) { _ in }
                }
                flog.info("files", "New file \(location.logName):\(target)")
                reload()
                selection = [target]
            } catch { app.showError("Couldn't create file", error) }
        }
    }

    func rename(_ item: FileItem, to newName: String) {
        guard !newName.isEmpty, newName != item.name, !newName.contains("/"), let app else { return }
        let target = SFTPConnection.join(SFTPConnection.parent(of: item.path), newName)
        Task {
            do {
                switch location {
                case .local: try FileManager.default.moveItem(atPath: item.path, toPath: target)
                case let .remote(server):
                    let conn = try await app.pool.connection(for: server, purpose: .browse)
                    if try await conn.exists(target) { throw CocoaError(.fileWriteFileExists) }
                    try await conn.rename(item.path, to: target)
                }
                flog.info("files", "Renamed \(location.logName):\(item.path) → \(newName)")
                reload()
                selection = [target]
            } catch { app.showError("Couldn't rename \(item.name)", error) }
        }
    }

    func delete(_ list: [FileItem]) {
        guard !list.isEmpty, let app else { return }
        let a = NSAlert()
        let what = list.count == 1 ? "“\(list[0].name)”" : "\(list.count) items"
        switch location {
        case .local:
            a.messageText = "Move \(what) to the Trash?"
            a.addButton(withTitle: "Move to Trash")
        case let .remote(server):
            a.messageText = "Delete \(what) from \(server.name)?"
            a.informativeText = "This permanently deletes them on the server\(list.contains(where: \.isDirectory) ? ", including everything inside the folders" : ""). It can't be undone."
            a.alertStyle = .critical
            a.addButton(withTitle: "Delete")
        }
        a.addButton(withTitle: "Cancel")
        let names = list.map(\.path).prefix(10).joined(separator: ", ") + (list.count > 10 ? " …" : "")
        guard a.runModal() == .alertFirstButtonReturn else {
            flog.info("files", "Delete cancelled: \(names)")
            return
        }
        flog.info("files", "Delete on \(location.logName): \(names)")

        Task {
            do {
                switch location {
                case .local:
                    for i in list { try FileManager.default.trashItem(at: URL(fileURLWithPath: i.path), resultingItemURL: nil) }
                case let .remote(server):
                    let conn = try await app.pool.connection(for: server, purpose: .browse)
                    for i in list {
                        if i.isDirectory && !i.isSymlink { try await conn.removeRecursive(i.path) }
                        else { try await conn.remove(i.path) }
                    }
                }
                flog.info("files", "Deleted \(plural(list.count, "item"))")
            } catch { app.showError("Couldn't delete", error) }
            reload()
        }
    }

    func setPermissions(_ list: [FileItem], mode: UInt32) {
        guard let app else { return }
        flog.info("files", "chmod \(String(mode, radix: 8)) on \(location.logName): \(list.map(\.path).prefix(10).joined(separator: ", "))")
        Task {
            do {
                for i in list {
                    switch location {
                    case .local:
                        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: mode)], ofItemAtPath: i.path)
                    case let .remote(server):
                        try await app.pool.connection(for: server, purpose: .browse).setPermissions(i.path, mode)
                    }
                }
            } catch { app.showError("Couldn't change permissions", error) }
            reload()
        }
    }

    func copyPaths(_ list: [FileItem]) {
        let text = (list.isEmpty ? [path] : list.map(\.path)).joined(separator: "\n")
        flog.info("files", "Copied \(plural(max(1, list.count), "path")) to the clipboard")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func openTerminalHere() {
        switch location {
        case .local:
            flog.info("terminal", "Open Terminal at \(path)")
            NSWorkspace.shared.open([URL(fileURLWithPath: path)],
                                    withApplicationAt: URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"),
                                    configuration: NSWorkspace.OpenConfiguration())
        case let .remote(server):
            guard !server.isS3 else { app?.toast("S3 has no shell to open a Terminal in.", systemImage: "info.circle"); return }
            app?.runInTerminal(SSHCommand.interactiveCommand(for: server.target, cd: path))
        }
    }

    func revealInFinder(_ list: [FileItem]) {
        guard location.isLocal else { return }
        flog.info("files", "Reveal in Finder: \(list.isEmpty ? path : list.map(\.path).joined(separator: ", "))")
        let urls = list.isEmpty ? [URL(fileURLWithPath: path)] : list.map { URL(fileURLWithPath: $0.path) }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }
}
