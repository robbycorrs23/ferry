import XCTest
@testable import FerryCore

/// Examples from AWS's "Signature Calculations for the Authorization Header" (S3 API reference).
final class S3SignerTests: XCTestCase {
    let creds = S3Credentials(accessKeyID: "AKIAIOSFODNN7EXAMPLE", secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY")
    let date = Date(timeIntervalSince1970: 1369353600) // 2013-05-24T00:00:00Z

    func testGetObjectWithRange() {
        var r = URLRequest(url: URL(string: "https://examplebucket.s3.amazonaws.com/test.txt")!)
        r.setValue("bytes=0-9", forHTTPHeaderField: "Range")
        S3Signer.sign(&r, credentials: creds, region: "us-east-1", payloadHash: S3Signer.emptySHA256, date: date)
        XCTAssertEqual(r.value(forHTTPHeaderField: "Authorization"),
                       "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request, SignedHeaders=host;range;x-amz-content-sha256;x-amz-date, Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41")
    }

    func testListObjectsQueryIsSorted() {
        var r = URLRequest(url: URL(string: "https://examplebucket.s3.amazonaws.com/?max-keys=2&prefix=J")!)
        S3Signer.sign(&r, credentials: creds, region: "us-east-1", payloadHash: S3Signer.emptySHA256, date: date)
        XCTAssertEqual(r.value(forHTTPHeaderField: "Authorization"),
                       "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature=34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7")
    }

    func testEncodesKeysLikeAWS() {
        XCTAssertEqual(S3Signer.encode("a b/c+d~é.txt", keepSlash: true), "a%20b/c%2Bd~%C3%A9.txt")
        XCTAssertEqual(S3Signer.encode("a/b"), "a%2Fb")
    }
}
