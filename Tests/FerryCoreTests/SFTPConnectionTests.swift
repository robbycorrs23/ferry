import XCTest
@testable import FerryCore

/// Exercises the SFTP client against the macOS built-in sftp-server binary, no network needed.
final class SFTPConnectionTests: XCTestCase {
    var tmp: URL!
    var conn: SFTPConnection!

    override func setUp() async throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ferry-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        conn = SFTPConnection(executable: "/usr/libexec/sftp-server", arguments: [])
        try await conn.start()
    }

    override func tearDown() async throws {
        conn.close()
        try? FileManager.default.removeItem(at: tmp)
    }

    func testVersionAndRealpath() async throws {
        XCTAssertEqual(conn.serverVersion, 3)
        let p = try await conn.realpath(tmp.path)
        XCTAssertTrue(p.hasSuffix(tmp.lastPathComponent))
    }

    func testMkdirListRenameRemove() async throws {
        let dir = tmp.path + "/a/b/c"
        try await conn.mkdirs(dir)
        try "hello".write(toFile: dir + "/x.txt", atomically: true, encoding: .utf8)
        let names = try await conn.listDirectory(dir)
        XCTAssertEqual(names.map(\.filename), ["x.txt"])
        XCTAssertEqual(names[0].attrs.size, 5)
        XCTAssertTrue(names[0].attrs.isRegularFile)
        XCTAssertNotNil(names[0].ownerAndGroup)

        try await conn.rename(dir + "/x.txt", to: dir + "/y.txt")
        let exists = try await conn.exists(dir + "/y.txt")
        XCTAssertTrue(exists)
        try await conn.setPermissions(dir + "/y.txt", 0o600)
        let a = try await conn.stat(dir + "/y.txt")
        XCTAssertEqual(a.permissions! & 0o777, 0o600)

        try await conn.removeRecursive(tmp.path + "/a")
        let gone = try await conn.exists(tmp.path + "/a")
        XCTAssertFalse(gone)
    }

    func testMissingFileError() async throws {
        do {
            _ = try await conn.stat(tmp.path + "/nope")
            XCTFail("expected error")
        } catch let e as SFTPError {
            XCTAssertTrue(e.isNoSuchFile)
        }
    }

    func testUploadDownloadRoundTripAndResume() async throws {
        // ~5 MB of random-ish data, not a multiple of the chunk size.
        var bytes = [UInt8](repeating: 0, count: 5_000_123)
        for i in bytes.indices { bytes[i] = UInt8(truncatingIfNeeded: i &* 2654435761 >> 7) }
        let src = tmp.appendingPathComponent("src.bin")
        try Data(bytes).write(to: src)

        let remote = tmp.path + "/remote.bin"
        var last: UInt64 = 0
        try await conn.upload(from: src, to: remote) { last = $0 }
        XCTAssertEqual(last, UInt64(bytes.count))

        let dst = tmp.appendingPathComponent("dst.bin")
        try await conn.download(remote: remote, to: dst) { last = $0 }
        XCTAssertEqual(try Data(contentsOf: dst), Data(bytes))

        // Resume a download from a partial file.
        try Data(bytes.prefix(1_234_567)).write(to: dst)
        try await conn.download(remote: remote, to: dst, offset: 1_234_567) { _ in }
        XCTAssertEqual(try Data(contentsOf: dst), Data(bytes))

        // Resume an upload onto a partial remote file.
        try Data(bytes.prefix(777_777)).write(to: URL(fileURLWithPath: remote))
        try await conn.upload(from: src, to: remote, offset: 777_777) { _ in }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: remote)), Data(bytes))

        // Empty file.
        let empty = tmp.appendingPathComponent("empty")
        try Data().write(to: empty)
        try await conn.upload(from: empty, to: tmp.path + "/empty2") { _ in }
        try await conn.download(remote: tmp.path + "/empty2", to: tmp.appendingPathComponent("empty3")) { _ in }
        XCTAssertEqual(try Data(contentsOf: tmp.appendingPathComponent("empty3")).count, 0)
    }

    func testCancelledDownloadLeavesConnectionUsable() async throws {
        let src = tmp.appendingPathComponent("big.bin")
        try Data(count: 20_000_000).write(to: src)
        let dst = tmp.appendingPathComponent("big-copy.bin")
        let c = conn!
        let task = Task {
            try await c.download(remote: src.path, to: dst) { done in
                if done > 2_000_000 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do { try await task.value; XCTFail("expected cancel") } catch is CancellationError {}
        let names = try await conn.listDirectory(tmp.path)
        XCTAssertTrue(names.contains { $0.filename == "big.bin" })
    }

    func testPathHelpers() {
        XCTAssertEqual(SFTPConnection.parent(of: "/a/b/"), "/a")
        XCTAssertEqual(SFTPConnection.parent(of: "/a"), "/")
        XCTAssertEqual(SFTPConnection.join("/", "x"), "/x")
        XCTAssertEqual(SFTPConnection.join("/a", "x"), "/a/x")
        XCTAssertEqual(SFTPConnection.lastComponent("/a/b/"), "b")
    }
}

final class SSHParsingTests: XCTestCase {
    func testConfigParser() {
        let text = """
        Host web-1 web-1.example.ts.net
            HostName 100.1.2.3
            User root
        Host *
            ServerAliveInterval 30
        Host web-* !web-bad
        Host client-site
          Port 2222
        Match host foo
          User bar
        """
        let hosts = SSHConfigParser.parse(text: text)
        XCTAssertEqual(hosts.map(\.alias), ["web-1", "client-site"])
        XCTAssertEqual(hosts[0].user, "root")
        XCTAssertEqual(hosts[0].hostName, "100.1.2.3")
        XCTAssertEqual(hosts[0].otherAliases, ["web-1.example.ts.net"])
        XCTAssertEqual(hosts[1].port, 2222)
    }

    func testTargetParse() {
        XCTAssertEqual(SSHTarget.parse("bob@example.com:2222"), SSHTarget(host: "example.com", user: "bob", port: 2222))
        XCTAssertEqual(SSHTarget.parse("sftp://example.com/"), SSHTarget(host: "example.com"))
        XCTAssertEqual(SSHTarget.parse("web-1"), SSHTarget(host: "web-1"))
        XCTAssertNil(SSHTarget.parse("-oProxyCommand=evil"))
    }
}
