#if DEBUG
import AppKit

/// Developer aid: FERRY_SNAPSHOT=/path.png makes the app save an image of its own
/// main window after a delay (no screen-recording permission needed).
/// FERRY_SNAPSHOT_SERVER=<alias> opens that server in the right pane first.
enum DebugSnapshot {
    @MainActor static func scheduleIfRequested() {
        let env = ProcessInfo.processInfo.environment
        guard let out = env["FERRY_SNAPSHOT"] else { return }
        let model = AppModel.shared
        if let alias = env["FERRY_SNAPSHOT_SERVER"], let s = model.servers.all.first(where: { $0.name == alias }) {
            model.open(s, in: .right)
        }
        let delay = Double(env["FERRY_SNAPSHOT_DELAY"] ?? "") ?? 4
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            capture(to: out)
            if env["FERRY_SNAPSHOT_QUIT"] == "1" { NSApp.terminate(nil) }
        }
    }

    @MainActor static func capture(to out: String, sheet: Bool = false) {
        do {
            guard var window = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.frame.width > 400 && !$0.isSheet }) else { return }
            if sheet, let s = window.attachedSheet { window = s }
            guard
                  let view = window.contentView?.superview ?? window.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
        }
    }
}

#endif
