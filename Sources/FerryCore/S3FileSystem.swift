import Foundation
import CryptoKit
import UniformTypeIdentifiers

public struct S3Error: Error, LocalizedError, Sendable {
    public var status: Int
    public var code: String
    public var message: String

    public init(status: Int, code: String, message: String) {
        self.status = status; self.code = code; self.message = message
    }

    public var errorDescription: String? {
        switch code {
        case "InvalidAccessKeyId": return "S3 doesn't recognise this access key ID."
        case "SignatureDoesNotMatch": return "S3 rejected the secret access key (check it was pasted correctly)."
        case "ExpiredToken", "TokenRefreshRequired": return "The AWS session has expired. Sign in again (e.g. aws sso login) and retry."
        case "AccessDenied": return "Access denied by S3\(message.isEmpty ? "" : ": \(message)")"
        case "NoSuchBucket": return "That bucket doesn't exist (or is in another account)."
        default:
            if message.isEmpty { return code.isEmpty ? "S3 error \(status)" : "S3 error: \(code)" }
            return code.isEmpty ? message : "\(message) (\(code))"
        }
    }
}

/// Amazon S3 (and S3-compatible storage) presented as folders and files.
///
/// Paths: `/` lists buckets, `/bucket` is a bucket's top level, `/bucket/a/b.txt` is the object `a/b.txt`.
/// Folders are key prefixes ending in `/`; an empty folder is a zero-byte `name/` object, as in the AWS console.
public final class S3FileSystem: RemoteFileSystem, @unchecked Sendable {
    public let settings: S3Settings
    private let credentialProvider: @Sendable () async throws -> S3Credentials
    private let delegate = SessionDelegate()
    private let session: URLSession
    private let lock = NSLock()
    private var cachedCredentials: S3Credentials?
    private var bucketRegions: [String: String] = [:]
    private var closed = false

    /// Single PUT up to this size; larger files use multipart upload.
    nonisolated(unsafe) static var multipartThreshold: UInt64 = 64 << 20
    nonisolated(unsafe) static var minPartSize: UInt64 = 16 << 20

    public convenience init(settings: S3Settings, credentials: @escaping @Sendable () async throws -> S3Credentials) {
        self.init(settings: settings, credentials: credentials, protocolClasses: nil)
    }

