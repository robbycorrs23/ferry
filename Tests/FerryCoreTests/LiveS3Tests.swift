import XCTest
@testable import FerryCore

/// Read-only smoke test against real S3 with an AWS CLI profile. Runs only when FERRY_LIVE_S3_PROFILE is set.
/// It lists buckets and the top level of the first one; it never writes anything.
final class LiveS3Tests: XCTestCase {
    func testListBucketsWithProfile() async throws {
        guard let profile = ProcessInfo.processInfo.environment["FERRY_LIVE_S3_PROFILE"] else { throw XCTSkip("no live S3 profile") }
        let settings = S3Settings(profile: profile, region: AWSProfiles.region(for: profile) ?? "us-east-1")
        let fs = S3FileSystem(settings: settings, credentials: { try await AWSProfiles.credentials(for: profile) })
        defer { fs.close() }
        let t0 = Date()
        try await fs.start()
        let buckets = try await fs.listDirectory("/")
        print("LIVE S3: signed in and listed \(buckets.count) bucket(s) in \(String(format: "%.2f", Date().timeIntervalSince(t0)))s")
        var denied = 0
        for b in buckets {
            let t1 = Date()
            let top: [SFTPName]
            do { top = try await fs.listDirectory("/" + b.filename) } catch let e as S3Error where e.code == "AccessDenied" { denied += 1; continue }
            let files = top.filter { !$0.attrs.isDirectory }.count
            print("LIVE S3: a readable bucket's top level has \(top.count - files) folder(s) and \(files) file(s), listed in \(String(format: "%.2f", Date().timeIntervalSince(t1)))s (region discovery included); \(denied) bucket(s) before it were access-denied")
            if let f = top.first(where: { !$0.attrs.isDirectory }) {
                let a = try await fs.stat("/" + b.filename + "/" + f.filename)
                print("LIVE S3: HEAD on a file returned size \(a.size ?? 0), dated \(a.modified.map { "\($0)" } ?? "nil")")
            }
            return
        }
        print("LIVE S3: all \(denied) bucket(s) refused listing for this profile")
    }
}
