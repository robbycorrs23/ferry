#if DEBUG
import Foundation
import CryptoKit

/// Debug builds only: an in-memory S3 that speaks enough of the REST API (ListObjectsV2, ListBuckets, Head/Get/Put/Copy/Delete,
/// DeleteObjects, multipart) to exercise S3FileSystem without a network. It also checks every request is
/// signed and that signed payload hashes match the bodies.
public final class FakeS3: URLProtocol, @unchecked Sendable {
    public struct Object {
        public var data: Data; public var modified: Date; public var contentType: String?
        public init(data: Data, modified: Date, contentType: String? = nil) { self.data = data; self.modified = modified; self.contentType = contentType }
    }
    nonisolated(unsafe) public static var buckets: [String: [String: Object]] = [:]
    nonisolated(unsafe) public static var uploads: [String: [Int: Data]] = [:]
    nonisolated(unsafe) public static var pageSize = 1000
    nonisolated(unsafe) public static var requests: [String] = []
    nonisolated(unsafe) public static var problems: [String] = []
    nonisolated(unsafe) public static var ignoreRange = false
    public static let lock = NSLock()

    public static func reset() {
        buckets = ["site": [:], "logs": [:]]
        uploads = [:]; pageSize = 1000; requests = []; problems = []; ignoreRange = false
    }

    override public class func canInit(with request: URLRequest) -> Bool { true }
    override public class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override public func stopLoading() {}

    override public func startLoading() {
        let (status, headers, body) = Self.lock.withLock { handle() }
        let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
        client?.urlProtocolDidFinishLoading(self)
    }