    /// `protocolClasses` lets tests answer requests without a network.
    public init(settings: S3Settings, credentials: @escaping @Sendable () async throws -> S3Credentials, protocolClasses: [AnyClass]?) {
        self.settings = settings
        self.credentialProvider = credentials
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.httpMaximumConnectionsPerHost = 8
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        if let protocolClasses { config.protocolClasses = protocolClasses }
        session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    public var capabilities: RemoteCapabilities { [] }
    public var isClosed: Bool { lock.withLock { closed } }

    public func close() {
        // Under the lock so no request can be created on the session after it's invalidated (that's an exception, not an error).
        lock.withLock {
            closed = true
            session.invalidateAndCancel()
        }
    }

    private func makeTask(_ req: URLRequest, body: Data?, bodyFile: URL?) throws -> URLSessionTask {
        try lock.withLock {
            if closed { throw SFTPError.connectionClosed("The S3 connection was closed") }
            if let bodyFile { return session.uploadTask(with: req, fromFile: bodyFile) }
            if let body { return session.uploadTask(with: req, from: body) }
            return session.dataTask(with: req)
        }
    }

    /// Checks the credentials and that the bucket (if any) can be listed.
    public func start() async throws {
        if let b = settings.bucket, !b.isEmpty {
            _ = try await list(bucket: b, prefix: "", delimiter: "/", maxKeys: 1)
        } else {
            _ = try await listBuckets()
        }
    }

    // MARK: - Paths

    /// "/bucket/a/b" → ("bucket", "a/b"); "/" → (nil, "").
    static func split(_ path: String) -> (bucket: String?, key: String) {
        let parts = path.split(separator: "/").map(String.init)
        guard let b = parts.first else { return (nil, "") }
        return (b, parts.dropFirst().joined(separator: "/"))
    }

    private var home: String {
        if let b = settings.bucket, !b.isEmpty { return "/" + b }
        return "/"
    }

    public func realpath(_ path: String) async throws -> String {
        var p = path.trimmingCharacters(in: .whitespaces)
        if p.isEmpty || p == "." || p == "~" { return home }
        if p.hasPrefix("./") { p = home + "/" + p.dropFirst(2) } else if !p.hasPrefix("/") { p = home + "/" + p }
        var out: [String] = []
        for c in p.split(separator: "/") {
            if c == "." { continue }
            if c == ".." { _ = out.popLast(); continue }
            out.append(String(c))
        }
        return "/" + out.joined(separator: "/")
    }

    // MARK: - Reading

    public func stat(_ path: String) async throws -> SFTPAttributes {
        let (bucket, key) = Self.split(path)
        guard let bucket else { return Self.dirAttrs }
        if key.isEmpty { return Self.dirAttrs }
        let (resp, body) = try await send("HEAD", bucket: bucket, key: key)
        if resp.statusCode == 200 {
            let size = UInt64(resp.value(forHTTPHeaderField: "Content-Length") ?? "") ?? 0
            let mtime = resp.value(forHTTPHeaderField: "Last-Modified").flatMap(Self.httpDate)
            return Self.fileAttrs(size: size, modified: mtime)
        }
        if resp.statusCode != 404 { throw Self.error(resp, body) }
        // Not an object: maybe a folder (a prefix that has something under it).
        let l = try await list(bucket: bucket, prefix: key + "/", delimiter: "/", maxKeys: 1)
        if !l.files.isEmpty || !l.folders.isEmpty || l.hasMore { return Self.dirAttrs }
        throw SFTPError.status(code: SFTPStatusCode.noSuchFile.rawValue, message: path)
    }

    public func statMany(_ paths: [String]) async throws -> [SFTPAttributes?] {
        var out: [SFTPAttributes?] = []
        for p in paths { out.append(try? await stat(p)) }
        return out
    }

    public func exists(_ path: String) async throws -> Bool {
        do { _ = try await stat(path); return true } catch let e as SFTPError where e.isNoSuchFile { return false }
    }

    public func listDirectory(_ path: String) async throws -> [SFTPName] {
        let (bucket, key) = Self.split(path)
        guard let bucket else {
            return try await listBuckets().map { SFTPName(filename: $0.name, attrs: Self.dirAttrs(modified: $0.created)) }
        }
        let prefix = key.isEmpty ? "" : key + "/"
        var out: [SFTPName] = []
        var token: String?
        repeat {
            let page = try await list(bucket: bucket, prefix: prefix, delimiter: "/", token: token)
            for f in page.folders {
                let name = String(f.dropFirst(prefix.count).dropLast())
                if SFTPConnection.isSafeName(name) { out.append(SFTPName(filename: name, attrs: Self.dirAttrs)) }
            }
            for o in page.files where o.key != prefix {
                let name = String(o.key.dropFirst(prefix.count))
                // Keys like "a//b" or "../x" can't be shown or downloaded safely as files.
                if SFTPConnection.isSafeName(name) { out.append(SFTPName(filename: name, attrs: Self.fileAttrs(size: o.size, modified: o.modified))) }
            }
            token = page.nextToken
        } while token != nil
        if out.isEmpty && !key.isEmpty {
            // An empty listing is fine for a real folder, but not for a path that doesn't exist at all.
            _ = try await stat(path)
        }
        return out
    }

    // MARK: - Changing things

    public func mkdir(_ path: String, permissions: UInt32?) async throws {
        let (bucket, key) = Self.split(path)
        guard let bucket, !key.isEmpty else {
            throw S3Error(status: 0, code: "", message: "Ferry doesn't create buckets. Create it in the AWS console, then refresh.")
        }
        let (resp, body) = try await send("PUT", bucket: bucket, key: key + "/", body: Data())
        guard resp.statusCode == 200 else { throw Self.error(resp, body) }
    }

    /// S3 has no real folders, so (like the AWS console and Cyberduck) a folder is kept as a zero-byte
    /// "name/" placeholder. That keeps empty folders when a folder tree is uploaded.
    public func mkdirs(_ path: String) async throws {
        let (bucket, key) = Self.split(path)
        guard bucket != nil, !key.isEmpty else { return }
        try await mkdir(path, permissions: nil)
    }

    public func remove(_ path: String) async throws {
        let (bucket, key) = Self.split(path)
        guard let bucket, !key.isEmpty else { throw Self.noBucketDeletes }
        let (resp, body) = try await send("DELETE", bucket: bucket, key: key)
        guard (200..<300).contains(resp.statusCode) else { throw Self.error(resp, body) }
    }

    public func removeRecursive(_ path: String) async throws {
        let (bucket, key) = Self.split(path)
        guard let bucket, !key.isEmpty else { throw Self.noBucketDeletes }
        var keys = try await allKeys(bucket: bucket, prefix: key + "/")
        if try await objectExists(bucket: bucket, key: key) { keys.append(key) }
        try await deleteKeys(bucket: bucket, keys)
    }

    public func rename(_ from: String, to: String) async throws {
        let (b1, k1) = Self.split(from), (b2, k2) = Self.split(to)
        guard let b1, let b2, !k1.isEmpty, !k2.isEmpty else { throw Self.noBucketDeletes }
        if try await objectExists(bucket: b1, key: k1) {
            try await copy(bucket: b1, key: k1, toBucket: b2, toKey: k2)
            try await remove(from)
            return
        }
        // A folder: copy everything under it, then delete the originals.
        let keys = try await allKeys(bucket: b1, prefix: k1 + "/")
        guard !keys.isEmpty else { throw SFTPError.status(code: SFTPStatusCode.noSuchFile.rawValue, message: from) }
        for k in keys {
            try Task.checkCancellation()
            try await copy(bucket: b1, key: k, toBucket: b2, toKey: k2 + "/" + k.dropFirst(k1.count + 1))
        }
        try await deleteKeys(bucket: b1, keys)
    }

    public func setPermissions(_ path: String, _ mode: UInt32) async throws {
        throw SFTPError.status(code: SFTPStatusCode.opUnsupported.rawValue, message: "S3 doesn't use Unix permissions")
    }

    /// S3 sets an object's date itself when it's uploaded.
    public func setModificationTime(_ path: String, _ date: Date) async throws {}

    // MARK: - Transfers

    public func get(remote: String, to local: URL, offset: UInt64, progress: @escaping (UInt64) -> Void) async throws {
        let (bucket, key) = Self.split(remote)
        guard let bucket, !key.isEmpty else { throw SFTPError.status(code: SFTPStatusCode.failure.rawValue, message: "Not a file") }
        let fm = FileManager.default
        var start = offset
        // Never write through a symlink that happens to sit at the destination.
        var lst = Darwin.stat()
        if Darwin.lstat(local.path, &lst) == 0 && (lst.st_mode & S_IFMT) == S_IFLNK {
            try? fm.removeItem(atPath: local.path)
            start = 0
        }
        if start == 0 || !fm.fileExists(atPath: local.path) {
            guard fm.createFile(atPath: local.path, contents: nil) else {
                throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: local.path])
            }
            start = 0
        }
        let fh = try FileHandle(forWritingTo: local)
        defer { try? fh.close() }
        start = min(start, try fh.seekToEnd())
        try fh.truncate(atOffset: start)

