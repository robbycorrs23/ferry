import Foundation

/// Everything needed to reach a server with the system `ssh`.
public struct SSHTarget: Hashable, Codable, Sendable {
    public var host: String
    public var user: String?
    public var port: Int?
    public var identityFile: String?

    public init(host: String, user: String? = nil, port: Int? = nil, identityFile: String? = nil) {
        self.host = host; self.user = user; self.port = port; self.identityFile = identityFile
    }

    /// Parses "user@host:port" / "host" / "user@host".
    public static func parse(_ s: String) -> SSHTarget? {
        var rest = s.trimmingCharacters(in: .whitespaces)
        if rest.hasPrefix("sftp://") { rest.removeFirst(7) }
        if rest.hasPrefix("ssh://") { rest.removeFirst(6) }
        while rest.hasSuffix("/") { rest.removeLast() }
        guard !rest.isEmpty, !rest.hasPrefix("-"), !rest.contains(" ") else { return nil }
        var user: String?
        if let at = rest.lastIndex(of: "@") {
            user = String(rest[..<at])
            rest = String(rest[rest.index(after: at)...])
        }
        var port: Int?
        // host:port, but leave bare IPv6 alone
        if rest.filter({ $0 == ":" }).count == 1, let c = rest.lastIndex(of: ":") {
            port = Int(rest[rest.index(after: c)...])
            rest = String(rest[..<c])
        }
        if rest.hasPrefix("[") && rest.hasSuffix("]") { rest = String(rest.dropFirst().dropLast()) }
        guard !rest.isEmpty else { return nil }
        let t = SSHTarget(host: rest, user: user?.isEmpty == true ? nil : user, port: port)
        return t.isValid ? t : nil
    }

    /// Why this target can't be used safely, or nil if it's fine. Guards against option
    /// injection ("-oProxyCommand=…") and odd characters arriving via typed or imported lists.
    public var validationError: String? {
        let hostOK = host.range(of: #"^[A-Za-z0-9._:%\[\]-]+$"#, options: .regularExpression) != nil
        if host.isEmpty || host.hasPrefix("-") || !hostOK { return "The host name contains characters that aren't allowed." }
        if let u = user, !u.isEmpty {
            if u.hasPrefix("-") || u.range(of: #"^[A-Za-z0-9._@+\\-]+$"#, options: .regularExpression) == nil {
                return "The username contains characters that aren't allowed."
            }
        }
        if let p = port, !(1...65535).contains(p) { return "The port must be between 1 and 65535." }
        if let i = identityFile, !i.isEmpty, i.hasPrefix("-") || i.contains("\n") || i.contains("\0") {
            return "The SSH key path isn't valid."
        }
        return nil
    }

    public var isValid: Bool { validationError == nil }

    public var displayString: String {
        var s = host
        if let user, !user.isEmpty { s = "\(user)@\(s)" }
        if let port, port != 22 { s += ":\(port)" }
        return s
    }
}

public enum SSHCommand {
    public static let sshPath = "/usr/bin/ssh"

    /// Directory for ssh ControlMaster sockets so repeat connections are instant.
    public static var controlDirectory: URL? = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/Ferry/cm", isDirectory: true)
        // Unix socket paths are limited to ~104 bytes; %C expands to 40 chars.
        guard dir.path.utf8.count < 60 else { return nil }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        // Re-assert on every launch: these sockets grant logged-in access to servers.
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        return dir
    }()

    private static let hardeningLock = NSLock()
    nonisolated(unsafe) private static var hardeningCache: [SSHTarget: [String]] = [:]
    /// Hosts where ~/.ssh/config switched off host key checking; Ferry turned it back on.
    nonisolated(unsafe) public private(set) static var hardenedHosts = Set<String>()

