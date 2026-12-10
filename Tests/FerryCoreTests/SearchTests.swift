import XCTest
@testable import FerryCore

final class SearchTests: XCTestCase {
    func testMatcher() {
        XCTAssertTrue(FileSearch.matcher("*.PHP")("index.php"))
        XCTAssertFalse(FileSearch.matcher("*.php")("index.phps"))
        XCTAssertTrue(FileSearch.matcher("config")("wp-Config.php"))
        XCTAssertFalse(FileSearch.matcher("config")("index.php"))
    }

    func testLocalAndRemoteSearchAgree() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ferry-search-\(UUID().uuidString)").path
        try fm.createDirectory(atPath: root + "/wp-content/plugins/x", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: root + "/node_modules/pkg", withIntermediateDirectories: true)
        try "<?php wp_mail();".write(toFile: root + "/wp-content/plugins/x/mailer.php", atomically: true, encoding: .utf8)
        try "nothing".write(toFile: root + "/index.php", atomically: true, encoding: .utf8)
        try "x".write(toFile: root + "/node_modules/pkg/mailer.php", atomically: true, encoding: .utf8)
        defer { try? fm.removeItem(atPath: root) }

        var local: [SearchHit] = []
        try FileSearch.searchLocal(root: root, query: "*.php", exclude: ["node_modules"]) { local += $0.hits }
        XCTAssertEqual(Set(local.map(\.name)), ["mailer.php", "index.php"])

        let conn = SFTPConnection(executable: "/usr/libexec/sftp-server", arguments: [])
        try await conn.start()
        defer { conn.close() }
        let collected = LockedHits()
        try await FileSearch.searchRemote(conn, root: root, query: "*.php", exclude: ["node_modules"]) { collected.add($0.hits) }
        XCTAssertEqual(Set(collected.all.map(\.path)), Set(local.map(\.path)))

        // Content search runs grep; check it locally with the same arguments.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/grep")
        p.arguments = FileSearch.grepArguments(root: root, text: "WP_MAIL", exclude: ["node_modules"])
        let pipe = Pipe()
        p.standardOutput = pipe
        try p.run()
        p.waitUntilExit()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(out.split(separator: "\n").map { ($0 as NSString).lastPathComponent }, ["mailer.php"])
    }
}

final class LockedHits: @unchecked Sendable {
    private let lock = NSLock()
    private var hits: [SearchHit] = []
    func add(_ h: [SearchHit]) { lock.withLock { hits += h } }
    var all: [SearchHit] { lock.withLock { hits } }
}

final class UpdateFeedTests: XCTestCase {
    func testVersionCompare() {
        XCTAssertTrue(UpdateFeed.isNewer("0.10.0", than: "0.9.3"))
        XCTAssertTrue(UpdateFeed.isNewer("1.0", than: "0.99.99"))
        XCTAssertFalse(UpdateFeed.isNewer("0.2.0", than: "0.2"))
        XCTAssertFalse(UpdateFeed.isNewer("0.1.9", than: "0.2.0"))
    }

    func testDecode() throws {
        let json = #"{"version":"0.3.0","url":"https://example.com/Ferry-0.3.0.zip","sha256":"abc","notes":"Search"}"#
        let f = try JSONDecoder().decode(UpdateFeed.self, from: Data(json.utf8))
        XCTAssertEqual(f.version, "0.3.0")
        XCTAssertNil(f.minimumSystemVersion)
    }
}

final class SecurityTests: XCTestCase {
    func testUnsafeNamesRejected() {
        for bad in ["", ".", "..", "../x", "a/b", "x\u{0}y", "line\nbreak"] {
            XCTAssertFalse(SFTPConnection.isSafeName(bad), bad)
        }
        for good in [".htaccess", "wp-config.php", "résumé.pdf", "a b.txt"] {
            XCTAssertTrue(SFTPConnection.isSafeName(good), good)
        }
    }

    func testTargetValidation() {
        XCTAssertNil(SSHTarget.parse("-oProxyCommand=touch /tmp/x"))
        XCTAssertNil(SSHTarget.parse("host;rm -rf ~"))
        XCTAssertFalse(SSHTarget(host: "ok.com", user: "-oProxyCommand=x").isValid)
        XCTAssertFalse(SSHTarget(host: "ok.com", identityFile: "-oX").isValid)
        XCTAssertFalse(SSHTarget(host: "ok.com", port: 70000).isValid)
        XCTAssertTrue(SSHTarget(host: "web-1.example-tailnet.ts.net", user: "deploy_user", port: 22).isValid)
        XCTAssertTrue(SSHTarget(host: "1.2.3.4", user: "bob@example.com").isValid)
        XCTAssertTrue(SSHTarget(host: "fe80::1%en0").isValid)
    }

    func testHardenedOptionsNeverForward() {
        let a = SSHCommand.baseOptions(for: SSHTarget(host: "example.invalid"), multiplex: false)
        XCTAssertTrue(a.contains("-a") && a.contains("-x") && a.contains("ClearAllForwardings=yes"))
    }

    func testDownloadDoesNotFollowSymlink() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("ferry-sec-\(UUID().uuidString)").path
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: dir) }
        try "secret".write(toFile: dir + "/victim", atomically: true, encoding: .utf8)
        try "payload".write(toFile: dir + "/src", atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(atPath: dir + "/dst", withDestinationPath: dir + "/victim")
        let conn = SFTPConnection(executable: "/usr/libexec/sftp-server", arguments: [])
        try await conn.start()
        defer { conn.close() }
        try await conn.download(remote: dir + "/src", to: URL(fileURLWithPath: dir + "/dst")) { _ in }
        XCTAssertEqual(try String(contentsOfFile: dir + "/victim", encoding: .utf8), "secret")
        XCTAssertEqual(try String(contentsOfFile: dir + "/dst", encoding: .utf8), "payload")
    }
}
