import Foundation

/// The small JSON file published next to each release zip.
public struct UpdateFeed: Codable, Equatable, Sendable {
    public var version: String
    public var url: String
    public var sha256: String
    public var notes: String?
    public var minimumSystemVersion: String?

    public init(version: String, url: String, sha256: String, notes: String? = nil, minimumSystemVersion: String? = nil) {
        self.version = version; self.url = url; self.sha256 = sha256; self.notes = notes
        self.minimumSystemVersion = minimumSystemVersion
    }

    /// "0.10.0" > "0.9.3"; missing parts count as 0.
    public static func isNewer(_ candidate: String, than current: String) -> Bool {
        let a = candidate.split(separator: ".").map { Int($0) ?? 0 }
        let b = current.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }
}
