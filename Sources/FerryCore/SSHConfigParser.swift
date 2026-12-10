import Foundation

/// A concrete (non-wildcard) Host entry from ~/.ssh/config.
public struct SSHConfigHost: Hashable, Sendable {
    public var alias: String
    public var otherAliases: [String]
    public var hostName: String?
    public var user: String?
    public var port: Int?
}

/// Reads Host entries from an OpenSSH client config, following Include directives.
/// Only used to list servers; connecting is left to ssh itself so every option is honoured.
public enum SSHConfigParser {
    public static var defaultPath: String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/config").path
    }

    public static func load(path: String = defaultPath) -> [SSHConfigHost] {
        var seen = Set<String>()
        var hosts: [SSHConfigHost] = []
        parseFile(path, depth: 0, into: &hosts, visited: &seen)
        // De-duplicate by alias, keeping the first definition (ssh's own precedence).
        var aliases = Set<String>()
        return hosts.filter { aliases.insert($0.alias).inserted }
    }

    public static func parse(text: String, baseDir: String = "~/.ssh") -> [SSHConfigHost] {
        var seen = Set<String>()
        var hosts: [SSHConfigHost] = []
        parseText(text, baseDir: baseDir, depth: 0, into: &hosts, visited: &seen)
        return hosts
    }

    private static func parseFile(_ path: String, depth: Int, into hosts: inout [SSHConfigHost], visited: inout Set<String>) {
        guard depth < 8, visited.insert(path).inserted,
              let text = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        parseText(text, baseDir: (path as NSString).deletingLastPathComponent, depth: depth, into: &hosts, visited: &visited)
    }

    private static func tokens(_ line: Substring) -> [String] {
        var out: [String] = []
        var cur = ""
        var quoted = false
        for ch in line {
            if ch == "\"" { quoted.toggle(); continue }
            if !quoted && (ch == " " || ch == "\t" || ch == "=") {
                if !cur.isEmpty { out.append(cur); cur = "" }
                if ch == "=" && out.count == 1 { continue }
                continue
            }
            cur.append(ch)
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    private static func parseText(_ text: String, baseDir: String, depth: Int,
                                  into hosts: inout [SSHConfigHost], visited: inout Set<String>) {
        var current: SSHConfigHost?
        var inMatch = false

        func flush() {
            if let c = current { hosts.append(c) }
            current = nil
        }

        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.drop(while: { $0 == " " || $0 == "\t" })
            if line.isEmpty || line.hasPrefix("#") { continue }
            let t = tokens(line)
            guard let key = t.first?.lowercased() else { continue }
            let args = Array(t.dropFirst())

            switch key {
            case "host":
                flush()
                inMatch = false
                let concrete = args.filter { !$0.contains("*") && !$0.contains("?") && !$0.hasPrefix("!") }
                if let first = concrete.first {
                    current = SSHConfigHost(alias: first, otherAliases: Array(concrete.dropFirst()))
                }
            case "match":
                flush()
                inMatch = true
            case "include":
                // Pull in Host entries from included files.
                flush()
                for pattern in args {
                    var p = (pattern as NSString).expandingTildeInPath
                    if !p.hasPrefix("/") { p = ((baseDir as NSString).expandingTildeInPath as NSString).appendingPathComponent(p) }
                    for file in glob(p) { parseFile(file, depth: depth + 1, into: &hosts, visited: &visited) }
                }
            case "hostname":
                if current?.hostName == nil { current?.hostName = args.first }
            case "user":
                if current?.user == nil { current?.user = args.first }
            case "port":
                if current?.port == nil { current?.port = args.first.flatMap { Int($0) } }
            default:
                break
            }
        }
        flush()
    }

    private static func glob(_ pattern: String) -> [String] {
        var g = glob_t()
        defer { globfree(&g) }
        guard Darwin.glob(pattern, 0, nil, &g) == 0 else { return [] }
        return (0..<Int(g.gl_pathc)).compactMap { i in
            g.gl_pathv[i].flatMap { String(cString: $0) }
        }.sorted()
    }
}
