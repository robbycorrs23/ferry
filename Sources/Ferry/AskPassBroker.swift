import AppKit
import Darwin
import FerryCore

/// Answers ssh's password / passphrase / host-key questions.
///
/// ssh runs the askpass helper (this same executable with FERRY_ASKPASS=1). The helper holds no
/// secrets: it forwards the prompt over a private Unix socket to the running app, which
///   1. checks the one-time token issued for that exact connection attempt,
///   2. checks the caller really is Ferry's helper, launched by /usr/bin/ssh, launched by this app,
///   3. then reads the Keychain or asks the user.
/// So another program on the Mac can't run the helper itself to pull saved passwords out.
final class AskPassBroker: @unchecked Sendable {
    static let shared = AskPassBroker()

    struct Ticket {
        let serverID: String
        let serverName: String
        let issued: Date
        var usedStoredPassword = false
    }

    private let lock = NSLock()
    private var tickets: [String: Ticket] = [:]
    private var listenFD: Int32 = -1
    private var source: DispatchSourceRead?
    private let queue = DispatchQueue(label: "ferry.askpass", attributes: .concurrent)
    private(set) var socketPath = ""

    /// Test hook: answers prompts without a dialog.
    var autoAnswer: ((String) -> String?)?
    /// Test hook: every request the broker saw, and whether it was answered.
    private(set) var log: [(prompt: String, answered: Bool, rejected: Bool)] = []

    // MARK: Server side

    func start() {
        guard listenFD < 0 else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ferry-\(getuid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(dir.path, 0o700)
        let path = dir.appendingPathComponent("ap-\(Self.randomToken(6)).sock").path
        unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let ok = path.withCString { p -> Bool in
            guard strlen(p) < MemoryLayout.size(ofValue: addr.sun_path) else { return false }
            withUnsafeMutableBytes(of: &addr.sun_path) { buf in
                _ = strcpy(buf.baseAddress!.assumingMemoryBound(to: CChar.self), p)
            }
            return true
        }
        guard ok else { close(fd); return }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) } }
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 16) == 0 else { close(fd); return }

        listenFD = fd
        socketPath = path
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in
            let client = accept(fd, nil, nil)
            if client >= 0 { self?.queue.async { self?.handle(client) } }
        }
        src.resume()
        source = src
    }

    func stop() {
        source?.cancel()
        if listenFD >= 0 { close(listenFD); listenFD = -1 }
        if !socketPath.isEmpty { unlink(socketPath) }
    }

    /// Issues a single-connection token. Expires after 10 minutes.
    func issueToken(serverID: String, serverName: String) -> String {
        let t = Self.randomToken(32)
        lock.withLock {
            let cutoff = Date().addingTimeInterval(-600)
            tickets = tickets.filter { $0.value.issued > cutoff }
            tickets[t] = Ticket(serverID: serverID, serverName: serverName, issued: Date())
        }
        return t
    }

    static func randomToken(_ bytes: Int) -> String {
        var b = [UInt8](repeating: 0, count: bytes)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes, &b)
        return b.map { String(format: "%02x", $0) }.joined()
    }

    private struct Request: Codable { var token: String; var prompt: String }
    private struct Response: Codable { var ok: Bool; var answer: String? }

    private func handle(_ fd: Int32) {
        defer { close(fd) }
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        guard let line = Self.readLine(fd), let req = try? JSONDecoder().decode(Request.self, from: line),
              let ticket = lock.withLock({ tickets[req.token] }),
              verifyCaller(fd) else {
            lock.withLock { log.append((prompt: "", answered: false, rejected: true)) }
            flog.warn("auth", "Refused a password request that didn't come from Ferry's own ssh")
            Self.send(fd, Response(ok: false, answer: nil))
            return
        }
        let answer = resolve(req.prompt, token: req.token, ticket: ticket)
        lock.withLock { log.append((prompt: req.prompt, answered: answer != nil, rejected: false)) }
        // Only the kind of prompt and whether it was answered; never the answer itself.
        let kind = req.prompt.lowercased().contains("password") || req.prompt.lowercased().contains("passphrase") ? "password/passphrase"
            : req.prompt.contains("fingerprint") ? "host key confirmation" : "other"
        flog.info("auth", "ssh asked for \(kind) for \(ticket.serverName); \(answer != nil ? "answered" : "cancelled")")
        Self.send(fd, Response(ok: answer != nil, answer: answer))
    }

    /// The peer must be our own executable, whose parent is /usr/bin/ssh, whose parent is us.
    private func verifyCaller(_ fd: Int32) -> Bool {
        var pid: pid_t = 0
        var len = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, 0 /* SOL_LOCAL */, 0x002 /* LOCAL_PEERPID */, &pid, &len) == 0, pid > 0 else { return false }
        guard let me = Bundle.main.executablePath.map({ URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }),
              Self.executablePath(pid) == me,
              let ssh = Self.parentPID(pid), Self.executablePath(ssh) == SSHCommand.sshPath,
              Self.parentPID(ssh) == getpid() else { return false }
        return true
    }

    static func parentPID(_ pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }

    static func executablePath(_ pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return URL(fileURLWithPath: String(cString: buf)).resolvingSymlinksInPath().path
    }

    private func resolve(_ prompt: String, token: String, ticket: Ticket) -> String? {
        let lower = prompt.lowercased()
        let isPassword = lower.contains("password") && !lower.contains("passphrase")
        // A stored password is offered once per connection; if it's wrong, ssh asks again and we show a dialog.
        if isPassword, !ticket.usedStoredPassword, let stored = Keychain.password(for: ticket.serverID) {
            lock.withLock { tickets[token]?.usedStoredPassword = true }
            return stored
        }
        if let auto = autoAnswer { return auto(prompt) }
        return DispatchQueue.main.sync {
            MainActor.assumeIsolated { AskPassUI.ask(prompt: prompt, ticket: ticket, isPassword: isPassword) }
        }
    }

    private static func readLine(_ fd: Int32) -> Data? {
        var data = Data()
        var byte: UInt8 = 0
        while data.count < 65536 {
            let n = read(fd, &byte, 1)
            if n <= 0 { break }
            if byte == 10 { return data }
            data.append(byte)
        }
        return data.isEmpty ? nil : data
    }

    private static func send<T: Encodable>(_ fd: Int32, _ v: T) {
        guard var d = try? JSONEncoder().encode(v) else { return }
        d.append(10)
        d.withUnsafeBytes { _ = write(fd, $0.baseAddress, $0.count) }
    }

    // MARK: Helper side (runs inside ssh's askpass child)

    static func runHelper() -> Never {
        let env = ProcessInfo.processInfo.environment
        let prompt = CommandLine.arguments.dropFirst().joined(separator: " ")
        guard let path = env["FERRY_ASKPASS_SOCKET"], let token = env["FERRY_ASKPASS_TOKEN"] else { exit(1) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { exit(1) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        _ = path.withCString { p in
            withUnsafeMutableBytes(of: &addr.sun_path) { buf in
                strncpy(buf.baseAddress!.assumingMemoryBound(to: CChar.self), p, buf.count - 1)
            }
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connected = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, len) } }
        guard connected == 0 else { exit(1) }
        send(fd, Request(token: token, prompt: prompt))
        // Generous timeout: the user may be typing a password.
        var tv = timeval(tv_sec: 600, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        guard let line = readLine(fd), let r = try? JSONDecoder().decode(Response.self, from: line),
              r.ok, let answer = r.answer else { exit(1) }
        FileHandle.standardOutput.write(Data((answer + "\n").utf8))
        exit(0)
    }
}