    /// If the user's ssh config disables host key verification for this host
    /// (StrictHostKeyChecking no, or UserKnownHostsFile /dev/null), turn it back on for Ferry.
    static func hostKeyHardening(for t: SSHTarget) -> [String] {
        if let cached = hardeningLock.withLock({ hardeningCache[t] }) { return cached }
        var extra: [String] = []
        let cfg = effectiveConfig(for: t)
        let strict = cfg["stricthostkeychecking"]?.lowercased() ?? "ask"
        let known = cfg["userknownhostsfile"] ?? ""
        if strict == "false" || strict == "no" || strict == "off" {
            extra += ["-o", "StrictHostKeyChecking=ask"]
        }
        if known.split(separator: " ").contains(where: { $0 == "/dev/null" }) {
            extra += ["-o", "UserKnownHostsFile=~/.ssh/known_hosts"]
        }
        hardeningLock.withLock {
            hardeningCache[t] = extra
            if !extra.isEmpty { hardenedHosts.insert(t.host) }
        }
        return extra
    }

    /// `ssh -G`: what ssh would actually use for this host after reading all config files.
    public static func effectiveConfig(for t: SSHTarget) -> [String: String] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: sshPath)
        var args = ["-G"]
        if let port = t.port { args += ["-p", String(port)] }
        if let u = t.user, !u.isEmpty { args += ["-l", u] }
        p.arguments = args + ["--", t.host]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [:] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        var cfg: [String: String] = [:]
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            guard let sp = line.firstIndex(of: " ") else { continue }
            let k = String(line[..<sp]).lowercased()
            if cfg[k] == nil { cfg[k] = String(line[line.index(after: sp)...]) }
        }
        return cfg
    }

    public static func expandTilde(_ p: String) -> String {
        (p as NSString).expandingTildeInPath
    }

    /// Common options for every ssh invocation we make.
    ///  -a / -x / ClearAllForwardings: never forward the ssh agent, X11 or ports to a server, whatever
    ///  ~/.ssh/config says; a compromised server must not be able to borrow your keys.
    public static func baseOptions(for t: SSHTarget, multiplex: Bool = true) -> [String] {
        var a = ["-T", "-a", "-x",
                 "-o", "ClearAllForwardings=yes",
                 "-o", "PermitLocalCommand=no",
                 "-o", "ServerAliveInterval=15",
                 "-o", "ServerAliveCountMax=4",
                 "-o", "ConnectTimeout=20"]
        a += hostKeyHardening(for: t)
        if multiplex, let dir = controlDirectory {
            // Short persistence: only bridges quick reconnects. Ferry closes these on quit.
            a += ["-o", "ControlMaster=auto",
                  "-o", "ControlPath=\(dir.path)/%C",
                  "-o", "ControlPersist=120"]
        }
        if let p = t.port { a += ["-p", String(p)] }
        if let u = t.user, !u.isEmpty { a += ["-l", u] }
        if let i = t.identityFile, !i.isEmpty { a += ["-i", expandTilde(i), "-o", "IdentitiesOnly=yes"] }
        return a
    }

    public static func sftpArguments(for t: SSHTarget, multiplex: Bool = true) -> [String] {
        baseOptions(for: t, multiplex: multiplex) + ["-s", "--", t.host, "sftp"]
    }

    /// A command line the user can paste into Terminal.
    public static func interactiveCommand(for t: SSHTarget, cd path: String? = nil) -> String {
        var parts = ["ssh"]
        if let p = t.port { parts += ["-p", String(p)] }
        if let u = t.user, !u.isEmpty { parts += ["-l", shellQuote(u)] }
        if let i = t.identityFile, !i.isEmpty { parts += ["-i", shellQuote(i)] }
        if let path, !path.isEmpty {
            parts += ["-t", shellQuote(t.host), shellQuote("cd \(shellQuote(path)) && exec $SHELL -l")]
        } else {
            parts.append(shellQuote(t.host))
        }
        return parts.joined(separator: " ")
    }

    public static func shellQuote(_ s: String) -> String {
        if s.range(of: #"^[A-Za-z0-9_@%+=:,./-]+$"#, options: .regularExpression) != nil { return s }
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
