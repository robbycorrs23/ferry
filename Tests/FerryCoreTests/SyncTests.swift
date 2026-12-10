import XCTest
@testable import FerryCore

final class SyncPlannerTests: XCTestCase {
    func f(_ size: Int64, _ mtime: Int64) -> SyncEntry { SyncEntry(isDirectory: false, size: size, mtime: mtime) }
    let dir = SyncEntry(isDirectory: true, size: 0, mtime: 0)

    func testStatus() {
        XCTAssertEqual(SyncPlanner.status(f(1, 100), nil), .onlyHere)
        XCTAssertEqual(SyncPlanner.status(f(1, 100), f(1, 101)), .same)            // within tolerance
        XCTAssertEqual(SyncPlanner.status(f(1, 200), f(1, 100)), .newer)
        XCTAssertEqual(SyncPlanner.status(f(1, 100), f(1, 200)), .older)
        XCTAssertEqual(SyncPlanner.status(f(1, 100), f(2, 100)), .differs)
        XCTAssertEqual(SyncPlanner.status(f(1, 100), f(2, 900), compareDates: false), .differs)
        XCTAssertEqual(SyncPlanner.status(f(1, 100), f(1, 900), compareDates: false), .same)
        XCTAssertEqual(SyncPlanner.status(dir, dir), .same)
    }

    func testOneWayDefaults() {
        let left: SyncTree = ["a.txt": f(1, 100), "new.txt": f(5, 100), "changed.txt": f(2, 300),
                              "theirs.txt": f(3, 100), "d": dir, "d/x": f(7, 100)]
        let right: SyncTree = ["a.txt": f(1, 100), "changed.txt": f(1, 100), "theirs.txt": f(4, 500), "extra.txt": f(1, 1)]
        let plan = SyncPlanner.plan(left: left, right: right, options: SyncOptions())
        let byPath = Dictionary(uniqueKeysWithValues: plan.map { ($0.path, $0) })

        XCTAssertNil(byPath["a.txt"])
        XCTAssertEqual(byPath["new.txt"]?.kind, .copyToRight)
        XCTAssertEqual(byPath["changed.txt"]?.enabledByDefault, true)
        XCTAssertEqual(byPath["theirs.txt"]?.enabledByDefault, false, "destination newer: not overwritten by default")
        XCTAssertEqual(byPath["d"]?.isDirectory, true)
        XCTAssertEqual(byPath["d/x"]?.kind, .copyToRight)
        XCTAssertNil(byPath["extra.txt"], "no deletes unless asked")
        // Folders are created before their contents.
        XCTAssertLessThan(plan.firstIndex { $0.path == "d" }!, plan.firstIndex { $0.path == "d/x" }!)
    }

    func testDeleteExtrasCollapsesFolders() {
        var o = SyncOptions()
        o.deleteExtras = true
        let right: SyncTree = ["old": dir, "old/a": f(1, 1), "old/b": f(1, 1), "stale.txt": f(1, 1)]
        let plan = SyncPlanner.plan(left: [:], right: right, options: o)
        XCTAssertEqual(plan.map(\.path), ["old", "stale.txt"])
        XCTAssertTrue(plan.allSatisfy { $0.kind == .deleteRight })
    }

    func testRightToLeft() {
        var o = SyncOptions()
        o.direction = .rightToLeft
        o.deleteExtras = true
        let plan = SyncPlanner.plan(left: ["l.txt": f(1, 1)], right: ["r.txt": f(2, 2)], options: o)
        XCTAssertEqual(plan.first { $0.path == "r.txt" }?.kind, .copyToLeft)
        XCTAssertEqual(plan.first { $0.path == "l.txt" }?.kind, .deleteLeft)
    }

    func testBothWaysNewestWins() {
        var o = SyncOptions()
        o.direction = .both
        o.deleteExtras = true // ignored for two-way
        let left: SyncTree = ["a": f(1, 500), "b": f(1, 100), "onlyL": f(1, 1), "tie": f(1, 100)]
        let right: SyncTree = ["a": f(2, 100), "b": f(2, 500), "onlyR": f(1, 1), "tie": f(2, 100)]
        let plan = SyncPlanner.plan(left: left, right: right, options: o)
        let k = Dictionary(uniqueKeysWithValues: plan.map { ($0.path, $0) })
        XCTAssertEqual(k["a"]?.kind, .copyToRight)
        XCTAssertEqual(k["b"]?.kind, .copyToLeft)
        XCTAssertEqual(k["onlyL"]?.kind, .copyToRight)
        XCTAssertEqual(k["onlyR"]?.kind, .copyToLeft)
        XCTAssertEqual(k["tie"]?.enabledByDefault, false)
        XCTAssertFalse(plan.contains { $0.kind == .deleteLeft || $0.kind == .deleteRight })
    }

    func testOverwriteWhenNotOnlyNewer() {
        var o = SyncOptions()
        o.onlyNewer = false
        let plan = SyncPlanner.plan(left: ["x": f(1, 100)], right: ["x": f(2, 900)], options: o)
        XCTAssertEqual(plan.first?.enabledByDefault, true)
    }

    func testTypeMismatchNeedsConfirmation() {
        let plan = SyncPlanner.plan(left: ["x": f(1, 1)], right: ["x": dir], options: SyncOptions())
        XCTAssertEqual(plan.first?.enabledByDefault, false)
    }

    func testScannersAgree() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ferry-scan-\(UUID().uuidString)").path
        try fm.createDirectory(atPath: root + "/a/b", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: root + "/.git/objects", withIntermediateDirectories: true)
        try "1".write(toFile: root + "/top.txt", atomically: true, encoding: .utf8)
        try "22".write(toFile: root + "/a/b/deep.txt", atomically: true, encoding: .utf8)
        try "x".write(toFile: root + "/.git/HEAD", atomically: true, encoding: .utf8)
        try "x".write(toFile: root + "/.DS_Store", atomically: true, encoding: .utf8)
        defer { try? fm.removeItem(atPath: root) }

        let ex = TreeScanner.parsePatterns(".git, .DS_Store")
        let local = try TreeScanner.scanLocal(root, exclude: ex)
        XCTAssertEqual(Set(local.keys), ["top.txt", "a", "a/b", "a/b/deep.txt"])
        XCTAssertEqual(local["a/b/deep.txt"]?.size, 2)

        let conn = SFTPConnection(executable: "/usr/libexec/sftp-server", arguments: [])
        try await conn.start()
        defer { conn.close() }
        let remote = try await TreeScanner.scanRemote(conn, root, exclude: ex)
        XCTAssertEqual(remote, local)
    }
}
