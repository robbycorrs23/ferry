import AppKit
import Quartz
import FerryCore

/// Feeds files to the system Quick Look panel. Remote files are downloaded to a cache first.
@MainActor
final class QuickLookController: NSObject, @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    static let shared = QuickLookController()
    private(set) var urls: [URL] = []

    static let cacheRoot = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/Ferry/Preview", isDirectory: true)

    var isVisible: Bool { QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible }

    func toggle(app: AppModel) {
        if isVisible { QLPreviewPanel.shared().orderOut(nil); return }
        let pane = app.activePane
        let items = pane.selectedItems.filter { !$0.isDirectory }
        guard !items.isEmpty else { NSSound.beep(); return }
        flog.info("quicklook", "Quick Look \(items.map(\.path).prefix(5).joined(separator: ", ")) in \(pane.logName)")
        switch pane.location {
        case .local:
            show(items.map { URL(fileURLWithPath: $0.path) })
        case let .remote(server):
            let maxBytes: Int64 = 100_000_000
            let small = items.filter { $0.size <= maxBytes }
            if small.isEmpty {
                app.toast("Too large to preview. Download it or open it instead.", systemImage: "eye.slash")
                return
            }
            Task {
                do {
                    let conn = try await app.pool.connection(for: server, purpose: .transfer)
                    var urls: [URL] = []
                    for item in small.prefix(20) {
                        let url = Self.cacheURL(server: server, path: item.path)
                        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        if let a = try? FileManager.default.attributesOfItem(atPath: url.path),
                           (a[.size] as? NSNumber)?.int64Value == item.size,
                           (a[.modificationDate] as? Date).map({ abs($0.timeIntervalSince(item.modified ?? .distantPast)) < 1 }) == true {
                            urls.append(url)   // cached copy is current
                            continue
                        }
                        try await conn.get(remote: item.path, to: url) { _ in }
                        FileSafety.markDownloaded(url, server: server, remotePath: item.path)
                        if let m = item.modified { try? FileManager.default.setAttributes([.modificationDate: m], ofItemAtPath: url.path) }
                        urls.append(url)
                    }
                    show(urls)
                } catch {
                    app.toast("Couldn't preview: \(error.localizedDescription)", systemImage: "exclamationmark.triangle.fill", isError: true)
                }
            }
        }
    }

    static func cacheURL(server: Server, path: String) -> URL {
        let safe = server.id.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        var rel = path
        while rel.hasPrefix("/") { rel.removeFirst() }
        return cacheRoot.appendingPathComponent(safe, isDirectory: true).appendingPathComponent(rel)
    }

    private func show(_ list: [URL]) {
        urls = list
        let panel = QLPreviewPanel.shared()!
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        panel.currentPreviewItemIndex = 0
        panel.makeKeyAndOrderFront(nil)
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { urls.count }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        urls[index] as NSURL
    }
}
