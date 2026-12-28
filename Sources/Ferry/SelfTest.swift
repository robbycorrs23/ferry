#if DEBUG
import AppKit
import CryptoKit
import UniformTypeIdentifiers
import FerryCore

/// End-to-end check of the real app logic (panes, transfer queue, pause/resume,
/// edit-and-upload, server-to-server relay) against the local sftp-server binary.
/// Run with: FERRY_SELFTEST=1 .build/debug/Ferry
@MainActor
enum SelfTest {
    private static var failures = 0

    static func runIfRequested() {
        guard ProcessInfo.processInfo.environment["FERRY_SELFTEST"] == "1" else { return }
        Task {
            let ok = await run()
            print(ok ? "SELFTEST PASS" : "SELFTEST FAIL (\(failures) failures)")
            fflush(stdout)
            exit(ok ? 0 : 1)
        }
    }

    private static func check(_ cond: Bool, _ msg: String) {
        print((cond ? "  ok    " : "  FAIL  ") + msg)
        fflush(stdout)
        if !cond { failures += 1 }
    }

    private static func wait(_ timeout: Double = 30, _ cond: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if cond() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return cond()
    }

    private static func real(_ p: String) -> String {
        guard let r = realpath(p, nil) else { return p }
        defer { free(r) }
        return String(cString: r)
    }

    private static func same(_ a: String, _ b: String) -> Bool {
        FileManager.default.contentsEqual(atPath: a, andPath: b)
    }

    /// Runs a throwaway sshd on localhost (as this user) so real ssh drives the askpass flow.
    private static func testBroker(root: String) async {
        let fm = FileManager.default
        let dir = root + "/sshd"
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let keygen = Process()
        keygen.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        keygen.arguments = ["-q", "-t", "ed25519", "-N", "", "-f", dir + "/hostkey"]
        try? keygen.run(); keygen.waitUntilExit()
        let port = Int.random(in: 40000...49000)
        let cfg = "Port \(port)\nListenAddress 127.0.0.1\nHostKey \(dir)/hostkey\nUsePAM no\nPidFile none\nStrictModes no\nPasswordAuthentication yes\nKbdInteractiveAuthentication no\nPubkeyAuthentication no\n"
        try? cfg.write(toFile: dir + "/sshd_config", atomically: true, encoding: .utf8)
        let sshd = Process()
        sshd.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
        sshd.arguments = ["-D", "-e", "-f", dir + "/sshd_config"]
        sshd.standardError = FileHandle.nullDevice
        do { try sshd.run() } catch { print("  (skipped: can't start sshd: \(error))"); return }
        defer { sshd.terminate() }
        try? await Task.sleep(nanoseconds: 700_000_000)

        let server = Server(id: "selftest-broker", name: "Broker Test", target: SSHTarget(host: "127.0.0.1", port: port),
                            initialPath: nil, group: nil, source: .custom)
        Keychain.setPassword("stored-secret", for: server.id)
        defer { Keychain.deletePassword(for: server.id) }
        let broker = AskPassBroker.shared
        var prompts: [String] = []
        broker.autoAnswer = { p in prompts.append(p); return p.lowercased().contains("continue connecting") ? "yes" : nil }
        defer { broker.autoAnswer = nil }

        // 1) A program that isn't ssh runs the helper with a valid token: must get nothing.
        let env = ConnectionPool.environment(for: server)
        let direct = Process()
        direct.executableURL = URL(fileURLWithPath: Bundle.main.executablePath!)
        direct.arguments = ["root@127.0.0.1's password:"]
        direct.environment = env
        let out = Pipe()
        direct.standardOutput = out
        try? direct.run(); direct.waitUntilExit()
        let leaked = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        check(direct.terminationStatus != 0 && !leaked.contains("stored-secret"), "helper run directly (not by ssh) gets no password")
        check(broker.log.last?.rejected == true, "broker rejected the impostor")

        // 2) Real ssh: host key prompt, then the stored password is supplied exactly once.
        let before = broker.log.count
        let ssh = Process()
        ssh.executableURL = URL(fileURLWithPath: SSHCommand.sshPath)
        ssh.arguments = ["-F", "/dev/null", "-o", "UserKnownHostsFile=\(dir)/known_hosts", "-o", "StrictHostKeyChecking=ask",
                         "-o", "PreferredAuthentications=password", "-o", "NumberOfPasswordPrompts=2",
                         "-p", String(port), "127.0.0.1", "true"]
        ssh.environment = ConnectionPool.environment(for: server)
        ssh.standardError = FileHandle.nullDevice
        ssh.standardOutput = FileHandle.nullDevice
        try? ssh.run()
        _ = await wait(20) { !ssh.isRunning }
        let seen = Array(broker.log.dropFirst(before))
        check(prompts.contains { $0.contains("fingerprint") }, "host key question reached Ferry with the fingerprint")
        check(seen.filter { $0.prompt.lowercased().contains("password") && $0.answered }.count == 1,
              "stored password supplied once, then Ferry asks instead of retrying it (\(seen.map { "\($0.answered)" }))")
        check(!seen.contains { $0.rejected }, "genuine ssh requests were not rejected")
    }

