import SwiftUI
import UniformTypeIdentifiers
import FerryCore

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("editorPath") private var editorPath: String = EditorChoice.defaultPath
    @AppStorage("maxConcurrentTransfers") private var maxConcurrent: Int = 3
    @AppStorage("showHiddenFiles") private var showHidden = false
    @AppStorage("preserveDates") private var preserveDates = true
    @AppStorage("markDownloads") private var markDownloads = true
    @AppStorage("autoCheckUpdates") private var autoCheckUpdates = true
    @AppStorage("updateFeedURL") private var updateFeedURL = ""
    @AppStorage(LogSettings.retentionKey) private var logDays = ActivityLog.defaultRetentionDays
    private var builtInFeed: String {
        let s = Bundle.main.object(forInfoDictionaryKey: "FerryUpdateURL") as? String ?? ""
        return s.hasPrefix("__") ? "" : s
    }

    var body: some View {
        Form {
            Section("Opening files") {
                Picker("Double-click opens files in", selection: $editorPath) {
                    Text("Default app for the file type").tag("")
                    ForEach(EditorChoice.installed, id: \.path) { e in
                        Text(e.name).tag(e.path)
                    }
                    if !editorPath.isEmpty && !EditorChoice.installed.contains(where: { $0.path == editorPath }) {
                        Text(EditorChoice.displayName(for: editorPath)).tag(editorPath)
                    }
                }
                Button("Choose Another App…") { chooseApp() }
                Text("Remote files are downloaded, opened in this app, and uploaded back each time you save.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Transfers") {
                Toggle("Mark downloaded files as coming from the internet", isOn: $markDownloads)
                Text("macOS then asks before running a downloaded app or script, as it does for browser downloads. Recommended.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Keep modification dates when copying", isOn: $preserveDates)
                Text("Needed for Compare and Sync to tell which copy is newer.")
                    .font(.caption).foregroundStyle(.secondary)
                Stepper("Run up to \(maxConcurrent) transfer\(maxConcurrent == 1 ? "" : "s") at once",
                        value: $maxConcurrent, in: 1...8)
                    .onChange(of: maxConcurrent) { _, _ in model.transfers.schedule() }
            }

            Section("Browsing") {
                Toggle("Show hidden files in new panes", isOn: $showHidden)
            }

            Section("Updates") {
                Toggle("Check for updates automatically", isOn: $autoCheckUpdates)
                TextField("Update link", text: $updateFeedURL, prompt: Text(builtInFeed.isEmpty ? "https://…/latest.json" : builtInFeed))
                HStack {
                    Spacer()
                    Button("Check Now") { Task { await Updater.shared.check(userInitiated: true) } }
                }
            }

            Section("Activity log") {
                Picker("Keep the activity log for", selection: $logDays) {
                    ForEach(ActivityLog.retentionChoices, id: \.self) { Text("\($0) days").tag($0) }
                }
                .onChange(of: logDays) { _, d in
                    flog.info("log", "Keeping logs for \(d) days")
                    DispatchQueue.global(qos: .utility).async { flog.prune() }
                }
                Text("Ferry records what you do and what happens (connections, drops, transfers, errors) in ~/Library/Logs/Ferry, one file per day. It never records passwords or file contents. Help → Copy Recent Activity puts the latest entries on the clipboard to send along with a problem.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Show in Finder") { LogSettings.revealInFinder() }
                    Button("Open Today's Log") { LogSettings.openToday() }
                }
            }

            Section("Maintenance") {
                HStack {
                    Text("Local copies of edited and previewed files (also deleted when Ferry quits)")
                    Spacer()
                    Button("Clear") {
                        model.edits.stopAll()
                        AppModel.wipeLocalCopies()
                    }
                }
                HStack {
                    Text("Open connections")
                    Spacer()
                    Button("Disconnect All") { model.pool.closeAll() }
                }
            }

            Section {
                HStack {
                    Text("Ferry \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev")")
                    Spacer()
                    Text("Uses your Mac's ssh, ~/.ssh/config and keys.").foregroundStyle(.secondary)
                }
                .font(.caption)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.message = "Choose the app that should open files"
        if panel.runModal() == .OK, let url = panel.url { editorPath = url.path }
    }
}
