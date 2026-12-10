import Foundation
import FerryCore

/// Keeps one SFTP session per server for browsing and a second for transfers,
/// so a big upload never makes the file list feel slow. Both share one ssh
/// connection via ControlMaster, so the second costs almost nothing.
@MainActor
final class ConnectionPool {
    enum Purpose: String { case browse, transfer }

    private var live: [String: any RemoteFileSystem] = [:]
    private var pending: [String: Task<any RemoteFileSystem, Error>] = [:]

    private func key(_ s: Server, _ p: Purpose) -> String { "\(p.rawValue)|\(s.id)|\(s.address)" }

    func connection(for server: Server, purpose: Purpose) async throws -> any RemoteFileSystem {
        if let settings = server.s3 { return try await s3Connection(server, settings) }
        let k = key(server, purpose)
        if let c = live[k], !c.isClosed { return c }
        live[k] = nil
        if let t = pending[k] { return try await t.value }

        // Wait for any other in-flight connection to this server first, so a
        // password prompt only appears once and the second session reuses it.
        let others = pending.filter { $0.key.hasSuffix("|\(server.id)|\(server.address)") }.map(\.value)

        let task = Task<any RemoteFileSystem, Error> {
            for o in others { _ = try? await o.value }
            let conn: SFTPConnection
            #if DEBUG
            let selfTest = ProcessInfo.processInfo.environment["FERRY_SELFTEST"] != nil && server.target.host.hasPrefix("ferry-selftest")
            #else
            let selfTest = false
            #endif
            if selfTest {
                // Debug self-test only: talk to the local sftp-server binary instead of a real server.
                conn = SFTPConnection(executable: "/usr/libexec/sftp-server", arguments: [])
            } else {
                conn = SFTPConnection(executable: SSHCommand.sshPath,
                                      arguments: SSHCommand.sftpArguments(for: server.target),
                                      environment: Self.environment(for: server))
            }
            let started = Date()
            do {
                try await conn.start()
            } catch {
                flog.error("connect", "ssh/sftp to \(server.target.displayString) failed after \(String(format: "%.1f", Date().timeIntervalSince(started)))s: \(error.localizedDescription)")
                throw error
            }
            flog.info("connect", "Opened \(purpose.rawValue) session to \(server.name) [\(server.target.displayString)] in \(String(format: "%.1f", Date().timeIntervalSince(started)))s")
            return conn
        }
        pending[k] = task
        defer { pending[k] = nil }
        let conn = try await task.value
        live[k] = conn
        return conn
    }

    /// One S3 client per server serves browsing and transfers alike (HTTP requests don't block each other).
    private func s3Connection(_ server: Server, _ settings: S3Settings) async throws -> any RemoteFileSystem {
        let k = key(server, .browse)
        if let c = live[k], !c.isClosed { return c }
        live[k] = nil
        if let t = pending[k] { return try await t.value }
        let serverID = server.id
        let task = Task<any RemoteFileSystem, Error> {
            var fs = S3FileSystem(settings: settings, credentials: { try await Self.s3Credentials(serverID: serverID, settings: settings) })
            #if DEBUG
            if ProcessInfo.processInfo.environment["FERRY_SELFTEST"] != nil, settings.bucket?.hasPrefix("ferry-selftest") == true {
                // Debug self-test only: an in-memory S3 instead of AWS.
                fs = S3FileSystem(settings: settings, credentials: { S3Credentials(accessKeyID: "AKIDTEST", secretAccessKey: "test") },
                                  protocolClasses: [FakeS3.self])
            }
            #endif
            let started = Date()
            do {
                try await fs.start()
            } catch {
                flog.error("connect", "S3 \(settings.displayString) failed after \(String(format: "%.1f", Date().timeIntervalSince(started)))s: \(error.localizedDescription)")
                throw error
            }
            flog.info("connect", "Opened S3 \(server.name) [\(settings.displayString), \(settings.usesProfile ? "profile \(settings.profileName)" : "saved keys")] in \(String(format: "%.1f", Date().timeIntervalSince(started)))s")
            return fs
        }
        pending[k] = task
        defer { pending[k] = nil }
        let conn = try await task.value
        live[k] = conn
        return conn
    }

    nonisolated static func s3Credentials(serverID: String, settings: S3Settings) async throws -> S3Credentials {
        if settings.usesProfile { return try await AWSProfiles.credentials(for: settings.profileName) }
        guard let secret = Keychain.password(for: serverID), !secret.isEmpty else {
            throw S3Error(status: 0, code: "NoCredentials", message: "No secret access key is saved for this connection. Edit it and paste the secret key.")
        }
        return S3Credentials(accessKeyID: settings.accessKeyID ?? "", secretAccessKey: secret)
    }

    func disconnect(_ server: Server) {
        flog.info("connect", "Close connections to \(server.name)")
        for (k, c) in live where k.contains("|\(server.id)|") { c.close(); live[k] = nil }
        if server.isS3 { return }
        // Also drop the ControlMaster so the next connect starts fresh.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: SSHCommand.sshPath)
        p.arguments = SSHCommand.baseOptions(for: server.target) + ["-O", "exit", "--", server.target.host]
        p.standardError = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        try? p.run()
    }

    func isConnected(_ server: Server) -> Bool {
        live.contains { $0.key.contains("|\(server.id)|") && !$0.value.isClosed }
    }

    func closeAll() {
        flog.info("connect", "Close all connections (\(live.count) open)")
        for c in live.values { c.close() }
        live.removeAll()
        Self.closeAllMasters()
    }

    /// Logs out every shared ssh connection Ferry started (including any left by a crash),
    /// so no authenticated session to a server outlives the app.
    nonisolated static func closeAllMasters() {
        guard let dir = SSHCommand.controlDirectory,
              let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        var procs: [Process] = []
        for name in names {
            let sock = dir.appendingPathComponent(name).path
            let p = Process()
            p.executableURL = URL(fileURLWithPath: SSHCommand.sshPath)
            p.arguments = ["-o", "ControlPath=\(sock)", "-O", "exit", "ferry-control"]
            p.standardError = FileHandle.nullDevice
            p.standardOutput = FileHandle.nullDevice
            if (try? p.run()) != nil { procs.append(p) }
        }
        let deadline = Date().addingTimeInterval(3)
        for p in procs { while p.isRunning && Date() < deadline { usleep(20_000) } }
        for name in names { unlink(dir.appendingPathComponent(name).path) }
    }

    static func environment(for server: Server) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let broker = AskPassBroker.shared
        broker.start()
        if let exe = Bundle.main.executablePath, !broker.socketPath.isEmpty {
            env["SSH_ASKPASS"] = exe
            env["SSH_ASKPASS_REQUIRE"] = "force"
            env["FERRY_ASKPASS"] = "1"
            env["FERRY_ASKPASS_SOCKET"] = broker.socketPath
            env["FERRY_ASKPASS_TOKEN"] = broker.issueToken(serverID: server.id, serverName: server.name)
        }
        return env
    }
}
