import AppKit
import CryptoKit
import FerryCore

/// Checks a JSON feed for a newer Ferry, downloads it, verifies the checksum,
/// swaps the app bundle in place and relaunches.
@MainActor
final class Updater {
    static let shared = Updater()

    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// Feed location: Settings override, else the URL baked in at build time.
    var feedURL: URL? {
        let override = UserDefaults.standard.string(forKey: "updateFeedURL") ?? ""
        let built = Bundle.main.object(forInfoDictionaryKey: "FerryUpdateURL") as? String ?? ""
        let s = override.isEmpty ? built : override
        guard !s.isEmpty, !s.hasPrefix("__"), let url = URL(string: s), Self.allowedScheme(url) else { return nil }
        return url
    }

    /// Updates only travel over HTTPS (file:// is allowed in debug builds for testing).
    static func allowedScheme(_ url: URL) -> Bool {
        #if DEBUG
        if url.isFileURL { return true }
        #endif
        return url.scheme?.lowercased() == "https"
    }

    private(set) var checking = false

    func checkOnLaunch() {
        guard feedURL != nil, ProcessInfo.processInfo.environment["FERRY_SELFTEST"] == nil,
              UserDefaults.standard.object(forKey: "autoCheckUpdates") as? Bool ?? true else { return }
        let last = UserDefaults.standard.object(forKey: "lastUpdateCheck") as? Date ?? .distantPast
        guard Date().timeIntervalSince(last) > 6 * 3600 else { return }
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            await check(userInitiated: false)
        }
    }

    func fetchFeed() async throws -> UpdateFeed {
        guard let url = feedURL else { throw UpdateError("No update feed is configured.") }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.setValue("Ferry/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw UpdateError("The update server answered \(http.statusCode).")
        }
        return try JSONDecoder().decode(UpdateFeed.self, from: data)
    }

    func check(userInitiated: Bool) async {
        guard !checking else { return }
        guard feedURL != nil else {
            if userInitiated { info("Updates aren't set up for this copy of Ferry.", "Ask whoever shared Ferry for the update link, or add it in Settings → Updates.") }
            return
        }
        checking = true
        defer { checking = false }
        do {
            let feed = try await fetchFeed()
            flog.info("update", "Update check (\(userInitiated ? "manual" : "automatic")): latest \(feed.version), installed \(currentVersion)")
            UserDefaults.standard.set(Date(), forKey: "lastUpdateCheck")
            guard UpdateFeed.isNewer(feed.version, than: currentVersion) else {
                if userInitiated { info("Ferry is up to date", "You have the latest version (\(currentVersion)).") }
                return
            }
            if !userInitiated, UserDefaults.standard.string(forKey: "skippedVersion") == feed.version { return }
            if let min = feed.minimumSystemVersion, !systemAtLeast(min) {
                if userInitiated { info("Ferry \(feed.version) needs macOS \(min) or later", "") }
                return
            }
            offer(feed)
        } catch {
            flog.warn("update", "Update check failed: \(error.localizedDescription)")
            if userInitiated { info("Couldn't check for updates", error.localizedDescription) }
        }
    }

    private func systemAtLeast(_ v: String) -> Bool {
        let p = v.split(separator: ".").map { Int($0) ?? 0 }
        let os = OperatingSystemVersion(majorVersion: p.first ?? 0, minorVersion: p.count > 1 ? p[1] : 0, patchVersion: p.count > 2 ? p[2] : 0)
        return ProcessInfo.processInfo.isOperatingSystemAtLeast(os)
    }

    private func offer(_ feed: UpdateFeed) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Ferry \(feed.version) is available"
        a.informativeText = "You have \(currentVersion).\n\n" + (feed.notes ?? "")
        a.addButton(withTitle: "Install and Relaunch")
        a.addButton(withTitle: "Later")
        a.addButton(withTitle: "Skip This Version")
        switch a.runModal() {
        case .alertFirstButtonReturn:
            Task { await install(feed) }
        case .alertThirdButtonReturn:
            UserDefaults.standard.set(feed.version, forKey: "skippedVersion")
        default: break
        }
    }

    /// Downloads, verifies and unpacks the update. Returns the new Ferry.app (not yet installed).
    func prepare(_ feed: UpdateFeed) async throws -> URL {
        guard let url = URL(string: feed.url, relativeTo: feedURL)?.absoluteURL, Self.allowedScheme(url) else {
            throw UpdateError("The update link is invalid or isn't HTTPS.")
        }
        let (tmpFile, _) = try await URLSession.shared.download(from: url)
        let data = try Data(contentsOf: tmpFile, options: .mappedIfSafe)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == feed.sha256.lowercased() else {
            throw UpdateError("The download didn't match its checksum, so it wasn't installed.")
        }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("ferry-update-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let zip = work.appendingPathComponent("update.zip")
        try FileManager.default.moveItem(at: tmpFile, to: zip)
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", zip.path, work.path]
        try unzip.run()
        unzip.waitUntilExit()
        let app = work.appendingPathComponent("Ferry.app")
        guard unzip.terminationStatus == 0,
              let b = Bundle(url: app), b.bundleIdentifier == Bundle.main.bundleIdentifier ?? "com.didit.ferry" else {
            throw UpdateError("The download didn't contain a valid Ferry.app.")
        }
        try CodeSignature.verifyUpdate(app)
        return app
    }

    private func install(_ feed: UpdateFeed) async {
        let current = Bundle.main.bundleURL
        guard current.pathExtension == "app" else {
            info("Can't update a development build", "Build a new copy with scripts/build-app.sh instead.")
            return
        }
        guard FileManager.default.isWritableFile(atPath: current.deletingLastPathComponent().path) else {
            info("Can't update Ferry here", "Ferry doesn't have permission to replace itself in \(current.deletingLastPathComponent().path). Download the new version manually.")
            return
        }
        AppModel.shared.toast("Downloading Ferry \(feed.version)…", systemImage: "arrow.down.circle")
        do {
            let newApp = try await prepare(feed)
            _ = try FileManager.default.replaceItemAt(current, withItemAt: newApp)
            flog.info("update", "Installed Ferry \(feed.version); relaunching")
            flog.flush()
            relaunch(current)
        } catch {
            flog.error("update", "Update to \(feed.version) failed: \(error.localizedDescription)")
            info("Update failed", error.localizedDescription)
        }
    }

    private func relaunch(_ app: URL) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1; /usr/bin/open \(SSHCommand.shellQuote(app.path))"]
        try? p.run()
        NSApp.terminate(nil)
    }

    private func info(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }
}

struct UpdateError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}
