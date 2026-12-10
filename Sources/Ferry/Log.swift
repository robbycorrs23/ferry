import AppKit
import FerryCore

/// The app's activity log (see `ActivityLog`). Use a short category per area, e.g.
/// `flog.info("drop", "…")`. Never log passwords, tokens or file contents.
let flog: ActivityLog = {
    let env = ProcessInfo.processInfo.environment
    let dir: URL
    if let custom = env["FERRY_LOG_DIR"], !custom.isEmpty {
        dir = URL(fileURLWithPath: custom, isDirectory: true)
    } else if env["FERRY_SELFTEST"] != nil {
        // Keep self-test runs out of the real log.
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("FerrySelfTestLogs", isDirectory: true)
    } else {
        dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Ferry", isDirectory: true)
    }
    return ActivityLog(directory: dir, retentionDays: { LogSettings.retentionDays })
}()

enum LogSettings {
    static let retentionKey = "logRetentionDays"

    static var retentionDays: Int {
        let v = UserDefaults.standard.integer(forKey: retentionKey)
        return v > 0 ? v : ActivityLog.defaultRetentionDays
    }

    @MainActor static func revealInFinder() {
        flog.flush()
        let today = flog.currentFile
        if FileManager.default.fileExists(atPath: today.path) {
            NSWorkspace.shared.activateFileViewerSelecting([today])
        } else {
            try? FileManager.default.createDirectory(at: flog.directory, withIntermediateDirectories: true)
            NSWorkspace.shared.open(flog.directory)
        }
    }

    /// Opens today's log in Console, which follows new lines as they're written.
    @MainActor static func openToday() {
        flog.flush()
        let url = flog.currentFile
        guard FileManager.default.fileExists(atPath: url.path) else { revealInFinder(); return }
        let console = URL(fileURLWithPath: "/System/Applications/Utilities/Console.app")
        if FileManager.default.fileExists(atPath: console.path) {
            NSWorkspace.shared.open([url], withApplicationAt: console, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    /// Copies the most recent lines, ready to paste into a chat or bug report.
    @MainActor static func copyRecent(lines: Int = 300) {
        let text = flog.recentLines(lines).joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        AppModel.shared.toast("Copied the last \(min(lines, text.split(separator: "\n").count)) log lines", systemImage: "doc.on.clipboard")
    }
}

// MARK: Short descriptions for log lines

extension PaneLocation {
    var logName: String { server.map { "\($0.name) [\($0.address)]" } ?? "This Mac" }
}

extension PaneModel {
    var logName: String { "\(side.rawValue) pane (\(location.logName):\(path))" }
}

extension TransferJob.State {
    var logName: String {
        switch self {
        case .queued: return "queued"
        case .preparing: return "preparing"
        case .running: return "running"
        case .paused: return "paused"
        case .completed: return "completed"
        case .cancelled: return "cancelled"
        case let .failed(m): return "FAILED (\(m))"
        }
    }
}

extension TransferJob {
    var logName: String {
        let arrow = direction == .upload ? "upload to \(server.name):\(destinationDir)" : "download from \(server.name) to \(destinationDir)"
        return "\"\(title)\" (\(arrow))"
    }
}

func plural(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }
