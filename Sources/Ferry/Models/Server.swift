import Foundation
import FerryCore
import Observation

struct Server: Identifiable, Codable, Hashable, Sendable {
    enum Source: String, Codable, Sendable { case sshConfig, custom, quick }

    var id: String
    var name: String
    var target: SSHTarget
    var initialPath: String?
    var group: String?
    var source: Source
    /// Set for Amazon S3 / S3-compatible storage; `target` is then unused.
    var s3: S3Settings?

    var isS3: Bool { s3 != nil }

    /// Where it points: "user@host:port" or "s3://bucket".
    var address: String { s3?.displayString ?? target.displayString }

    var subtitle: String {
        address == name ? "" : address
    }

    static func s3(name: String, settings: S3Settings, initialPath: String? = nil, group: String? = nil, source: Source = .custom) -> Server {
        Server(id: UUID().uuidString, name: name, target: SSHTarget(host: "s3"), initialPath: initialPath,
               group: group, source: source, s3: settings)
    }

    static func custom(name: String, target: SSHTarget, initialPath: String? = nil, group: String? = nil) -> Server {
        Server(id: UUID().uuidString, name: name, target: target, initialPath: initialPath, group: group, source: .custom)
    }
}

/// A folder pinned to the sidebar, on this Mac (serverID nil) or on a server.
struct PinnedFolder: Identifiable, Codable, Hashable {
    var id = UUID().uuidString
    var serverID: String?
    var path: String
    var name: String
}

/// Per-server settings that also apply to hosts that come from ~/.ssh/config.
struct ServerPrefs: Codable, Hashable {
    var favorite = false
    var hidden = false
    var initialPath: String?
}

/// The file people share with coworkers to hand out a server list (no passwords).
struct ServerExport: Codable {
    var app = "Ferry"
    var version = 1
    var servers: [ExportedServer]

    struct ExportedServer: Codable {
        var name: String
        var host: String
        var user: String?
        var port: Int?
        var identityFile: String?
        var initialPath: String?
        var group: String?
        /// S3 connections are shared without keys: whoever imports them uses their own AWS profile.
        var s3: S3Settings?
    }
}

@Observable @MainActor
final class ServerStore {
    private(set) var custom: [Server] = []
    private(set) var sshConfig: [Server] = []
    private(set) var recents: [Server] = []
    private(set) var prefs: [String: ServerPrefs] = [:]
    private(set) var pins: [PinnedFolder] = []

    private let fileURL: URL

