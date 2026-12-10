import Foundation
import os

/// Ferry's activity log: one plain-text file per day in `~/Library/Logs/Ferry`, for troubleshooting.
///
///     2026-12-10 14:03:22.120  INFO   [drop] Drop on right pane (web-1:/var/www): 2 providers…
///
/// Files older than the retention period are deleted at launch and whenever the day changes.
/// Each line is also sent to the unified log (subsystem `com.didit.ferry`), so Console.app shows it too.
/// Never pass passwords, tokens or file contents to it: it's meant to be safe to send to a coworker.
public final class ActivityLog: @unchecked Sendable {
    public enum Level: String, Sendable { case info = "INFO", warn = "WARN", error = "ERROR" }

    public static let defaultRetentionDays = 14
    public static let retentionChoices = [3, 7, 14, 30, 90]
    /// One day's file stops growing past this, so a runaway loop can't fill the disk.
    public static let maxBytesPerDay: UInt64 = 25_000_000

    public let directory: URL
    private let queue = DispatchQueue(label: "com.didit.ferry.activity-log")
    private let now: @Sendable () -> Date
    private let retention: @Sendable () -> Int
    private let osLog = Logger(subsystem: "com.didit.ferry", category: "activity")

    private var handle: FileHandle?
    private var openDay: String?
    private var bytesToday: UInt64 = 0
    private var capped = false

    public init(directory: URL,
                retentionDays: @escaping @Sendable () -> Int = { ActivityLog.defaultRetentionDays },
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.retention = retentionDays
        self.now = now
    }

    deinit { try? handle?.close() }

    // MARK: Writing

    public func info(_ category: String, _ message: @autoclosure () -> String) { write(.info, category, message()) }
    public func warn(_ category: String, _ message: @autoclosure () -> String) { write(.warn, category, message()) }
    public func error(_ category: String, _ message: @autoclosure () -> String) { write(.error, category, message()) }

    public func write(_ level: Level, _ category: String, _ message: String) {
        let date = now()
        let oneLine = message.replacingOccurrences(of: "\r\n", with: " ⏎ ").replacingOccurrences(of: "\n", with: " ⏎ ")
        switch level {
        case .info: osLog.info("[\(category, privacy: .public)] \(oneLine, privacy: .public)")
        case .warn: osLog.warning("[\(category, privacy: .public)] \(oneLine, privacy: .public)")
        case .error: osLog.error("[\(category, privacy: .public)] \(oneLine, privacy: .public)")
        }
        let line = "\(Self.stamp(date))  \(level.rawValue.padding(toLength: 5, withPad: " ", startingAt: 0))  [\(category)] \(oneLine)\n"
        queue.async { self.append(line, date: date) }
    }

    /// Waits until everything logged so far is on disk.
    public func flush() {
        queue.sync { try? handle?.synchronize() }
    }

    // MARK: Files

    /// Today's file (it may not exist yet if nothing has been logged).
    public var currentFile: URL { fileURL(for: Self.day(now())) }

    public func fileURL(for day: String) -> URL { directory.appendingPathComponent("Ferry-\(day).log") }

    /// All log files, newest first.
    public func files() -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { Self.dayFromFileName($0) != nil }.sorted(by: >).map { directory.appendingPathComponent($0) }
    }

    /// The last `maxLines` lines across the newest files, oldest first.
    public func recentLines(_ maxLines: Int) -> [String] {
        flush()
        var out: [String] = []
        for f in files() {
            guard let text = try? String(contentsOf: f, encoding: .utf8) else { continue }
            let lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            out.insert(contentsOf: lines.suffix(maxLines - out.count), at: 0)
            if out.count >= maxLines { break }
        }
        return out
    }

    /// Deletes files older than the retention period. Returns the names it removed.
    @discardableResult
    public func prune() -> [String] {
        queue.sync { pruneLocked(today: Self.day(now())) }
    }

    private func pruneLocked(today: String) -> [String] {
        let keep = max(1, retention())
        guard let todayDate = Self.dayFormatter.date(from: today),
              let cutoff = Calendar(identifier: .gregorian).date(byAdding: .day, value: -(keep - 1), to: todayDate) else { return [] }
        let cutoffDay = Self.dayFormatter.string(from: cutoff)
        var removed: [String] = []
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] {
            guard let d = Self.dayFromFileName(name), d < cutoffDay else { continue }
            if (try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))) != nil { removed.append(name) }
        }
        return removed
    }

    private func append(_ line: String, date: Date) {
        let day = Self.day(date)
        if day != openDay { openFile(day: day) }
        guard let handle, !capped else { return }
        var data = Data(line.utf8)
        if bytesToday + UInt64(data.count) > Self.maxBytesPerDay {
            capped = true
            data = Data("\(Self.stamp(date))  WARN   [log] Today's log reached \(Self.maxBytesPerDay / 1_000_000) MB; nothing more is written until tomorrow.\n".utf8)
        }
        do {
            try handle.write(contentsOf: data)
            bytesToday += UInt64(data.count)
        } catch {
            osLog.error("Couldn't write the activity log: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func openFile(day: String) {
        try? handle?.close()
        handle = nil
        openDay = day
        capped = false
        let fm = FileManager.default
        // Paths and server names are in here, so keep the folder private like Ferry's other caches.
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = fileURL(for: day)
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        handle = try? FileHandle(forWritingTo: url)
        bytesToday = (try? handle?.seekToEnd()) ?? 0
        capped = bytesToday >= Self.maxBytesPerDay
        let removed = pruneLocked(today: day)
        if !removed.isEmpty {
            let msg = "\(Self.stamp(now()))  INFO   [log] Deleted \(removed.count) log file\(removed.count == 1 ? "" : "s") older than \(max(1, retention())) days\n"
            try? handle?.write(contentsOf: Data(msg.utf8))
        }
    }

    // MARK: Formatting

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    static func day(_ d: Date) -> String { dayFormatter.string(from: d) }
    static func stamp(_ d: Date) -> String { stampFormatter.string(from: d) }

    /// "Ferry-2026-12-10.log" → "2026-12-10"
    static func dayFromFileName(_ name: String) -> String? {
        guard name.hasPrefix("Ferry-"), name.hasSuffix(".log") else { return nil }
        let d = String(name.dropFirst(6).dropLast(4))
        return dayFormatter.date(from: d) != nil && d.count == 10 ? d : nil
    }
}
