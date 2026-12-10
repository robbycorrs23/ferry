import Foundation

/// How to reach an S3 (or S3-compatible) account. The secret key is never stored here: it lives in
/// the Keychain, or comes from an AWS CLI profile.
public struct S3Settings: Codable, Hashable, Sendable {
    /// Access key ID for a key pair saved in Ferry. Nil means "use `profile`".
    public var accessKeyID: String?
    /// AWS CLI profile from ~/.aws (nil or empty means "default").
    public var profile: String?
    public var region: String
    /// Limit the connection to one bucket (needed when the keys can't list all buckets).
    public var bucket: String?
    /// For S3-compatible storage (Cloudflare R2, DigitalOcean Spaces, Wasabi, MinIO…), e.g. https://nyc3.digitaloceanspaces.com
    public var endpoint: String?
    /// Address buckets as https://endpoint/bucket instead of https://bucket.endpoint (needed by some S3-compatible services).
    public var pathStyle: Bool

    public init(accessKeyID: String? = nil, profile: String? = nil, region: String = "us-east-1",
                bucket: String? = nil, endpoint: String? = nil, pathStyle: Bool = false) {
        self.accessKeyID = accessKeyID
        self.profile = profile
        self.region = region
        self.bucket = bucket
        self.endpoint = endpoint
        self.pathStyle = pathStyle
    }

    public var usesProfile: Bool { (accessKeyID ?? "").isEmpty }
    public var profileName: String { (profile ?? "").isEmpty ? "default" : profile! }

    /// "s3://bucket" or "s3 (us-east-1)" etc.
    public var displayString: String {
        let where_: String
        if let e = endpoint, let host = URL(string: e)?.host { where_ = host } else { where_ = region }
        if let b = bucket, !b.isEmpty { return "s3://\(b)" + (endpoint == nil ? "" : " on \(where_)") }
        return "S3 (\(where_))"
    }

    /// Bucket names: 3–63 characters, lowercase letters, digits, dots and hyphens.
    public static func isValidBucket(_ b: String) -> Bool {
        let ok = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-")
        return (3...63).contains(b.count) && b.unicodeScalars.allSatisfy { ok.contains($0) }
            && !b.hasPrefix(".") && !b.hasPrefix("-")
    }

    public static func isValidRegion(_ r: String) -> Bool {
        let ok = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
        return !r.isEmpty && r.count < 40 && r.unicodeScalars.allSatisfy { ok.contains($0) }
    }

    /// Parses "s3://bucket" or "s3://bucket/some/folder" (for Quick Connect). Returns the settings and the start path.
    public static func parseURL(_ s: String) -> (S3Settings, String)? {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard t.lowercased().hasPrefix("s3://") else { return nil }
        let rest = t.dropFirst(5)
        let parts = rest.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard let b = parts.first.map(String.init), isValidBucket(b) else { return nil }
        var path = "/" + b
        if parts.count > 1, !parts[1].isEmpty {
            path += "/" + parts[1].split(separator: "/").joined(separator: "/")
        }
        let region = AWSProfiles.region(for: "default") ?? "us-east-1"
        return (S3Settings(region: region, bucket: b), path)
    }
}