    /// Stands in for the window server's half of a drag, so the real table and the real drop target can be tested.
    @MainActor private final class FakeDrag: NSObject, NSDraggingInfo {
        let draggingPasteboard: NSPasteboard
        let draggingLocation: NSPoint
        let draggingDestinationWindow: NSWindow?
        let draggingSource: Any?
        init(_ pb: NSPasteboard, at p: NSPoint, in w: NSWindow, source: Any?) {
            draggingPasteboard = pb; draggingLocation = p; draggingDestinationWindow = w; draggingSource = source
        }
        var draggingSourceOperationMask: NSDragOperation { [.copy, .generic] }
        var draggedImageLocation: NSPoint { draggingLocation }
        var draggedImage: NSImage? { nil }
        let draggingSequenceNumber = Int.random(in: 1000...999_999)
        var draggingFormation: NSDraggingFormation = .default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }
        func slideDraggedImage(to screenPoint: NSPoint) {}
        func resetSpringLoading() {}
        func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes: [AnyClass],
                                    searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                    using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    }

    private static func views<T: NSView>(_ type: T.Type, in v: NSView) -> [T] {
        (v as? T).map { [$0] } ?? v.subviews.flatMap { views(type, in: $0) }
    }

    private static func views(under p: NSPoint, in v: NSView) -> [NSView] {
        v.subviews.reversed().flatMap { views(under: p, in: $0) } + (v.convert(v.bounds, to: nil).contains(p) ? [v] : [])
    }

    /// The main window and its two file lists, left pane first.
    private static func fileTables() -> (NSWindow, [NSTableView])? {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.frame.width > 400 && !$0.isSheet }),
              let content = window.contentView else { print("  no window"); return nil }
        let tables = views(NSTableView.self, in: content).filter { $0.numberOfColumns >= 4 }
            .sorted { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX }
        guard tables.count == 2 else { print("  expected 2 file tables, found \(tables.count)"); return nil }
        return (window, tables)
    }

    /// Drags `names` from one pane's table to the other pane. Returns false if the drop was refused.
    private static func dragRows(_ names: [String], from src: PaneModel, to dst: PaneModel) -> Bool {
        guard let (window, tables) = fileTables() else { return false }
        let from = tables[src.side == .left ? 0 : 1], to = tables[dst.side == .left ? 0 : 1]
        let rows = names.compactMap { n in src.displayed.firstIndex { $0.name == n } }
        let writers = rows.compactMap { row -> NSPasteboardWriting? in
            // SwiftUI's Table is an outline view underneath.
            guard let o = from as? NSOutlineView, let item = o.item(atRow: row) else { return nil }
            return o.dataSource?.outlineView?(o, pasteboardWriterForItem: item)
        }
        guard writers.count == names.count else { print("  table offered \(writers.count) drag items"); return false }
        let pb = NSPasteboard(name: .init("ferry-selftest-drag"))
        pb.clearContents()
        pb.writeObjects(writers)
        return drop(pb, on: to, in: window, source: from)
    }

    /// Drops a file the way Finder does: a plain file URL on the pasteboard.
    private static func dragFromFinder(_ path: String, to dst: PaneModel) -> Bool {
        guard let (window, tables) = fileTables() else { return false }
        let pb = NSPasteboard(name: .init("ferry-selftest-drag"))
        pb.clearContents()
        pb.writeObjects([URL(fileURLWithPath: path) as NSURL])
        return drop(pb, on: tables[dst.side == .left ? 0 : 1], in: window, source: nil)
    }

    private static func drop(_ pb: NSPasteboard, on to: NSTableView, in window: NSWindow, source: Any?) -> Bool {
        guard let content = window.contentView else { return false }
        let visible = to.enclosingScrollView ?? to
        let r = visible.convert(visible.bounds, to: nil)
        let info = FakeDrag(pb, at: NSPoint(x: r.midX, y: r.midY), in: window, source: source)
        // Whichever view under the pointer takes drops for the pane, deepest first.
        let targets = views(under: info.draggingLocation, in: content.superview ?? content).filter { !$0.registeredDraggedTypes.isEmpty }
        for view in targets where view.draggingEntered(info) != [] {
            _ = view.draggingUpdated(info)
            guard view.prepareForDragOperation(info) else { return false }
            let ok = view.performDragOperation(info)
            view.concludeDragOperation(info)
            return ok
        }
        print("  nothing accepted the drag")
        return false
    }

    private static func testRowDrags(_ m: AppModel, local: String, remote: String, server a: Server) async {
        print("8c. Dragging rows between panes")
        defer {
            for d in [local, remote] { for n in ["drag me.php", "drag2.txt", "drag3.txt", "drag dir"] { try? FileManager.default.removeItem(atPath: d + "/" + n) } }
        }
        for n in ["drag me.php", "drag2.txt"] { try? "row \(n)".write(toFile: local + "/" + n, atomically: true, encoding: .utf8) }
        m.left.showLocal(path: local)
        m.right.connect(a, path: remote)
        _ = await wait { m.right.path == remote && !m.right.isConnecting && !m.right.isLoading }
        m.left.reload()
        _ = await wait { m.left.displayed.contains { $0.name == "drag2.txt" } }
        try? await Task.sleep(nanoseconds: 500_000_000) // let the tables draw
        m.toasts.removeAll()
        check(dragRows(["drag me.php"], from: m.left, to: m.right), "the server pane accepts a dragged local row")
        check(await wait(10) { (try? String(contentsOfFile: remote + "/drag me.php", encoding: .utf8)) == "row drag me.php" },
              "a local row dragged to the server pane uploads (\(m.toasts.last?.message ?? "no toast"))")
        check(await wait { m.right.items.contains { $0.name == "drag me.php" } }, "server pane shows the uploaded row")

        // Folders, and a server row going the other way.
        m.toasts.removeAll()
        try? FileManager.default.createDirectory(atPath: local + "/drag dir", withIntermediateDirectories: true)
        try? "inside".write(toFile: local + "/drag dir/in.txt", atomically: true, encoding: .utf8)
        m.left.reload()
        _ = await wait { m.left.displayed.contains { $0.name == "drag dir" } }
        try? await Task.sleep(nanoseconds: 300_000_000)
        _ = dragRows(["drag dir", "drag2.txt"], from: m.left, to: m.right)
        check(await wait(10) { FileManager.default.fileExists(atPath: remote + "/drag dir/in.txt") && FileManager.default.fileExists(atPath: remote + "/drag2.txt") },
              "a folder and a file dragged together both upload (\(m.toasts.last?.message ?? "no toast"))")
        try? "from server".write(toFile: remote + "/drag3.txt", atomically: true, encoding: .utf8)
        m.right.reload()
        _ = await wait { m.right.displayed.contains { $0.name == "drag3.txt" } }
        try? await Task.sleep(nanoseconds: 300_000_000)
        _ = dragRows(["drag3.txt"], from: m.right, to: m.left)
        check(await wait(10) { (try? String(contentsOfFile: local + "/drag3.txt", encoding: .utf8)) == "from server" },
              "a server row dragged to the Mac pane downloads")

        // The name-clash prompt, with the real alert.
        let target = remote + "/drag me.php"
        func content(_ p: String) -> String? { try? String(contentsOfFile: p, encoding: .utf8) }
        m.conflictOverride = nil
        defer { m.conflictOverride = .replace }

        try? "v2".write(toFile: local + "/drag me.php", atomically: true, encoding: .utf8)
        var alerts = answerAlerts(["Replace"])
        check(dragFromFinder(local + "/drag me.php", to: m.right), "the server pane accepts a file from Finder")
        check(await wait(10) { content(target) == "v2" }, "Replace at the prompt overwrites the server's file")
        check(alerts.shown == 1, "asked once (\(alerts.shown))")
        alerts.stop()

        try? "v3".write(toFile: local + "/drag me.php", atomically: true, encoding: .utf8)
        alerts = answerAlerts([nil, "Replace"])
        _ = dragFromFinder(local + "/drag me.php", to: m.right)
        check(await wait(10) { content(target) == "v3" }, "a prompt macOS closes by itself is asked again, not taken as Cancel")
        check(alerts.shown == 2, "asked twice (\(alerts.shown))")
        alerts.stop()

        try? "v4".write(toFile: local + "/drag me.php", atomically: true, encoding: .utf8)
        alerts = answerAlerts(["Cancel"])
        _ = dragFromFinder(local + "/drag me.php", to: m.right)
        _ = await wait(5) { alerts.shown > 0 }
        try? await Task.sleep(nanoseconds: 700_000_000)
        check(content(target) == "v3" && alerts.shown == 1, "a real Cancel still cancels, and isn't asked again")
        alerts.stop()

        m.toasts.removeAll()
        alerts = answerAlerts([nil])
        _ = dragFromFinder(local + "/drag me.php", to: m.right)
        check(await wait(10) { m.toasts.last?.message.contains("Nothing was copied") == true } && content(target) == "v3",
              "if the prompt never stays open, nothing is overwritten and Ferry says so (\(m.toasts.last?.message ?? "no toast"))")
        alerts.stop()

        m.toasts.removeAll()
        let blank = NSItemProvider()
        blank.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { done in done(Data(), nil); return nil }
        _ = m.handleDrop([blank], on: m.right)
        check(await wait(5) { m.toasts.last?.message.contains("⇧⌘C") == true },
              "a drop without a path explains what to do (\(m.toasts.last?.message ?? "no toast"))")
    }

    @MainActor private final class AlertAnswerer {
        var shown = 0
        var timer: Timer?
        func stop() { timer?.invalidate() }
    }

    /// Answers each alert in turn by clicking the named button; nil closes it the way macOS does, with no button
    /// clicked. The last answer repeats.
    private static func answerAlerts(_ answers: [String?]) -> AlertAnswerer {
        let a = AlertAnswerer()
        var openedAt: Date?
        let t = Timer(timeInterval: 0.02, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let w = NSApp.modalWindow, let v = w.contentView else { openedAt = nil; return }
                guard let opened = openedAt else { openedAt = Date(); return }
                let answer = answers[min(a.shown, answers.count - 1)]
                // A person takes a moment; macOS doesn't.
                if answer != nil && Date().timeIntervalSince(opened) < 0.5 { return }
                a.shown += 1
                openedAt = nil
                if let answer { views(NSButton.self, in: v).first { $0.title == answer }?.performClick(nil) } else { NSApp.abortModal() }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        a.timer = t
        return a
    }

    static func run() async -> Bool {
        let m = AppModel.shared
        let fm = FileManager.default
        m.conflictOverride = .replace

        let rootURL = fm.temporaryDirectory.appendingPathComponent("ferry-selftest-\(UUID().uuidString.prefix(8))")
        try? fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let root = real(rootURL.path)
        defer { try? fm.removeItem(atPath: root) }
        let local = root + "/local", remote = root + "/remote", dl = root + "/download", relayDst = root + "/relay"
        for d in [local, remote, dl, relayDst, local + "/site/css", local + "/site/empty"] {
            try? fm.createDirectory(atPath: d, withIntermediateDirectories: true)
        }
        try? "<?php echo 'hi';".write(toFile: local + "/site/index.php", atomically: true, encoding: .utf8)
        try? "body{}".write(toFile: local + "/site/css/style.css", atomically: true, encoding: .utf8)
        try? "RewriteEngine On".write(toFile: local + "/site/.htaccess", atomically: true, encoding: .utf8)
        try? "original".write(toFile: local + "/note.txt", atomically: true, encoding: .utf8)
        // A big file with non-zero content so a pause lands midway.
        let bigPath = local + "/big.bin"
        fm.createFile(atPath: bigPath, contents: nil)
        if let h = FileHandle(forWritingAtPath: bigPath) {
            let block = Data((0..<(4 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
            for _ in 0..<150 { h.write(block) } // 600 MB
            try? h.close()
        }

        let a = Server(id: "selftest-a", name: "Test A", target: SSHTarget(host: "ferry-selftest-a"),
                       initialPath: nil, group: nil, source: .custom)
        let b = Server(id: "selftest-b", name: "Test B", target: SSHTarget(host: "ferry-selftest-b"),
                       initialPath: nil, group: nil, source: .custom)

        print("1. Panes")
        m.left.showLocal(path: local)
        m.right.connect(a, path: remote)
        check(await wait { m.right.path == remote && !m.right.isConnecting && !m.right.isLoading && m.right.error == nil },
              "server pane connects and opens the start folder (\(m.right.path))")
        check(await wait { m.left.items.count == 3 }, "local pane lists files")

        print("2. Upload a folder")
        m.activeSide = .left
        m.left.selection = [local + "/site"]
        m.copySelectionToOtherPane()
        guard let up = m.transfers.jobs.first else { check(false, "upload job created"); return false }
        check(await wait { up.state == .completed }, "folder upload completes (state: \(up.state))")
        check(same(local + "/site", remote + "/site"), "uploaded folder is identical, including .htaccess and empty folder")
        check(await wait { m.right.items.contains { $0.name == "site" } }, "server pane refreshes after upload")

        print("3. Pause and resume")
        m.left.selection = [bigPath]
        m.copySelectionToOtherPane()
        let big = m.transfers.jobs.first!
        check(await wait { big.doneBytes > 30_000_000 }, "big upload makes progress")
        m.transfers.pause(big)
        let pausedAt = big.doneBytes
        check(big.state == .paused && pausedAt < big.totalBytes,
              "paused midway at \(Fmt.bytes(pausedAt)) of \(Fmt.bytes(big.totalBytes))")
        try? await Task.sleep(nanoseconds: 400_000_000)
        if let shot = ProcessInfo.processInfo.environment["FERRY_SELFTEST_SNAPSHOT"] {
            m.servers.pin(serverID: nil, path: local)
            m.left.selection = [local + "/site"]
            try? await Task.sleep(nanoseconds: 500_000_000)
            DebugSnapshot.capture(to: shot)
            if let p = m.servers.pins.first(where: { $0.path == local }) { m.servers.unpin(p) }
        }
        m.transfers.resume(big)
        check(await wait(60) { big.state == .completed }, "resumed upload completes (state: \(big.state))")
        check(same(bigPath, remote + "/big.bin"), "resumed file is byte-for-byte identical")

        print("4. Pause all")
        m.transfers.setPaused(true)
        m.left.selection = [local + "/note.txt"]
        m.copySelectionToOtherPane()
        let held = m.transfers.jobs.first!
        try? await Task.sleep(nanoseconds: 300_000_000)
        check(held.state == .paused && !fm.fileExists(atPath: remote + "/note.txt"), "new transfer waits while paused")
        m.transfers.setPaused(false)
        check(await wait { held.state == .completed }, "it runs after Resume All")

        print("5. Download a folder")
        m.left.showLocal(path: dl)
        _ = await wait { m.left.path == dl && !m.left.isLoading }
        _ = await wait { m.right.items.contains { $0.name == "note.txt" } }
        m.activeSide = .right
        m.right.selection = [remote + "/site"]
        m.copySelectionToOtherPane()
        let down = m.transfers.jobs.first!
        check(await wait { down.state == .completed }, "folder download completes")
        check(same(dl + "/site", local + "/site"), "downloaded folder is identical")

        print("6. Edit and save")
        guard let note = m.right.items.first(where: { $0.name == "note.txt" }) else { check(false, "note.txt listed"); return false }
        m.edits.open(server: a, item: note)
        check(await wait { !m.edits.sessions.isEmpty }, "double-click downloads the file for editing")
        if let s = m.edits.sessions.values.first {
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            try? "edited in VS Code".write(to: s.localURL, atomically: true, encoding: .utf8)
            check(await wait(10) { (try? String(contentsOfFile: remote + "/note.txt", encoding: .utf8)) == "edited in VS Code" },
                  "saving the local copy uploads it to the server")
            check(await wait { m.edits.sessions.values.first?.lastUploaded != nil }, "edit row shows the save time")
        }

        print("7. Server to server")
        m.left.connect(b, path: relayDst)
        check(await wait { m.left.path == relayDst && !m.left.isLoading && !m.left.isConnecting }, "second server opens in left pane")
        m.activeSide = .right
        m.right.selection = [remote + "/site"]
        m.copySelectionToOtherPane()
        check(await wait(30) { same(relayDst + "/site", local + "/site") &&
                               m.transfers.jobs.first(where: { $0.server.id == b.id })?.state == .completed },
              "copy from server A to server B arrives intact")

        print("8. Drag to Finder")
        var dragged: URL?
        m.downloadForDrag(server: a, item: note) { url, _ in dragged = url }
        check(await wait { dragged != nil }, "dragged file is downloaded for Finder")
        if let dragged { check((try? String(contentsOf: dragged, encoding: .utf8)) == "edited in VS Code", "dragged file has the right content") }

        print("8b. Dropping onto panes")
        m.left.showLocal(path: local)
        m.right.connect(a, path: remote)
        check(await wait { m.right.path == remote && !m.right.isConnecting && !m.right.isLoading && m.left.path == local },
              "panes reset for drop tests")
        let dropFile = local + "/dropped.txt"
        try? "from Finder".write(toFile: dropFile, atomically: true, encoding: .utf8)
        func fileProvider() -> NSItemProvider { NSItemProvider(contentsOf: URL(fileURLWithPath: dropFile))! }
        func lastToast() -> String { m.toasts.last?.message ?? "" }

        m.toasts.removeAll()
        _ = m.handleDrop([fileProvider()], on: m.left)
        check(await wait(5) { lastToast().contains("Already in") }, "dropping a file into its own folder says so (\(lastToast()))")

        _ = m.handleDrop([fileProvider()], on: m.right)
        check(await wait { (try? String(contentsOfFile: remote + "/dropped.txt", encoding: .utf8)) == "from Finder" },
              "a file dropped from Finder uploads to the server pane")

        m.toasts.removeAll()
        let accepted = m.handleDrop([NSItemProvider(object: "just text" as NSString)], on: m.right)
        check(!accepted && lastToast().contains("only take files"), "a drop with no files is refused with a message")

        m.toasts.removeAll()
        let row = NSItemProvider()
        let rowData = try! JSONEncoder().encode(RowDragPayload(server: a, items: [
            .init(path: remote + "/dropped.txt", name: "dropped.txt", isDirectory: false, size: 11, modified: nil)]))
        row.registerDataRepresentation(forTypeIdentifier: UTType.ferryRows.identifier, visibility: .ownProcess) { done in
            done(rowData, nil); return nil
        }
        _ = m.handleDrop([row], on: m.right)
        check(await wait(5) { lastToast().contains("Already in") }, "dropping server rows back into their folder says so")

        m.toasts.removeAll()
        m.conflictOverride = .skip
        _ = m.handleDrop([fileProvider()], on: m.right)
        check(await wait(5) { lastToast().contains("Nothing copied") }, "skipping every existing name says nothing was copied (\(lastToast()))")
        m.conflictOverride = .replace

        flog.flush()
        let logged = flog.recentLines(400).joined(separator: "\n")
        check(logged.contains("[drop] Drop on right pane") && logged.contains("[drop] Ignored: items are already in"),
              "drops are recorded in the activity log")

        await testRowDrags(m, local: local, remote: remote, server: a)

        print("9. Compare and sync")
        m.compareMode = false
        m.left.showLocal(path: local + "/site")
        m.right.navigate(to: remote + "/site")
        _ = await wait { m.left.path == local + "/site" && !m.left.isLoading && m.right.path == remote + "/site" && !m.right.isLoading && !m.right.items.isEmpty }
        m.compareMode = true
        let before = m.compareStatuses(for: .left)
        check(!before.isEmpty && before.values.allSatisfy { $0 == .same },
              "uploaded files compare as identical (dates were kept): \(before.values.map { "\($0)" })")

        let later = Date().addingTimeInterval(300)
        try? "<?php echo 'changed locally';".write(toFile: local + "/site/index.php", atomically: true, encoding: .utf8)
        try? fm.setAttributes([.modificationDate: later], ofItemAtPath: local + "/site/index.php")
        try? "<p>new</p>".write(toFile: local + "/site/new.html", atomically: true, encoding: .utf8)
        try? "stale".write(toFile: remote + "/site/stale.txt", atomically: true, encoding: .utf8)
        try? "body{color:red}".write(toFile: remote + "/site/css/style.css", atomically: true, encoding: .utf8)
        try? fm.setAttributes([.modificationDate: later.addingTimeInterval(300)], ofItemAtPath: remote + "/site/css/style.css")
        m.left.reload(); m.right.reload()
        _ = await wait { m.left.items.contains { $0.name == "new.html" } && m.right.items.contains { $0.name == "stale.txt" } }
        let ls = m.compareStatuses(for: .left), rs = m.compareStatuses(for: .right)
        check(ls[local + "/site/index.php"] == .newer && ls[local + "/site/new.html"] == .onlyHere && rs[remote + "/site/stale.txt"] == .onlyHere,
              "compare tags: index.php NEWER, new.html NEW, stale.txt NEW on server")
        let shotDir = ProcessInfo.processInfo.environment["FERRY_SELFTEST_SNAPDIR"]
        if let shotDir { try? await Task.sleep(nanoseconds: 400_000_000); DebugSnapshot.capture(to: shotDir + "/compare.png") }
        m.selectChanges(in: .left)
        check(m.left.selection == [local + "/site/index.php", local + "/site/new.html"], "Select Changes picks exactly the changed files")

        let session = SyncSession(left: m.left, right: m.right)
        session.options.direction = .leftToRight
        session.options.onlyNewer = true
        session.options.deleteExtras = true
        session.scan(using: m.pool)
        check(await wait { session.phase == .ready }, "sync scan finishes")
        if let shotDir {
            m.syncSession = session
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            DebugSnapshot.capture(to: shotDir + "/sync.png", sheet: true)
            m.syncSession = nil
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        let plan = Dictionary(uniqueKeysWithValues: session.actions.map { ($0.path, $0) })
        check(plan["index.php"]?.kind == .copyToRight && session.enabled.contains(plan["index.php"]!.id), "plan: upload index.php")
        check(plan["new.html"]?.kind == .copyToRight, "plan: upload new.html")
        check(plan["stale.txt"]?.kind == .deleteRight, "plan: delete stale.txt from server")
        check(plan["css/style.css"].map { !session.enabled.contains($0.id) } == true, "plan: server's newer style.css is left alone by default")
        m.runSync(session)
        check(await wait(20) {
            (try? String(contentsOfFile: remote + "/site/index.php", encoding: .utf8)) == "<?php echo 'changed locally';"
                && fm.fileExists(atPath: remote + "/site/new.html") && !fm.fileExists(atPath: remote + "/site/stale.txt")
        }, "sync uploaded changes and removed the extra file")
        check((try? String(contentsOfFile: remote + "/site/css/style.css", encoding: .utf8)) == "body{color:red}", "server's newer file was not overwritten")

        let again = SyncSession(left: m.left, right: m.right)
        again.options.direction = .leftToRight
        again.scan(using: m.pool)
        _ = await wait { again.phase == .ready }
        check(again.chosen.isEmpty, "a second comparison finds nothing left to do (\(again.chosen.map(\.path)))")

        print("10. Search and Quick Look")
        m.right.navigate(to: remote)
        _ = await wait { m.right.path == remote && !m.right.isLoading }
        m.activeSide = .right
        m.beginSearch()
        guard let search = m.searchSession else { check(false, "search opens"); return false }
        check(search.root == remote && search.location.server?.id == a.id, "Find opens for the active pane's folder")
        search.query = "*.php"
        search.start(pool: m.pool)
        check(await wait { !search.running }, "name search finishes")
        check(search.results.map(\.path) == [remote + "/site/index.php"], "finds site/index.php by pattern (\(search.results.map(\.name)))")
        if let shotDir = ProcessInfo.processInfo.environment["FERRY_SELFTEST_SNAPDIR"] {
            try? await Task.sleep(nanoseconds: 800_000_000)
            DebugSnapshot.capture(to: shotDir + "/search.png", sheet: true)
        }
        if let hit = search.results.first {
            m.reveal(hit, from: search)
            m.searchSession = nil
            check(await wait { m.right.path == remote + "/site" && m.right.selection == [hit.path] },
                  "Show in Pane opens the folder and selects the file")
        }
        search.mode = .contents
        search.query = "changed LOCALLY"
        search.start(pool: m.pool)
        _ = await wait { !search.running }
        check(search.error != nil, "content search reports an ssh failure instead of hanging")

        m.right.selection = [remote + "/site/index.php"]
        QuickLookController.shared.toggle(app: m)
        let cached = QuickLookController.cacheURL(server: a, path: remote + "/site/index.php")
        check(await wait(10) { QuickLookController.shared.isVisible }, "Space opens Quick Look for a remote file")
        check((try? String(contentsOf: cached, encoding: .utf8)) == "<?php echo 'changed locally';", "preview copy has the right content")
        QuickLookController.shared.toggle(app: m)

        print("11. Updates")
        if let zip = ProcessInfo.processInfo.environment["FERRY_SELFTEST_UPDATE_ZIP"] {
            let data = (try? Data(contentsOf: URL(fileURLWithPath: zip))) ?? Data()
            let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let good = UpdateFeed(version: "99.0.0", url: URL(fileURLWithPath: zip).absoluteString, sha256: sha)
            let app = try? await Updater.shared.prepare(good)
            check(app.flatMap { Bundle(url: $0)?.bundleIdentifier } == "com.didit.ferry", "update download verifies and unpacks Ferry.app")
            var bad = good
            bad.sha256 = String(repeating: "0", count: 64)
            let rejected = (try? await Updater.shared.prepare(bad)) == nil
            check(rejected, "an update with the wrong checksum is refused")

            // Tampered app with a *matching* checksum: the code signature check must still refuse it.
            let work = FileManager.default.temporaryDirectory.appendingPathComponent("ferry-tamper-\(UUID().uuidString.prefix(6))").path
            try? FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(atPath: work) }
            func run(_ tool: String, _ args: [String]) { let p = Process(); p.executableURL = URL(fileURLWithPath: tool); p.arguments = args; try? p.run(); p.waitUntilExit() }
            run("/usr/bin/ditto", ["-x", "-k", zip, work])
            if let h = FileHandle(forWritingAtPath: work + "/Ferry.app/Contents/MacOS/Ferry") {
                _ = try? h.seekToEnd(); h.write(Data("malicious".utf8)); try? h.close()
            }
            run("/usr/bin/ditto", ["-c", "-k", "--keepParent", work + "/Ferry.app", work + "/evil.zip"])
            let evil = (try? Data(contentsOf: URL(fileURLWithPath: work + "/evil.zip"))) ?? Data()
            let evilFeed = UpdateFeed(version: "99.0.0", url: URL(fileURLWithPath: work + "/evil.zip").absoluteString,
                                      sha256: SHA256.hash(data: evil).map { String(format: "%02x", $0) }.joined())
            var why = ""
            do { _ = try await Updater.shared.prepare(evilFeed) } catch { why = error.localizedDescription }
            check(!why.isEmpty, "a tampered update with a valid checksum is refused by the signature check (\(why))")
        } else {
            print("  (skipped: set FERRY_SELFTEST_UPDATE_ZIP)")
        }

        print("12b. Amazon S3")
        FakeS3.reset()
        FakeS3.buckets["ferry-selftest-bucket"] = [:]
        let s3src = root + "/s3src", s3dl = root + "/s3download"
        for d in [s3src + "/web/img", s3src + "/web/empty", s3dl] { try? fm.createDirectory(atPath: d, withIntermediateDirectories: true) }
        try? "<h1>S3</h1>".write(toFile: s3src + "/web/index.html", atomically: true, encoding: .utf8)
        try? Data((0..<5000).map { UInt8($0 % 200) }).write(to: URL(fileURLWithPath: s3src + "/web/img/logo.png"))
        let s3 = Server.s3(name: "Test S3", settings: S3Settings(region: "us-east-1", bucket: "ferry-selftest-bucket"))
        m.compareMode = false
        m.left.showLocal(path: s3src)
        m.right.connect(s3)
        check(await wait { m.right.path == "/ferry-selftest-bucket" && !m.right.isConnecting && !m.right.isLoading && m.right.error == nil },
              "S3 pane opens in its bucket (\(m.right.path), \(m.right.error ?? "no error"))")

        m.activeSide = .left
        check(await wait { m.left.items.contains { $0.name == "web" } }, "local pane lists the folder to upload")
        m.left.selection = [s3src + "/web"]
        m.copySelectionToOtherPane()
        let s3up = m.transfers.jobs.first
        check(await wait { s3up?.state == .completed }, "folder upload to S3 completes (state: \(String(describing: s3up?.state)))")
        let keys = Set(FakeS3.lock.withLock { FakeS3.buckets["ferry-selftest-bucket"]!.keys })
        check(keys.isSuperset(of: ["web/index.html", "web/img/logo.png", "web/empty/"]), "files and the empty folder are in the bucket (\(keys.sorted()))")
        check(FakeS3.lock.withLock { FakeS3.buckets["ferry-selftest-bucket"]!["web/index.html"]?.contentType } == "text/html",
              "uploaded HTML gets a text/html content type")
        check(await wait { m.right.items.contains { $0.name == "web" && $0.isDirectory } }, "S3 pane refreshes and shows the folder")
        if let shotDir = ProcessInfo.processInfo.environment["FERRY_SELFTEST_SNAPDIR"] {
            try? await Task.sleep(nanoseconds: 600_000_000)
            DebugSnapshot.capture(to: shotDir + "/s3-pane.png")
            m.editingServer = s3
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            DebugSnapshot.capture(to: shotDir + "/s3-editor.png", sheet: true)
            m.editingServer = nil
            try? await Task.sleep(nanoseconds: 500_000_000)
        }

        m.compareMode = true
        m.left.showLocal(path: s3src + "/web")
        m.right.navigate(to: "/ferry-selftest-bucket/web")
        check(await wait { m.right.items.count == 3 && m.left.items.count == 3 && !m.right.isLoading }, "both panes list the folder")
        let st = m.compareStatuses(for: .left)
        check(st.values.allSatisfy { $0 == .same }, "compare treats S3 copies as identical (sizes; S3 dates are upload times): \(st.values.map { "\($0)" })")
        m.compareMode = false

        m.left.showLocal(path: s3dl)
        m.right.navigate(to: "/ferry-selftest-bucket")
        check(await wait { m.right.items.contains { $0.name == "web" } && !m.right.isLoading }, "back at the bucket's top")
        m.activeSide = .right
        m.right.selection = ["/ferry-selftest-bucket/web"]
        m.copySelectionToOtherPane()
        let s3down = m.transfers.jobs.first
        check(await wait { s3down?.state == .completed }, "folder download from S3 completes (state: \(String(describing: s3down?.state)))")
        check(same(s3src + "/web", s3dl + "/web"), "downloaded folder is identical, including the empty folder")

        m.right.navigate(to: "/ferry-selftest-bucket/web")
        check(await wait { m.right.items.contains { $0.name == "index.html" } && !m.right.isLoading }, "S3 subfolder lists")
        if let page = m.right.items.first(where: { $0.name == "index.html" }) {
            m.right.open(page)
            let editKey = "\(s3.id)|\(page.path)"
            check(await wait { m.edits.sessions[editKey] != nil }, "double-click downloads an S3 file for editing")
            if let sess = m.edits.sessions[editKey] {
                try? await Task.sleep(nanoseconds: 1_100_000_000)
                try? "<h1>edited</h1>".write(to: sess.localURL, atomically: true, encoding: .utf8)
                check(await wait(15) {
                    FakeS3.lock.withLock { FakeS3.buckets["ferry-selftest-bucket"]!["web/index.html"]?.data } == Data("<h1>edited</h1>".utf8)
                }, "saving the local copy uploads it back to S3")
            }
        }
        m.right.newFolder(named: "made-in-ferry")
        check(await wait { FakeS3.lock.withLock { FakeS3.buckets["ferry-selftest-bucket"]!["web/made-in-ferry/"] } != nil }, "New Folder creates a folder on S3")
        if let logo = m.right.items.first(where: { $0.name == "img" }) {
            m.right.rename(logo, to: "images")
            check(await wait {
                let k = FakeS3.lock.withLock { Set(FakeS3.buckets["ferry-selftest-bucket"]!.keys) }
                return k.contains("web/images/logo.png") && !k.contains("web/img/logo.png")
            }, "renaming a folder on S3 moves everything in it")
        }

        // Server to S3 (goes through this Mac).
        m.left.connect(a, path: remote)
        check(await wait { m.left.path == remote && !m.left.isConnecting && !m.left.isLoading }, "SFTP server in the left pane")
        m.right.navigate(to: "/ferry-selftest-bucket")
        check(await wait { m.right.path == "/ferry-selftest-bucket" && !m.right.isLoading }, "S3 bucket in the right pane")
        if let srvNote = m.left.items.first(where: { $0.name == "note.txt" }) {
            m.transfer([srvNote], from: m.left.location, to: m.right)
            check(await wait(30) { FakeS3.lock.withLock { FakeS3.buckets["ferry-selftest-bucket"]!["note.txt"] } != nil },
                  "copy from an SFTP server to S3 arrives")
        }
        let s3problems = FakeS3.lock.withLock { FakeS3.problems }
        check(s3problems.isEmpty, "every S3 request was signed correctly (\(s3problems))")
        m.disconnect(s3)

        print("12. Password broker")
        await testBroker(root: root)

        m.edits.stopAll()
        return failures == 0
    }
}

#endif