        var done = start
        var headers: [String: String] = [:]
        if start > 0 { headers["Range"] = "bytes=\(start)-" }
        let sink: (HTTPURLResponse, Data) throws -> Void = { resp, data in
            if resp.statusCode == 200 && start > 0 {
                // The server ignored the Range header and is sending the whole file: start over.
                try fh.truncate(atOffset: 0); done = 0; start = 0
            }
            try fh.write(contentsOf: data)
            done += UInt64(data.count)
            progress(done)
        }
        let (resp, body) = try await send("GET", bucket: bucket, key: key, headers: headers, sink: sink)
        if resp.statusCode == 416 && start > 0 { return } // already complete
        guard resp.statusCode == 200 || resp.statusCode == 206 else { throw Self.error(resp, body) }
    }

    public func put(from local: URL, to remote: String, offset: UInt64, progress: @escaping (UInt64) -> Void) async throws {
        let (bucket, key) = Self.split(remote)
        guard let bucket, !key.isEmpty else {
            throw S3Error(status: 0, code: "", message: "Open a bucket first: files can't be uploaded to the list of buckets.")
        }
        let size = (try FileManager.default.attributesOfItem(atPath: local.path)[.size] as? NSNumber)?.uint64Value ?? 0
        let type = UTType(filenameExtension: local.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        // S3 can't continue a single upload, so a resumed upload starts again from the beginning.
        if size <= Self.multipartThreshold {
            let (resp, body) = try await send("PUT", bucket: bucket, key: key, headers: ["Content-Type": type],
                                              bodyFile: local, sent: { progress(UInt64($0)) })
            guard resp.statusCode == 200 else { throw Self.error(resp, body) }
            progress(size)
            return
        }
        try await multipartUpload(local, size: size, bucket: bucket, key: key, contentType: type, progress: progress)
    }

    private func multipartUpload(_ local: URL, size: UInt64, bucket: String, key: String, contentType: String,
                                 progress: @escaping (UInt64) -> Void) async throws {
        // S3 allows at most 10,000 parts.
        let partSize = max(Self.minPartSize, (size + 9_499) / 9_500)
        let (cr, cb) = try await send("POST", bucket: bucket, key: key, query: [URLQueryItem(name: "uploads", value: "")],
                                      headers: ["Content-Type": contentType], body: Data())
        guard cr.statusCode == 200, let uploadID = XMLTree.parse(cb)?.value("UploadId") else { throw Self.error(cr, cb) }
        do {
            let fh = try FileHandle(forReadingFrom: local)
            defer { try? fh.close() }
            var etags: [String] = []
            var offset: UInt64 = 0
            var part = 1
            while offset < size {
                try Task.checkCancellation()
                let chunk = try fh.read(upToCount: Int(min(partSize, size - offset))) ?? Data()
                if chunk.isEmpty { break }
                let base = offset
                let (r, b) = try await send("PUT", bucket: bucket, key: key,
                                            query: [URLQueryItem(name: "partNumber", value: String(part)),
                                                    URLQueryItem(name: "uploadId", value: uploadID)],
                                            body: chunk, sent: { progress(base + UInt64($0)) })
                guard r.statusCode == 200, let etag = r.value(forHTTPHeaderField: "ETag") else { throw Self.error(r, b) }
                etags.append(etag)
                offset += UInt64(chunk.count)
                part += 1
                progress(offset)
            }
            var xml = "<CompleteMultipartUpload>"
            for (i, e) in etags.enumerated() { xml += "<Part><PartNumber>\(i + 1)</PartNumber><ETag>\(Self.xmlEscape(e))</ETag></Part>" }
            xml += "</CompleteMultipartUpload>"
            let (r, b) = try await send("POST", bucket: bucket, key: key, query: [URLQueryItem(name: "uploadId", value: uploadID)],
                                        body: Data(xml.utf8))
            // CompleteMultipartUpload can fail with a 200 status and an <Error> body.
            guard r.statusCode == 200, XMLTree.parse(b)?.name != "Error" else { throw Self.error(r, b) }
        } catch {
            // Don't leave the uploaded parts behind (they cost storage until aborted).
            let session = self
            Task.detached { _ = try? await session.send("DELETE", bucket: bucket, key: key, query: [URLQueryItem(name: "uploadId", value: uploadID)]) }
            throw error
        }
    }

    // MARK: - S3 operations

    struct Object { var key: String; var size: UInt64; var modified: Date? }
    struct ListPage { var files: [Object] = []; var folders: [String] = []; var nextToken: String?; var hasMore = false }

    func list(bucket: String, prefix: String, delimiter: String?, token: String? = nil, maxKeys: Int? = nil) async throws -> ListPage {
        var q = [URLQueryItem(name: "list-type", value: "2"), URLQueryItem(name: "prefix", value: prefix)]
        if let delimiter { q.append(URLQueryItem(name: "delimiter", value: delimiter)) }
        if let token { q.append(URLQueryItem(name: "continuation-token", value: token)) }
        if let maxKeys { q.append(URLQueryItem(name: "max-keys", value: String(maxKeys))) }
        let (resp, body) = try await send("GET", bucket: bucket, key: "", query: q)
        guard resp.statusCode == 200, let root = XMLTree.parse(body) else { throw Self.error(resp, body) }
        var page = ListPage()
        for c in root.children("Contents") {
            guard let k = c.value("Key") else { continue }
            page.files.append(Object(key: k, size: UInt64(c.value("Size") ?? "") ?? 0, modified: c.value("LastModified").flatMap(Self.isoDate)))
        }
        page.folders = root.children("CommonPrefixes").compactMap { $0.value("Prefix") }
        page.hasMore = root.value("IsTruncated") == "true"
        page.nextToken = page.hasMore ? root.value("NextContinuationToken") : nil
        return page
    }

    func listBuckets() async throws -> [(name: String, created: Date?)] {
        let (resp, body) = try await send("GET", bucket: nil, key: "")
        guard resp.statusCode == 200, let root = XMLTree.parse(body) else { throw Self.error(resp, body) }
        return (root.child("Buckets")?.children("Bucket") ?? []).compactMap { b in
            b.value("Name").map { ($0, b.value("CreationDate").flatMap(Self.isoDate)) }
        }
    }

    private func objectExists(bucket: String, key: String) async throws -> Bool {
        let (resp, body) = try await send("HEAD", bucket: bucket, key: key)
        if resp.statusCode == 200 { return true }
        if resp.statusCode == 404 { return false }
        throw Self.error(resp, body)
    }

    private func allKeys(bucket: String, prefix: String) async throws -> [String] {
        var keys: [String] = []
        var token: String?
        repeat {
            try Task.checkCancellation()
            let page = try await list(bucket: bucket, prefix: prefix, delimiter: nil, token: token)
            keys += page.files.map(\.key)
            token = page.nextToken
        } while token != nil
        return keys
    }

    private func copy(bucket: String, key: String, toBucket: String, toKey: String) async throws {
        let source = "/\(bucket)/" + S3Signer.encode(key, keepSlash: true)
        let (resp, body) = try await send("PUT", bucket: toBucket, key: toKey, headers: ["x-amz-copy-source": source], body: Data())
        // CopyObject can fail with a 200 status and an <Error> body.
        guard resp.statusCode == 200, XMLTree.parse(body)?.name != "Error" else { throw Self.error(resp, body) }
    }

    private func deleteKeys(bucket: String, _ keys: [String]) async throws {
        var rest = keys[...]
        while !rest.isEmpty {
            try Task.checkCancellation()
            let batch = rest.prefix(1000)
            rest = rest.dropFirst(batch.count)
            var xml = "<Delete><Quiet>true</Quiet>"
            for k in batch { xml += "<Object><Key>\(Self.xmlEscape(k))</Key></Object>" }
            xml += "</Delete>"
            let data = Data(xml.utf8)
            let md5 = Data(Insecure.MD5.hash(data: data)).base64EncodedString()
            let (resp, body) = try await send("POST", bucket: bucket, key: "", query: [URLQueryItem(name: "delete", value: "")],
                                              headers: ["Content-MD5": md5, "Content-Type": "application/xml"], body: data)
            guard resp.statusCode == 200, let root = XMLTree.parse(body) else { throw Self.error(resp, body) }
            if let e = root.children("Error").first {
                throw S3Error(status: 200, code: e.value("Code") ?? "", message: "Couldn't delete \(e.value("Key") ?? "an object"): \(e.value("Message") ?? "")")
            }
        }
    }

    // MARK: - HTTP

    private var isAWS: Bool { (settings.endpoint ?? "").isEmpty }

    private func credentials() async throws -> S3Credentials {
        if let c = lock.withLock({ cachedCredentials }), (c.expiration.map { $0.timeIntervalSinceNow > 300 } ?? true) { return c }
        let c = try await credentialProvider()
        lock.withLock { cachedCredentials = c }
        return c
    }

    /// The bucket's own region. AWS answers a HEAD on the bucket with `x-amz-bucket-region`, even when access is denied.
    private func region(for bucket: String?) async throws -> String {
        guard let bucket, isAWS else { return settings.region }
        if let r = lock.withLock({ bucketRegions[bucket] }) { return r }
        let creds = try await credentials()
        var req = URLRequest(url: url(bucket: bucket, key: "", query: [], region: settings.region))
        req.httpMethod = "HEAD"
        S3Signer.sign(&req, credentials: creds, region: settings.region, payloadHash: S3Signer.emptySHA256)
        let (resp, _) = try await delegate.run(try makeTask(req, body: nil, bodyFile: nil), sent: nil, sink: nil)
        let r = resp.value(forHTTPHeaderField: "x-amz-bucket-region") ?? settings.region
        lock.withLock { bucketRegions[bucket] = r }
        return r
    }

    func url(bucket: String?, key: String, query: [URLQueryItem], region: String) -> URL {
        var c: URLComponents
        if let e = settings.endpoint, !e.isEmpty, let parsed = URLComponents(string: e.hasPrefix("http") ? e : "https://" + e) {
            c = parsed
        } else {
            c = URLComponents()
            c.scheme = "https"
            c.host = "s3.\(region).amazonaws.com"
        }
        var path = ""
        if let bucket {
            // Virtual-hosted style unless the bucket name has dots (breaks TLS) or path style was asked for.
            if isAWS && !settings.pathStyle && !bucket.contains(".") {
                c.host = "\(bucket).\(c.host ?? "")"
            } else {
                path = "/" + bucket
            }
        }
        let base = c.percentEncodedPath.hasSuffix("/") ? String(c.percentEncodedPath.dropLast()) : c.percentEncodedPath
        c.percentEncodedPath = base + path + "/" + S3Signer.encode(key, keepSlash: true)
        if !query.isEmpty {
            c.percentEncodedQuery = query.map { "\(S3Signer.encode($0.name))=\(S3Signer.encode($0.value ?? ""))" }.joined(separator: "&")
        }
        return c.url!
    }

    /// Sends one signed request. Error statuses are returned (not thrown) with their body so callers can decide.
    @discardableResult
    func send(_ method: String, bucket: String?, key: String, query: [URLQueryItem] = [], headers: [String: String] = [:],
              body: Data? = nil, bodyFile: URL? = nil, sent: ((Int64) -> Void)? = nil,
              sink: ((HTTPURLResponse, Data) throws -> Void)? = nil) async throws -> (HTTPURLResponse, Data) {
        if isClosed { throw SFTPError.connectionClosed("The S3 connection was closed") }
        let creds = try await credentials()
        let region = try await region(for: bucket)
        var req = URLRequest(url: url(bucket: bucket, key: key, query: query, region: region))
        req.httpMethod = method
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let hash: String
        if let body { hash = S3Signer.sha256Hex(body) } else if bodyFile != nil { hash = S3Signer.unsignedPayload } else { hash = S3Signer.emptySHA256 }
        if let bodyFile, let n = (try? FileManager.default.attributesOfItem(atPath: bodyFile.path))?[.size] as? NSNumber {
            req.setValue(n.stringValue, forHTTPHeaderField: "Content-Length")
        }
        S3Signer.sign(&req, credentials: creds, region: region, payloadHash: hash)

        return try await delegate.run(try makeTask(req, body: body, bodyFile: bodyFile), sent: sent, sink: sink)
    }

    static func error(_ resp: HTTPURLResponse, _ body: Data) -> Error {
        let root = XMLTree.parse(body)
        let code = root?.value("Code") ?? ""
        let message = root?.value("Message") ?? ""
        if resp.statusCode == 404 && (code.isEmpty || code == "NoSuchKey") {
            return SFTPError.status(code: SFTPStatusCode.noSuchFile.rawValue, message: message)
        }
        if code.isEmpty && resp.statusCode == 403 { return S3Error(status: 403, code: "AccessDenied", message: "") }
        return S3Error(status: resp.statusCode, code: code, message: message)
    }

    static let noBucketDeletes = S3Error(status: 0, code: "", message: "Ferry doesn't delete or rename buckets. Use the AWS console for that.")

    // MARK: - Helpers

    static let dirAttrs = SFTPAttributes(permissions: 0o040755)
    static func dirAttrs(modified: Date?) -> SFTPAttributes {
        SFTPAttributes(permissions: 0o040755, mtime: modified.map { UInt32(clamping: Int($0.timeIntervalSince1970)) })
    }
    static func fileAttrs(size: UInt64, modified: Date?) -> SFTPAttributes {
        let t = modified.map { UInt32(clamping: Int($0.timeIntervalSince1970)) }
        return SFTPAttributes(size: size, permissions: 0o100644, atime: t, mtime: t)
    }

    static func isoDate(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    static func httpDate(_ s: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f.date(from: s)
    }

    static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}

// MARK: - URLSession plumbing

/// Routes delegate callbacks to the request that's waiting for them, so one session (and its
/// connections) serves every request while bodies stream straight to disk with progress.
private final class SessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    final class Pending {
        var response: HTTPURLResponse?
        var buffer = Data()
        var sinkError: Error?
        let sent: ((Int64) -> Void)?
        let sink: ((HTTPURLResponse, Data) throws -> Void)?
        let done: CheckedContinuation<(HTTPURLResponse, Data), Error>
        init(sent: ((Int64) -> Void)?, sink: ((HTTPURLResponse, Data) throws -> Void)?, done: CheckedContinuation<(HTTPURLResponse, Data), Error>) {
            self.sent = sent; self.sink = sink; self.done = done
        }
    }

    private let lock = NSLock()
    private var pending: [Int: Pending] = [:]

    func run(_ task: URLSessionTask, sent: ((Int64) -> Void)?, sink: ((HTTPURLResponse, Data) throws -> Void)?) async throws -> (HTTPURLResponse, Data) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                lock.withLock { pending[task.taskIdentifier] = Pending(sent: sent, sink: sink, done: cont) }
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func entry(_ task: URLSessionTask) -> Pending? { lock.withLock { pending[task.taskIdentifier] } }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        entry(dataTask)?.response = response as? HTTPURLResponse
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let p = entry(dataTask) else { return }
        if let sink = p.sink, let r = p.response, (200..<300).contains(r.statusCode) {
            do { try sink(r, data) } catch { p.sinkError = error; dataTask.cancel() }
        } else if p.buffer.count < 4 << 20 {
            p.buffer.append(data)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        entry(task)?.sent?(totalBytesSent)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let p = lock.withLock({ pending.removeValue(forKey: task.taskIdentifier) }) else { return }
        if let e = p.sinkError { p.done.resume(throwing: e); return }
        if let error {
            if (error as? URLError)?.code == .cancelled { p.done.resume(throwing: CancellationError()); return }
            p.done.resume(throwing: error); return
        }
        guard let r = p.response ?? task.response as? HTTPURLResponse else {
            p.done.resume(throwing: URLError(.badServerResponse)); return
        }
        p.done.resume(returning: (r, p.buffer))
    }
}