    private func readBody() -> Data {
        if let b = request.httpBody { return b }
        guard let s = request.httpBodyStream else { return Data() }
        s.open(); defer { s.close() }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = s.read(&buf, maxLength: buf.count)
            if n <= 0 { break }
            out.append(buf, count: n)
        }
        return out
    }

    private static func xml(_ s: String) -> Data { Data(("<?xml version=\"1.0\" encoding=\"UTF-8\"?>" + s).utf8) }
    private static func err(_ status: Int, _ code: String) -> (Int, [String: String], Data) {
        (status, [:], xml("<Error><Code>\(code)</Code><Message>\(code)</Message></Error>"))
    }
    private static func esc(_ s: String) -> String { S3FileSystem.xmlEscape(s) }
    private static func iso(_ d: Date) -> String { ISO8601DateFormatter().string(from: d) }

    private func handle() -> (Int, [String: String], Data) {
        let url = request.url!
        let method = request.httpMethod ?? "GET"
        let body = readBody()
        guard let auth = request.value(forHTTPHeaderField: "Authorization"), auth.hasPrefix("AWS4-HMAC-SHA256 Credential=AKIDTEST/") else {
            Self.problems.append("unsigned \(method) \(url)")
            return Self.err(403, "AccessDenied")
        }
        let hash = request.value(forHTTPHeaderField: "x-amz-content-sha256") ?? ""
        if hash != S3Signer.unsignedPayload && hash != S3Signer.sha256Hex(body) {
            Self.problems.append("payload hash mismatch for \(method) \(url)")
        }
        // Bucket from a virtual-hosted name (bucket.s3.region.amazonaws.com) or the first path segment.
        let host = url.host ?? ""
        var path = URLComponents(url: url, resolvingAgainstBaseURL: false)!.percentEncodedPath
        var bucket: String?
        if host.hasPrefix("s3.") || !host.hasSuffix("amazonaws.com") {
            let parts = path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: true)
            bucket = parts.first.map(String.init)
            path = parts.count > 1 ? "/" + parts[1] : "/"
        } else {
            bucket = String(host.prefix(while: { $0 != "." }))
        }
        let key = String(path.dropFirst()).removingPercentEncoding ?? ""
        let q = Dictionary((URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems ?? []).map { ($0.name, $0.value ?? "") },
                           uniquingKeysWith: { a, _ in a })
        Self.requests.append("\(method) \(bucket ?? "-") \(key) \(q.keys.sorted().joined(separator: ","))")

        guard let b = bucket else {
            let list = Self.buckets.keys.sorted().map { "<Bucket><Name>\($0)</Name><CreationDate>2024-01-01T00:00:00.000Z</CreationDate></Bucket>" }.joined()
            return (200, [:], Self.xml("<ListAllMyBucketsResult><Buckets>\(list)</Buckets></ListAllMyBucketsResult>"))
        }
        guard Self.buckets[b] != nil else { return Self.err(404, "NoSuchBucket") }

        if key.isEmpty {
            if method == "HEAD" { return (200, ["x-amz-bucket-region": "us-east-1"], Data()) }
            if method == "POST", q["delete"] != nil {
                let tree = XMLTree.parse(body)
                let md5 = Data(Insecure.MD5.hash(data: body)).base64EncodedString()
                if request.value(forHTTPHeaderField: "Content-MD5") != md5 { Self.problems.append("bad Content-MD5") }
                for o in tree?.children("Object") ?? [] { if let k = o.value("Key") { Self.buckets[b]![k] = nil } }
                return (200, [:], Self.xml("<DeleteResult></DeleteResult>"))
            }
            if q["list-type"] == "2" { return list(b, q) }
        }

        if method == "POST", q["uploads"] != nil {
            let id = UUID().uuidString
            Self.uploads[id] = [:]
            return (200, [:], Self.xml("<InitiateMultipartUploadResult><UploadId>\(id)</UploadId></InitiateMultipartUploadResult>"))
        }
        if method == "PUT", let n = q["partNumber"].flatMap(Int.init), let id = q["uploadId"] {
            Self.uploads[id]?[n] = body
            return (200, ["ETag": "\"etag-\(n)\""], Data())
        }
        if method == "POST", let id = q["uploadId"], let parts = Self.uploads[id] {
            let listed = (XMLTree.parse(body)?.children("Part") ?? []).compactMap { $0.value("PartNumber").flatMap(Int.init) }
            if listed != Array(1...parts.count) { Self.problems.append("multipart parts listed out of order: \(listed)") }
            Self.buckets[b]![key] = Object(data: parts.keys.sorted().reduce(Data()) { $0 + parts[$1]! }, modified: Date(), contentType: nil)
            Self.uploads[id] = nil
            return (200, [:], Self.xml("<CompleteMultipartUploadResult><Key>\(Self.esc(key))</Key></CompleteMultipartUploadResult>"))
        }
        if method == "DELETE", let id = q["uploadId"] { Self.uploads[id] = nil; return (204, [:], Data()) }

        switch method {
        case "HEAD":
            guard let o = Self.buckets[b]![key] else { return (404, [:], Data()) }
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "GMT")
            f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            return (200, ["Content-Length": String(o.data.count), "Last-Modified": f.string(from: o.modified)], Data())
        case "GET":
            guard let o = Self.buckets[b]![key] else { return Self.err(404, "NoSuchKey") }
            if !Self.ignoreRange, let r = request.value(forHTTPHeaderField: "Range"), r.hasPrefix("bytes="),
               let start = Int(r.dropFirst(6).dropLast()) {
                if start >= o.data.count { return (416, [:], Data()) }
                return (206, [:], o.data.subdata(in: start..<o.data.count))
            }
            return (200, [:], o.data)
        case "PUT":
            if let src = request.value(forHTTPHeaderField: "x-amz-copy-source") {
                let parts = src.dropFirst().split(separator: "/", maxSplits: 1).map(String.init)
                guard parts.count == 2, let o = Self.buckets[parts[0]]?[parts[1].removingPercentEncoding ?? ""] else { return Self.err(404, "NoSuchKey") }
                Self.buckets[b]![key] = Object(data: o.data, modified: Date(), contentType: o.contentType)
                return (200, [:], Self.xml("<CopyObjectResult><ETag>\"x\"</ETag></CopyObjectResult>"))
            }
            Self.buckets[b]![key] = Object(data: body, modified: Date(), contentType: request.value(forHTTPHeaderField: "Content-Type"))
            return (200, ["ETag": "\"e\""], Data())
        case "DELETE":
            Self.buckets[b]![key] = nil
            return (204, [:], Data())
        default:
            return Self.err(400, "NotImplemented")
        }
    }

    private func list(_ b: String, _ q: [String: String]) -> (Int, [String: String], Data) {
        let prefix = q["prefix"] ?? ""
        let delimiter = q["delimiter"]
        let maxKeys = min(Int(q["max-keys"] ?? "") ?? 1000, Self.pageSize)
        var entries: [(String, Bool)] = []   // (key or common prefix, isPrefix)
        var seen = Set<String>()
        for k in Self.buckets[b]!.keys.sorted() where k.hasPrefix(prefix) {
            let rest = k.dropFirst(prefix.count)
            if let d = delimiter, let i = rest.range(of: d) {
                let cp = prefix + rest[..<i.upperBound]
                if seen.insert(cp).inserted { entries.append((cp, true)) }
            } else {
                entries.append((k, false))
            }
        }
        let start = Int(q["continuation-token"] ?? "") ?? 0
        let page = entries.dropFirst(start).prefix(maxKeys)
        let truncated = start + page.count < entries.count
        var x = "<ListBucketResult><Name>\(b)</Name><Prefix>\(Self.esc(prefix))</Prefix><KeyCount>\(page.count)</KeyCount><IsTruncated>\(truncated)</IsTruncated>"
        if truncated { x += "<NextContinuationToken>\(start + page.count)</NextContinuationToken>" }
        for (k, isPrefix) in page {
            if isPrefix { x += "<CommonPrefixes><Prefix>\(Self.esc(k))</Prefix></CommonPrefixes>" }
            else {
                let o = Self.buckets[b]![k]!
                x += "<Contents><Key>\(Self.esc(k))</Key><LastModified>\(Self.iso(o.modified))</LastModified><Size>\(o.data.count)</Size></Contents>"
            }
        }
        return (200, [:], Self.xml(x + "</ListBucketResult>"))
    }
}

#endif
