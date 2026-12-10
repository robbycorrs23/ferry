import XCTest
@testable import FerryCore

/// Read-only smoke test over real ssh. Runs only when FERRY_LIVE_HOST is set.
final class LiveSSHTests: XCTestCase {
    func testListRootOverSSH() async throws {
        guard let host = ProcessInfo.processInfo.environment["FERRY_LIVE_HOST"] else { throw XCTSkip("no live host") }
        let args = SSHCommand.sftpArguments(for: SSHTarget(host: host))
        let conn = SFTPConnection(executable: SSHCommand.sshPath, arguments: ["-o", "BatchMode=yes"] + args)
        let t0 = Date()
        try await conn.start()
        let home = try await conn.realpath(".")
        let names = try await conn.listDirectory("/")
        print("LIVE: connected in \(Date().timeIntervalSince(t0))s home=\(home) rootEntries=\(names.count)")
        conn.close()
        // Second connection should reuse the ControlMaster socket.
        let t1 = Date()
        let c2 = SFTPConnection(executable: SSHCommand.sshPath, arguments: ["-o", "BatchMode=yes"] + args)
        try await c2.start()
        print("LIVE: reconnect in \(Date().timeIntervalSince(t1))s")
        c2.close()
        XCTAssertFalse(names.isEmpty)
    }
}

final class LiveGrepTests: XCTestCase {
    /// Read-only: greps /etc/ssh on the live host for a string every sshd config contains.
    func testRemoteGrep() async throws {
        guard let host = ProcessInfo.processInfo.environment["FERRY_LIVE_HOST"] else { throw XCTSkip("no live host") }
        let cmd = FileSearch.remoteGrepCommand(root: "/etc/ssh", text: "subsystem", exclude: [], limit: 50)
        let out = try await SSHCommand.run(SSHTarget(host: host), command: cmd)
        print("LIVE GREP status=\(out.status) files=\(out.stdout.split(separator: "\n"))")
        XCTAssertTrue(out.stdout.contains("sshd_config"))
    }
}
