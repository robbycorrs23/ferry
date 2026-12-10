import Foundation
import CoreServices
import UniformTypeIdentifiers

enum FileSafety {
    /// Adds the same "downloaded from the internet" flag browsers use, so Gatekeeper asks
    /// before a downloaded app, script or installer can run.
    static func markDownloaded(_ url: URL, server: Server, remotePath: String) {
        var values = URLResourceValues()
        var props: [String: Any] = [
            kLSQuarantineAgentNameKey as String: "Ferry",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String,
        ]
        var c = URLComponents()
        if server.isS3 {
            // "/bucket/key" → s3://bucket/key
            c.scheme = "s3"
            let parts = remotePath.split(separator: "/", maxSplits: 1).map(String.init)
            c.host = parts.first
            c.path = "/" + (parts.count > 1 ? parts[1] : "")
        } else {
            c.scheme = "sftp"
            c.host = server.target.host
            c.path = remotePath.hasPrefix("/") ? remotePath : "/" + remotePath
        }
        if let origin = c.url { props[kLSQuarantineOriginURLKey as String] = origin }
        values.quarantineProperties = props
        var u = url
        try? u.setResourceValues(values)
    }

    private static let riskyExtensions: Set<String> = [
        "app", "command", "tool", "terminal", "sh", "bash", "zsh", "csh", "ksh", "fish", "pkg", "mpkg",
        "scpt", "scptd", "applescript", "workflow", "action", "jar", "py", "pl", "rb", "php", "js",
        "dmg", "iso", "webloc", "inetloc", "fileloc", "url", "prefpane", "saver", "kext", "plugin",
        "bundle", "osax", "dylib", "so", "service", "shortcut", "configprofile", "mobileconfig",
    ]

    /// Would opening this with its default app run code (rather than just display it)?
    static func canRunCode(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if riskyExtensions.contains(ext) { return true }
        if let t = UTType(filenameExtension: ext),
           t.conforms(to: .executable) || t.conforms(to: .application) || t.conforms(to: .script)
            || t.conforms(to: .applicationBundle) || t.conforms(to: .unixExecutable) {
            return true
        }
        // Extensionless files with the executable bit set.
        if ext.isEmpty, FileManager.default.isExecutableFile(atPath: url.path) { return true }
        return false
    }

    static func realPath(_ p: String) -> String {
        guard let r = realpath(p, nil) else { return p }
        defer { free(r) }
        return String(cString: r)
    }
}
