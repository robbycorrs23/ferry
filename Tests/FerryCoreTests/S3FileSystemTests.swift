import XCTest
import CryptoKit
@testable import FerryCore

final class S3FileSystemTests: XCTestCase {
    var fs: S3FileSystem!
    var dir: URL!

    override func setUp() {
        FakeS3.reset()
        fs = S3FileSystem(settings: S3Settings(region: "us-east-1"),
                          credentials: { S3Credentials(accessKeyID: "AKIDTEST", secretAccessKey: "secret") },
                          protocolClasses: [FakeS3.self])
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ferry-s3-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        XCTAssertEqual(FakeS3.problems, [], "the fake S3 saw bad requests")
        try? FileManager.default.removeItem(at: dir)
        S3FileSystem.multipartThreshold = 64 << 20
        S3FileSystem.minPartSize = 16 << 20
    }

    private func file(_ name: String, _ text: String) -> URL {
        let u = dir.appendingPathComponent(name)
        try! Data(text.utf8).write(to: u)
        return u
    }

    private func names(_ p: String) async throws -> [String] {
        try await fs.listDirectory(p).map { ($0.attrs.isDirectory ? "dir:" : "") + $0.filename }.sorted()
    }

    func testRootListsBucketsAndPathsResolve() async throws {
        try await fs.start()
        do { let v = try await names("/"); XCTAssertEqual(v, ["dir:logs", "dir:site"]) }
        do { let v = try await fs.realpath("."); XCTAssertEqual(v, "/") }
        do { let v = try await fs.realpath("/site/a/../b/./c/"); XCTAssertEqual(v, "/site/b/c") }

        let scoped = S3FileSystem(settings: S3Settings(region: "us-east-1", bucket: "site"),
                                  credentials: { S3Credentials(accessKeyID: "AKIDTEST", secretAccessKey: "s") }, protocolClasses: [FakeS3.self])
        try await scoped.start()
        do { let v = try await scoped.realpath("."); XCTAssertEqual(v, "/site", "a bucket-only connection starts in its bucket") }
        do { let v = try await scoped.realpath("css"); XCTAssertEqual(v, "/site/css") }
    }

    func testUploadListStatDownload() async throws {
        var last: UInt64 = 0
        try await fs.put(from: file("index.html", "<h1>hi</h1>"), to: "/site/index.html", progress: { last = $0 })
        XCTAssertEqual(last, 11)
        XCTAssertEqual(FakeS3.buckets["site"]?["index.html"]?.contentType, "text/html", "content type comes from the extension")
        try await fs.put(from: file("a.css", "body{}"), to: "/site/assets/css/a.css", progress: { _ in })

        do { let v = try await names("/site"); XCTAssertEqual(v, ["dir:assets", "index.html"]) }
        do { let v = try await names("/site/assets"); XCTAssertEqual(v, ["dir:css"]) }
        let a = try await fs.stat("/site/index.html")
        XCTAssertEqual(a.size, 11)
        XCTAssertTrue(a.isRegularFile)
        XCTAssertNotNil(a.modified)
        do { let v = try await fs.stat("/site/assets").isDirectory; XCTAssertTrue(v) }

        do { _ = try await fs.stat("/site/nope"); XCTFail("expected no such file") }
        catch let e as SFTPError { XCTAssertTrue(e.isNoSuchFile) }
        do { let v = try await fs.exists("/site/nope"); XCTAssertFalse(v) }
        do { _ = try await fs.listDirectory("/site/missing"); XCTFail("listing a missing folder should fail") }
        catch let e as SFTPError { XCTAssertTrue(e.isNoSuchFile) }

        let out = dir.appendingPathComponent("down.html")
        try await fs.get(remote: "/site/index.html", to: out, progress: { _ in })
        XCTAssertEqual(try String(contentsOf: out, encoding: .utf8), "<h1>hi</h1>")
    }

    func testKeysWithSpacesAndUnicode() async throws {
        try await fs.put(from: file("x.txt", "ok"), to: "/site/My Folder/naïve + plan.txt", progress: { _ in })
        do { let v = try await names("/site/My Folder"); XCTAssertEqual(v, ["naïve + plan.txt"]) }
        do { let v = try await fs.stat("/site/My Folder/naïve + plan.txt").size; XCTAssertEqual(v, 2) }
    }

    func testPaginationAndUnsafeNamesAreSkipped() async throws {
        FakeS3.pageSize = 2
        for i in 0..<5 { FakeS3.buckets["site"]!["f\(i).txt"] = .init(data: Data("x".utf8), modified: Date()) }
        FakeS3.buckets["site"]!["../evil.sh"] = .init(data: Data(), modified: Date())
        FakeS3.buckets["site"]!["a//b"] = .init(data: Data(), modified: Date())
        let n = try await names("/site")
        XCTAssertEqual(n.filter { $0.hasPrefix("f") }.count, 5, "all pages are read")
        XCTAssertFalse(n.contains { $0.contains("..") }, "a key that would escape the download folder is hidden: \(n)")
    }