/// The dialogs, shown by the main app.
@MainActor
enum AskPassUI {
    static func ask(prompt: String, ticket: AskPassBroker.Ticket, isPassword: Bool) -> String? {
        NSApp.activate(ignoringOtherApps: true)
        let lower = prompt.lowercased()
        let alert = NSAlert()
        alert.messageText = ticket.serverName
        alert.icon = NSImage(systemSymbolName: "key.fill", accessibilityDescription: nil)

        if lower.contains("(yes/no") || lower.contains("continue connecting") {
            alert.messageText = "First connection to \(ticket.serverName)"
            alert.informativeText = prompt + "\n\nOnly continue if you expected to connect to a new server, or you can confirm this fingerprint with whoever runs it. If you've connected before and see this, don't continue."
            alert.alertStyle = .warning
            let cancel = alert.addButton(withTitle: "Cancel")
            let trust = alert.addButton(withTitle: "Trust and Connect")
            // Make the safe choice the default so Return doesn't accept an unknown server.
            cancel.keyEquivalent = "\r"
            trust.keyEquivalent = ""
            return alert.runModal() == .alertSecondButtonReturn ? "yes" : "no"
        }

        alert.informativeText = "ssh is asking:\n\(prompt)"
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 28, width: 280, height: 24))
        let remember = NSButton(checkboxWithTitle: "Remember in Keychain", target: nil, action: nil)
        remember.frame = NSRect(x: 0, y: 0, width: 280, height: 20)
        remember.state = .on
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 54))
        box.addSubview(field)
        let canRemember = isPassword && !ticket.serverID.hasPrefix("probe-")
        if canRemember { box.addSubview(remember) }
        alert.accessoryView = box
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let value = field.stringValue
        if canRemember && remember.state == .on { Keychain.setPassword(value, for: ticket.serverID) }
        return value
    }
}
