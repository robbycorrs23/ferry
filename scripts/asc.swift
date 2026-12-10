// Minimal App Store Connect API client (no dependencies).
//   swift scripts/asc.swift GET '/v1/certificates?limit=50'
//   swift scripts/asc.swift POST /v1/certificates body.json
// Uses the API key at ~/.appstoreconnect/private_keys/AuthKey_<ASC_KEY_ID>.p8.
// ASC_ISSUER_ID comes from the environment or scripts/asc.local (git-ignored).
import Foundation
import CryptoKit

func env(_ k: String) -> String? { ProcessInfo.processInfo.environment[k] }
let here = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
var local: [String: String] = [:]
if let text = try? String(contentsOf: here.appendingPathComponent("asc.local"), encoding: .utf8) {
    for line in text.split(separator: "\n") where line.contains("=") {
        let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        local[parts[0]] = parts[1]
    }
}
guard let keyID = env("ASC_KEY_ID") ?? local["ASC_KEY_ID"] else {
    FileHandle.standardError.write("Set ASC_KEY_ID or add it to scripts/asc.local\n".data(using: .utf8)!); exit(2)
}
guard let issuer = env("ASC_ISSUER_ID") ?? local["ASC_ISSUER_ID"] else {
    FileHandle.standardError.write("Set ASC_ISSUER_ID or create scripts/asc.local\n".data(using: .utf8)!); exit(2)
}
let keyPath = NSString(string: "~/.appstoreconnect/private_keys/AuthKey_\(keyID).p8").expandingTildeInPath

func b64url(_ d: Data) -> String {
    d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

let pem = try String(contentsOfFile: keyPath, encoding: .utf8)
let key = try P256.Signing.PrivateKey(pemRepresentation: pem)
let now = Int(Date().timeIntervalSince1970)
let header = try JSONSerialization.data(withJSONObject: ["alg": "ES256", "kid": keyID, "typ": "JWT"])
let claims = try JSONSerialization.data(withJSONObject: ["iss": issuer, "iat": now, "exp": now + 1000, "aud": "appstoreconnect-v1"])
let signingInput = b64url(header) + "." + b64url(claims)
let sig = try key.signature(for: Data(signingInput.utf8))
let jwt = signingInput + "." + b64url(sig.rawRepresentation)

let method = CommandLine.arguments[1]
var req = URLRequest(url: URL(string: "https://api.appstoreconnect.apple.com" + CommandLine.arguments[2])!)
req.httpMethod = method
req.setValue("Bearer \(jwt)", forHTTPHeaderField: "Authorization")
if CommandLine.arguments.count > 3 {
    req.httpBody = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[3]))
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
}
let sem = DispatchSemaphore(value: 0)
URLSession.shared.dataTask(with: req) { data, resp, err in
    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
    print(code)
    if let data { print(String(decoding: data, as: UTF8.self)) }
    if let err { print(err.localizedDescription) }
    sem.signal()
}.resume()
sem.wait()
