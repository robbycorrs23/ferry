import Foundation
import Security

/// Checks that an update was signed by the same Apple developer team as the running app.
/// The checksum in the feed only proves the file wasn't damaged in transit; this proves it
/// came from you, even if the place updates are hosted were compromised.
enum CodeSignature {
    static func teamID(of url: URL) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return nil }
        return dict[kSecCodeInfoTeamIdentifier as String] as? String
    }

    static var runningTeamID: String? {
        var me: SecCode?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me else { return nil }
        var s: SecStaticCode?
        guard SecCodeCopyStaticCode(me, [], &s) == errSecSuccess, let s else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(s, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return nil }
        return dict[kSecCodeInfoTeamIdentifier as String] as? String
    }

    static func verifyUpdate(_ app: URL) throws {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else {
            throw UpdateError("The update isn't signed.")
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        var requirement: SecRequirement?
        if let team = runningTeamID {
            // Developer ID builds: the update must come from the same team, signed via Apple.
            let text = "identifier \"com.didit.ferry\" and anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
            guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess else {
                throw UpdateError("Couldn't check the update's signature.")
            }
        }
        let status = SecStaticCodeCheckValidity(code, flags, requirement)
        guard status == errSecSuccess else {
            throw UpdateError(runningTeamID == nil
                ? "The update's signature is broken (\(status)), so it wasn't installed."
                : "The update isn't signed by the same developer as this copy of Ferry, so it wasn't installed.")
        }
    }
}
