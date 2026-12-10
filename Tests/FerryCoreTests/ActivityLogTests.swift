import XCTest
@testable import FerryCore

final class ActivityLogTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ferry-log-\(UUID().uuidString)")
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private final class Clock: @unchecked Sendable { var date: Date; init(_ d: Date) { date = d } }

    private func date(_ s: String) -> Date {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.date(from: s)!
    }

    func testWritesOneLinePerEntryWithLevelAndCategory() throws {
        let log = ActivityLog(directory: dir, now: { [d = date("2026-12-10 09:30")] in d })
        log.info("drop", "Dropped 2 files")
        log.error("transfer", "Failed:\nPermission denied")
        log.flush()
        let text = try String(contentsOf: dir.appendingPathComponent("Ferry-2026-12-10.log"), encoding: .utf8)
        let lines = text.split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[0].contains("INFO   [drop] Dropped 2 files"))
        XCTAssertTrue(lines[1].contains("ERROR  [transfer] Failed: ⏎ Permission denied"), "newlines are folded so one entry stays one line")
        let mode = try FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o700)
    }

    func testRollsOverToANewFileEachDay() {
        let clock = Clock(date("2026-12-09 23:59"))
        let log = ActivityLog(directory: dir, now: { clock.date })
        log.info("a", "late")
        clock.date = date("2026-12-10 00:01")
        log.info("a", "early")
        log.flush()
        XCTAssertEqual(log.files().map(\.lastPathComponent), ["Ferry-2026-12-10.log", "Ferry-2026-12-09.log"])
        XCTAssertEqual(log.recentLines(10).count, 2)
        XCTAssertTrue(log.recentLines(10).last!.contains("early"))
    }

    func testDeletesFilesOlderThanRetention() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for day in ["2026-11-01", "2026-12-03", "2026-12-04", "2026-12-09"] {
            FileManager.default.createFile(atPath: dir.appendingPathComponent("Ferry-\(day).log").path, contents: Data("x\n".utf8))
        }
        FileManager.default.createFile(atPath: dir.appendingPathComponent("notes.txt").path, contents: Data())
        let log = ActivityLog(directory: dir, retentionDays: { 7 }, now: { [d = date("2026-12-10 12:00")] in d })
        let removed = log.prune()
        // Keeping 7 days means today plus the 6 before it: 12-04 … 12-10.
        XCTAssertEqual(Set(removed), ["Ferry-2026-11-01.log", "Ferry-2026-12-03.log"])
        XCTAssertEqual(log.files().map(\.lastPathComponent), ["Ferry-2026-12-09.log", "Ferry-2026-12-04.log"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("notes.txt").path), "only Ferry's own logs are touched")
    }

    func testRecentLinesSpansFiles() {
        let clock = Clock(date("2026-12-09 10:00"))
        let log = ActivityLog(directory: dir, now: { clock.date })
        for i in 0..<5 { log.info("t", "old \(i)") }
        clock.date = date("2026-12-10 10:00")
        for i in 0..<3 { log.info("t", "new \(i)") }
        let lines = log.recentLines(4)
        XCTAssertEqual(lines.count, 4)
        XCTAssertTrue(lines[0].contains("old 4"))
        XCTAssertTrue(lines[3].contains("new 2"))
    }

    func testIgnoresUnrelatedFileNames() {
        XCTAssertEqual(ActivityLog.dayFromFileName("Ferry-2026-12-10.log"), "2026-12-10")
        XCTAssertNil(ActivityLog.dayFromFileName("Ferry-latest.log"))
        XCTAssertNil(ActivityLog.dayFromFileName("Other-2026-12-10.log"))
    }
}