// MARK: - Minimal XML

/// Just enough XML for S3's responses.
final class XMLTree: NSObject, XMLParserDelegate {
    let name: String
    var text = ""
    var childNodes: [XMLTree] = []
    init(name: String) { self.name = name }

    func child(_ n: String) -> XMLTree? { childNodes.first { $0.name == n } }
    func children(_ n: String) -> [XMLTree] { childNodes.filter { $0.name == n } }
    /// Text of the first descendant with this name (depth-first).
    func value(_ n: String) -> String? {
        for c in childNodes {
            if c.name == n { return c.text }
            if let v = c.value(n) { return v }
        }
        return nil
    }

    static func parse(_ data: Data) -> XMLTree? {
        guard !data.isEmpty else { return nil }
        let builder = Builder()
        let p = XMLParser(data: data)
        p.delegate = builder
        p.shouldResolveExternalEntities = false
        guard p.parse() else { return nil }
        return builder.root
    }

    private final class Builder: NSObject, XMLParserDelegate {
        var root: XMLTree?
        var stack: [XMLTree] = []
        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            let n = XMLTree(name: elementName)
            if let top = stack.last { top.childNodes.append(n) } else { root = n }
            stack.append(n)
        }
        func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.text += string }
        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            _ = stack.popLast()
        }
    }
}