    init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Ferry", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("servers.json")
        load()
        reloadSSHConfig()
    }

    // MARK: Persistence

    private struct Stored: Codable {
        var custom: [Server] = []
        var recents: [Server] = []
        var prefs: [String: ServerPrefs] = [:]
        var pins: [PinnedFolder]?
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let s = try? JSONDecoder().decode(Stored.self, from: data) else { return }
        custom = s.custom
        recents = s.recents
        prefs = s.prefs
        pins = s.pins ?? []
    }

    private func save() {
        let s = Stored(custom: custom, recents: recents, prefs: prefs, pins: pins)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(s) { try? data.write(to: fileURL, options: .atomic) }
    }

    func reloadSSHConfig() {
        sshConfig = SSHConfigParser.load().map { h in
            var sub = h.hostName ?? ""
            if let u = h.user { sub = "\(u)@\(sub.isEmpty ? h.alias : sub)" }
            return Server(id: "ssh:\(h.alias)", name: h.alias, target: SSHTarget(host: h.alias),
                          initialPath: nil, group: sub.isEmpty ? nil : sub, source: .sshConfig)
        }
    }

    // MARK: Queries

    func prefs(for s: Server) -> ServerPrefs { prefs[s.id] ?? ServerPrefs() }
    func isFavorite(_ s: Server) -> Bool { prefs(for: s).favorite }

    func startPath(for s: Server) -> String? {
        prefs(for: s).initialPath ?? s.initialPath
    }

    var all: [Server] { custom + sshConfig }

    func server(id: String) -> Server? {
        all.first { $0.id == id } ?? recents.first { $0.id == id }
    }

    func matches(_ s: Server, _ q: String) -> Bool {
        q.isEmpty || s.name.localizedCaseInsensitiveContains(q)
            || s.address.localizedCaseInsensitiveContains(q)
            || (s.group ?? "").localizedCaseInsensitiveContains(q)
    }

    func favorites(_ q: String) -> [Server] {
        all.filter { isFavorite($0) && matches($0, q) }
    }

    func customServers(_ q: String) -> [Server] {
        custom.filter { !isFavorite($0) && matches($0, q) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func sshServers(_ q: String, includeHidden: Bool) -> [Server] {
        sshConfig.filter { !isFavorite($0) && (includeHidden || !prefs(for: $0).hidden) && matches($0, q) }
    }

    var hiddenCount: Int { sshConfig.filter { prefs(for: $0).hidden }.count }

    // MARK: Mutations

    func add(_ s: Server) {
        flog.info("servers", "Added server \(s.name) [\(s.address)]")
        custom.append(s); save()
    }

    func update(_ s: Server) {
        flog.info("servers", "Edited server \(s.name) [\(s.address)]")
        if let i = custom.firstIndex(where: { $0.id == s.id }) { custom[i] = s; save() }
    }

    func delete(_ s: Server) {
        flog.info("servers", "Removed server \(s.name) [\(s.address)]")
        custom.removeAll { $0.id == s.id }
        prefs[s.id] = nil
        pins.removeAll { $0.serverID == s.id }
        Keychain.deletePassword(for: s.id)
        save()
    }

    func setFavorite(_ s: Server, _ on: Bool) { mutatePrefs(s) { $0.favorite = on } }
    func setHidden(_ s: Server, _ on: Bool) { mutatePrefs(s) { $0.hidden = on } }
    func setStartPath(_ s: Server, _ p: String?) {
        if s.source == .custom, var c = custom.first(where: { $0.id == s.id }) {
            c.initialPath = p; update(c)
        } else {
            mutatePrefs(s) { $0.initialPath = p }
        }
    }

    private func mutatePrefs(_ s: Server, _ f: (inout ServerPrefs) -> Void) {
        var p = prefs(for: s)
        f(&p)
        prefs[s.id] = p
        save()
    }

    func noteRecent(_ s: Server) {
        guard s.source == .quick else { return }
        recents.removeAll { $0.target == s.target && $0.s3 == s.s3 }
        recents.insert(s, at: 0)
        if recents.count > 8 { recents.removeLast(recents.count - 8) }
        save()
    }

    func clearRecents() { recents.removeAll(); save() }

    func pin(serverID: String?, path: String) {
        guard !pins.contains(where: { $0.serverID == serverID && $0.path == path }) else { return }
        var name = (path as NSString).lastPathComponent
        if name.isEmpty { name = "/" }
        flog.info("servers", "Pinned \(serverID ?? "This Mac"):\(path)")
        pins.append(PinnedFolder(serverID: serverID, path: path, name: name))
        save()
    }

    func unpin(_ p: PinnedFolder) {
        flog.info("servers", "Unpinned \(p.path)")
        pins.removeAll { $0.id == p.id }; save() }

    func renamePin(_ p: PinnedFolder, to name: String) {
        guard let i = pins.firstIndex(where: { $0.id == p.id }), !name.isEmpty else { return }
        pins[i].name = name
        save()
    }

    func isPinned(serverID: String?, path: String) -> Bool {
        pins.contains { $0.serverID == serverID && $0.path == path }
    }

    /// Saves a quick-connect server permanently.
    func promote(_ s: Server) -> Server {
        var c = s
        c.id = UUID().uuidString
        c.source = .custom
        add(c)
        recents.removeAll { $0.id == s.id }
        save()
        return c
    }

    // MARK: Bulk add / import / export

    /// Each line: `name, user@host:port, /start/path` (comma or tab separated), or
    /// `name user@host:port /path`, or just `user@host`.
    static func parseBulk(_ text: String, group: String?) -> (servers: [Server], errors: [String]) {
        var servers: [Server] = []
        var errors: [String] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            var parts: [String]
            if line.contains(",") || line.contains("\t") {
                parts = line.split(whereSeparator: { $0 == "," || $0 == "\t" })
                    .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            } else {
                parts = line.split(separator: " ").map(String.init)
            }
            var path: String?
            if let last = parts.last, last.hasPrefix("/") || last.hasPrefix("~") , parts.count > 1 {
                path = last; parts.removeLast()
            }
            let name: String, targetText: String
            switch parts.count {
            case 1: name = parts[0]; targetText = parts[0]
            case 2: name = parts[0]; targetText = parts[1]
            default:
                // Name with spaces, target last.
                targetText = parts.last!; name = parts.dropLast().joined(separator: " ")
            }
            guard let t = SSHTarget.parse(targetText) else { errors.append(String(line)); continue }
            servers.append(.custom(name: name, target: t, initialPath: path, group: group))
        }
        return (servers, errors)
    }

    func exportData(_ list: [Server]) throws -> Data {
        let e = ServerExport(servers: list.map {
            var s3 = $0.s3
            s3?.accessKeyID = nil
            return .init(name: $0.name, host: $0.target.host, user: $0.target.user, port: $0.target.port,
                         identityFile: $0.target.identityFile, initialPath: startPath(for: $0), group: $0.group, s3: s3)
        })
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try enc.encode(e)
    }

    /// Returns how many servers were added (duplicates of existing name+target are skipped).
    func importData(_ data: Data) throws -> Int {
        let e = try JSONDecoder().decode(ServerExport.self, from: data)
        var added = 0
        for s in e.servers {
            if var st = s.s3 {
                // Imported lists come from other people: only accept well-formed S3 settings, and never keys.
                st.accessKeyID = nil
                if let b = st.bucket, !S3Settings.isValidBucket(b) { continue }
                guard S3Settings.isValidRegion(st.region), !s.name.isEmpty, s.name.count < 200 else { continue }
                if let ep = st.endpoint, URL(string: ep)?.scheme != "https" { continue }
                if custom.contains(where: { $0.name == s.name && $0.s3 == st }) { continue }
                custom.append(.s3(name: s.name, settings: st, initialPath: s.initialPath, group: s.group))
                added += 1
                continue
            }
            let t = SSHTarget(host: s.host, user: s.user, port: s.port, identityFile: s.identityFile)
            // Imported lists come from other people: refuse anything that could smuggle in ssh options.
            guard t.isValid, !s.name.isEmpty, s.name.count < 200 else { continue }
            if custom.contains(where: { $0.name == s.name && $0.target == t }) { continue }
            custom.append(.custom(name: s.name, target: t, initialPath: s.initialPath, group: s.group))
            added += 1
        }
        flog.info("servers", "Imported \(plural(added, "server")) (\(e.servers.count - added) skipped)")
        save()
        return added
    }
}