/// Reads AWS CLI profiles (~/.aws/credentials and ~/.aws/config).
public enum AWSProfiles {
    static var home: URL { FileManager.default.homeDirectoryForCurrentUser }
    static var credentialsFile: URL {
        ProcessInfo.processInfo.environment["AWS_SHARED_CREDENTIALS_FILE"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? home.appendingPathComponent(".aws/credentials")
    }
    static var configFile: URL {
        ProcessInfo.processInfo.environment["AWS_CONFIG_FILE"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? home.appendingPathComponent(".aws/config")
    }

    /// INI sections → key/value pairs. In ~/.aws/config, "[profile x]" is returned as "x".
    static func parseINI(_ text: String) -> [String: [String: String]] {
        var out: [String: [String: String]] = [:]
        var current: String?
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                var name = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                if name.hasPrefix("profile ") { name = String(name.dropFirst(8)).trimmingCharacters(in: .whitespaces) }
                current = name
                if out[name] == nil { out[name] = [:] }
                continue
            }
            guard let c = current, let eq = line.firstIndex(of: "=") else { continue }
            let k = line[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            let v = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            out[c]?[k] = v
        }
        return out
    }

    private static func read(_ url: URL) -> [String: [String: String]] {
        guard let t = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        return parseINI(t)
    }

    /// Profile names from both files, "default" first.
    public static func names() -> [String] {
        let all = Set(read(credentialsFile).keys).union(read(configFile).keys).filter { !$0.hasPrefix("sso-session ") && !$0.hasPrefix("services ") }
        return all.sorted { $0 == "default" ? true : ($1 == "default" ? false : $0 < $1) }
    }

    public static func region(for profile: String) -> String? {
        read(configFile)[profile]?["region"] ?? read(credentialsFile)[profile]?["region"]
    }

    /// Static keys written in the files, if the profile has them.
    public static func staticCredentials(for profile: String) -> S3Credentials? {
        for section in [read(credentialsFile)[profile], read(configFile)[profile]] {
            if let s = section, let id = s["aws_access_key_id"], let secret = s["aws_secret_access_key"], !id.isEmpty, !secret.isEmpty {
                return S3Credentials(accessKeyID: id, secretAccessKey: secret, sessionToken: s["aws_session_token"])
            }
        }
        return nil
    }

    /// Ferry isn't started from a shell, so look where the AWS CLI is usually installed (Homebrew, the AWS installer, pip).
    static var cliPaths: [String] {
        var paths = ["/opt/homebrew/bin/aws", "/usr/local/bin/aws", "/usr/bin/aws", home.appendingPathComponent(".local/bin/aws").path]
        let py = home.appendingPathComponent("Library/Python")
        for v in ((try? FileManager.default.contentsOfDirectory(atPath: py.path)) ?? []).sorted(by: >) {
            paths.append(py.appendingPathComponent(v).appendingPathComponent("bin/aws").path)
        }
        return paths
    }

    public static var cliPath: String? { cliPaths.first { FileManager.default.isExecutableFile(atPath: $0) } }

    /// Credentials for any profile the AWS CLI understands (SSO, assumed roles, credential_process…).
    /// Runs `aws configure export-credentials`, which needs AWS CLI v2.
    public static func cliCredentials(for profile: String) async throws -> S3Credentials {
        guard let aws = cliPath else {
            throw S3Error(status: 0, code: "NoCredentials",
                          message: "Profile “\(profile)” has no access keys in ~/.aws/credentials, and the AWS CLI isn't installed to look it up (brew install awscli).")
        }
        let r = try await SSHCommand.runProcess(aws, ["configure", "export-credentials", "--profile", profile, "--format", "process"])
        guard r.status == 0, let data = r.stdout.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = json["AccessKeyId"] as? String, let secret = json["SecretAccessKey"] as? String else {
            var msg = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if msg.lowercased().contains("invalid choice") {
                msg = "Profile “\(profile)” has no access keys in ~/.aws/credentials, and looking it up needs AWS CLI version 2 (yours is older). Update it, or add access keys to the profile or to Ferry."
            }
            if msg.lowercased().contains("sso") || msg.lowercased().contains("token") {
                msg += "\n\nSign in with: aws sso login --profile \(profile)"
            }
            throw S3Error(status: 0, code: "NoCredentials", message: msg.isEmpty ? "The AWS CLI couldn't provide credentials for “\(profile)”." : msg)
        }
        var exp: Date?
        if let e = json["Expiration"] as? String {
            let f = ISO8601DateFormatter()
            exp = f.date(from: e) ?? { f.formatOptions.insert(.withFractionalSeconds); return f.date(from: e) }()
        }
        return S3Credentials(accessKeyID: id, secretAccessKey: secret, sessionToken: json["SessionToken"] as? String, expiration: exp)
    }

    public static func credentials(for profile: String) async throws -> S3Credentials {
        if let s = staticCredentials(for: profile) { return s }
        return try await cliCredentials(for: profile)
    }
}