    func testFoldersRenameAndDelete() async throws {
        try await fs.mkdir("/site/empty")
        XCTAssertNotNil(FakeS3.buckets["site"]?["empty/"], "an empty folder is a zero-byte marker like the AWS console makes")
        do { let v = try await names("/site"); XCTAssertEqual(v, ["dir:empty"]) }
        do { let v = try await names("/site/empty"); XCTAssertEqual(v, [], "the marker itself isn't listed as a file") }

        for p in ["old/a.txt", "old/sub/b.txt"] { try await fs.put(from: file("t", p), to: "/site/" + p, progress: { _ in }) }
        try await fs.rename("/site/old", to: "/site/new")
        XCTAssertEqual(Set(FakeS3.buckets["site"]!.keys), ["empty/", "new/a.txt", "new/sub/b.txt"])
        try await fs.rename("/site/new/a.txt", to: "/site/new/renamed.txt")
        XCTAssertNotNil(FakeS3.buckets["site"]?["new/renamed.txt"])

        try await fs.removeRecursive("/site/new")
        XCTAssertEqual(Set(FakeS3.buckets["site"]!.keys), ["empty/"])
        do { try await fs.removeRecursive("/site"); XCTFail("must not delete a whole bucket") } catch {}
    }

    func testMultipartUploadForLargeFiles() async throws {
        S3FileSystem.multipartThreshold = 100
        S3FileSystem.minPartSize = 64
        let big = dir.appendingPathComponent("big.bin")
        let data = Data((0..<300).map { UInt8($0 % 251) })
        try data.write(to: big)
        var seen: [UInt64] = []
        try await fs.put(from: big, to: "/logs/big.bin", progress: { seen.append($0) })
        XCTAssertEqual(FakeS3.buckets["logs"]?["big.bin"]?.data, data, "parts are reassembled in order")
        XCTAssertEqual(seen.last, 300)
        XCTAssertEqual(FakeS3.requests.filter { $0.contains("partNumber") }.count, 5)
        XCTAssertEqual(FakeS3.uploads.count, 0, "the upload was completed, not left open")
    }

    func testResumedDownloadUsesRange() async throws {
        FakeS3.buckets["site"]!["v.bin"] = .init(data: Data("0123456789".utf8), modified: Date())
        let out = dir.appendingPathComponent("v.bin")
        try Data("01234".utf8).write(to: out)
        try await fs.get(remote: "/site/v.bin", to: out, offset: 5, progress: { _ in })
        XCTAssertEqual(try String(contentsOf: out, encoding: .utf8), "0123456789")

        // A server that ignores Range must not produce a doubled file.
        FakeS3.ignoreRange = true
        try Data("01234".utf8).write(to: out)
        try await fs.get(remote: "/site/v.bin", to: out, offset: 5, progress: { _ in })
        XCTAssertEqual(try String(contentsOf: out, encoding: .utf8), "0123456789")
    }

    func testPermissionsAreRefusedClearly() async throws {
        do { try await fs.setPermissions("/site/x", 0o644); XCTFail() } catch {
            XCTAssertTrue(error.localizedDescription.contains("permissions"))
        }
        XCTAssertFalse(fs.capabilities.contains(.shell))
    }

    func testClosingDuringRequestsDoesNotCrash() async throws {
        for i in 0..<50 { FakeS3.buckets["site"]!["f\(i)"] = .init(data: Data("x".utf8), modified: Date()) }
        let fs = self.fs!
        let listings = (0..<20).map { _ in Task { try? await fs.listDirectory("/site") } }
        fs.close()
        for t in listings { _ = await t.value }
        do { _ = try await fs.listDirectory("/site"); XCTFail("a closed connection must refuse requests") }
        catch let e as SFTPError { if case .connectionClosed = e {} else { XCTFail("\(e)") } }
    }

    func testS3URLParsing() {
        let (s, p) = S3Settings.parseURL("s3://my-site.example/assets/css/")!
        XCTAssertEqual(s.bucket, "my-site.example")
        XCTAssertEqual(p, "/my-site.example/assets/css")
        XCTAssertNil(S3Settings.parseURL("s3://Bad_Bucket"))
        XCTAssertNil(S3Settings.parseURL("user@host"))
    }

    func testDottedBucketsUsePathStyle() {
        let u = fs.url(bucket: "my.site", key: "a b.txt", query: [], region: "eu-west-1")
        XCTAssertEqual(u.absoluteString, "https://s3.eu-west-1.amazonaws.com/my.site/a%20b.txt")
        let v = fs.url(bucket: "plain", key: "a.txt", query: [], region: "eu-west-1")
        XCTAssertEqual(v.absoluteString, "https://plain.s3.eu-west-1.amazonaws.com/a.txt")
        let custom = S3FileSystem(settings: S3Settings(region: "auto", endpoint: "https://acct.r2.cloudflarestorage.com"),
                                  credentials: { S3Credentials(accessKeyID: "a", secretAccessKey: "b") })
        XCTAssertEqual(custom.url(bucket: "b", key: "k", query: [], region: "auto").absoluteString,
                       "https://acct.r2.cloudflarestorage.com/b/k")
    }

    func testAWSProfileParsing() {
        let ini = AWSProfiles.parseINI("""
        [default]
        aws_access_key_id = AKIA1
        aws_secret_access_key=abc
        [profile client-a]
        region = eu-west-2
        sso_session = x
        """)
        XCTAssertEqual(ini["default"]?["aws_access_key_id"], "AKIA1")
        XCTAssertEqual(ini["default"]?["aws_secret_access_key"], "abc")
        XCTAssertEqual(ini["client-a"]?["region"], "eu-west-2")
    }
}
