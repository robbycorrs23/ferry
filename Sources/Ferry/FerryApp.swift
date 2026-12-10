import SwiftUI
import AppKit
import Quartz

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Running unbundled (swift run) still needs a Dock icon and menu bar.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        let info = Bundle.main.infoDictionary ?? [:]
        flog.info("app", "Ferry \(info["CFBundleShortVersionString"] as? String ?? "dev") (\(info["CFBundleVersion"] as? String ?? "?")) started on macOS \(ProcessInfo.processInfo.operatingSystemVersionString); keeping logs for \(LogSettings.retentionDays) days")
        MainActor.assumeIsolated {
            AppModel.cleanScratch()
            AppModel.wipeLocalCopies()
            ConnectionPool.closeAllMasters()
            AskPassBroker.shared.start()
            #if DEBUG
            DebugSnapshot.scheduleIfRequested()
            SelfTest.runIfRequested()
            #endif
            Updater.shared.checkOnLaunch()
        }
    }

    // Quick Look asks the responder chain (which ends at the app delegate) who controls the panel.
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = QuickLookController.shared
            panel.delegate = QuickLookController.shared
        }
    }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {}

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let model = MainActor.assumeIsolated { AppModel.shared }
        let editing = MainActor.assumeIsolated { model.edits.sessions.count }
        if editing > 0 {
            let a = NSAlert()
            a.messageText = "\(editing) file\(editing == 1 ? " is" : "s are") open for editing"
            a.informativeText = "Saves made after Ferry quits won't be uploaded, and Ferry deletes its local copies when it quits. Save your work first."
            a.addButton(withTitle: "Quit")
            a.addButton(withTitle: "Cancel")
            if a.runModal() != .alertFirstButtonReturn { return .terminateCancel }
        }
        let busy = MainActor.assumeIsolated { model.transfers.jobs.contains { $0.state == .running || $0.state == .preparing } }
        guard busy else { return .terminateNow }
        let a = NSAlert()
        a.messageText = "Transfers are still running"
        a.informativeText = "Quitting now stops them. Unfinished files can be resumed only while Ferry is open."
        a.addButton(withTitle: "Quit Anyway")
        a.addButton(withTitle: "Cancel")
        return a.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        flog.info("app", "Ferry quitting")
        defer { flog.flush() }
        MainActor.assumeIsolated {
            AppModel.shared.pool.closeAll()
            AppModel.wipeLocalCopies()
            AppModel.cleanScratch()
            AskPassBroker.shared.stop()
        }
    }
}

struct FerryApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @State private var model = AppModel.shared

    var body: some Scene {
        Window("Ferry", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 900, minHeight: 520)
        }
        .defaultSize(width: 1280, height: 780)
        .commands { FerryCommands(model: model) }

        Settings {
            SettingsView()
                .environment(model)
        }
    }
}

struct FerryCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") { Task { await Updater.shared.check(userInitiated: true) } }
        }
        CommandGroup(replacing: .newItem) {
            Button("Add Server…") { model.showingAddServer = true }
                .keyboardShortcut("n", modifiers: [.command])
            Button("Add Several Servers…") { model.showingBulkAdd = true }
                .keyboardShortcut("n", modifiers: [.command, .option])
            Divider()
            Button("New Folder") { NotificationCenter.default.post(name: .ferryNewFolder, object: model.activeSide.rawValue) }
                .keyboardShortcut("n", modifiers: [.command, .shift])
        }
        CommandMenu("Go") {
            Button("Back") { model.activePane.goBack() }.keyboardShortcut("[", modifiers: .command)
            Button("Forward") { model.activePane.goForward() }.keyboardShortcut("]", modifiers: .command)
            Button("Enclosing Folder") { model.activePane.goUp() }.keyboardShortcut(.upArrow, modifiers: .command)
            Button("Home") { model.activePane.goHome() }.keyboardShortcut("h", modifiers: [.command, .shift])
            Button("Find…") { model.beginSearch() }
                .keyboardShortcut("f", modifiers: .command)
            Button("Quick Look") { QuickLookController.shared.toggle(app: model) }
                .keyboardShortcut("y", modifiers: .command)
            Divider()
            Button("Go to Folder…") { NotificationCenter.default.post(name: .ferryGoTo, object: model.activeSide.rawValue) }
                .keyboardShortcut("g", modifiers: [.command, .shift])
            Divider()
            Button("Refresh") { model.activePane.reload() }.keyboardShortcut("r", modifiers: .command)
            Button("Switch Pane") { model.activeSide = model.activeSide == .left ? .right : .left }
                .keyboardShortcut("\t", modifiers: .control)
            Divider()
            Button("Quick Connect…") { NotificationCenter.default.post(name: .ferryQuickConnect, object: nil) }
                .keyboardShortcut("k", modifiers: .command)
        }
        CommandMenu("Transfer") {
            Button("Copy to Other Pane") { model.copySelectionToOtherPane() }
                .keyboardShortcut("c", modifiers: [.command, .shift])
            Divider()
            Button(model.compareMode ? "Stop Comparing" : "Compare Panes") { model.compareMode.toggle() }
                .keyboardShortcut("k", modifiers: [.command, .shift])
            Button("Select Changed Files") { model.selectChanges(in: model.activeSide) }
                .disabled(!model.compareMode)
            Button("Sync Folders…") { model.beginSync() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
            Divider()
            Button(model.transfers.isPaused ? "Resume All Transfers" : "Pause All Transfers") {
                model.transfers.setPaused(!model.transfers.isPaused)
            }
            .keyboardShortcut("p", modifiers: [.command, .shift])
            Button(model.showTransfers ? "Hide Transfers" : "Show Transfers") { model.showTransfers.toggle() }
                .keyboardShortcut("t", modifiers: .command)
            Button("Clear Finished Transfers") { model.transfers.clearFinished() }
        }
        CommandGroup(after: .help) {
            Divider()
            Button("Open Activity Log") { LogSettings.openToday() }
            Button("Show Activity Logs in Finder") { LogSettings.revealInFinder() }
            Button("Copy Recent Activity") { LogSettings.copyRecent() }
        }
    }
}

extension Notification.Name {
    static let ferryNewFolder = Notification.Name("ferryNewFolder")
    static let ferryGoTo = Notification.Name("ferryGoTo")
    static let ferryQuickConnect = Notification.Name("ferryQuickConnect")
}
