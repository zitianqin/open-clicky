import Darwin
import Foundation
import Security

// What the bridge requires before it connects to OpenClicky (plan Revision 1 item 6): it
// was started by a supported browser for OpenClicky's extension. The browser passes the
// calling extension's origin as the first argument; and the parent process must be a
// supported browser's app or helper, signed by its Developer ID team with an Apple
// anchor. This stops another program from running the bundled bridge with its own
// pipes and posing as a browser with made-up tabs, unless it can get a real browser to
// launch the bridge (an extension with OpenClicky's id, which only the committed key's
// owner can publish, or a browser profile it controls with that id loaded).
struct BrowserLaunchCheck: Sendable {
    let parentProcessReader: any BrowserParentProcessReading

    static let real = BrowserLaunchCheck(parentProcessReader: SecurityFrameworkParentProcessReader())

    // Nil when the bridge may connect, else why not (for the log).
    func refusal(commandLineArguments: [String], parentProcessIdentifier: pid_t) -> String? {
        guard commandLineArguments.count >= 2, commandLineArguments[1] == BrowserExtensionIdentity.origin else {
            return "it wasn't started for OpenClicky's extension"
        }
        guard parentProcessReader.browserFamily(ofProcess: parentProcessIdentifier) != nil else {
            return "the process that started it isn't a supported browser"
        }
        return nil
    }
}

// Which supported browser a process is, from its signature. Behind a protocol so the
// launch check is tested with a fake.
protocol BrowserParentProcessReading: Sendable {
    func browserFamily(ofProcess processIdentifier: pid_t) -> BrowserFamily?
}

// The real reader: the running code of the pid, validly signed, with an identifier of a
// `BrowserFamily` and satisfying "anchor apple generic" with that family's team as the
// leaf certificate's organisational unit. An ad-hoc-signed browser (Chrome for Testing,
// FINDINGS §39) never passes. The parent's pid is read by the bridge at start; if the
// browser had already gone, the parent is launchd, which fails.
struct SecurityFrameworkParentProcessReader: BrowserParentProcessReading {
    func browserFamily(ofProcess processIdentifier: pid_t) -> BrowserFamily? {
        guard processIdentifier > 1,
              let runningCode = BrowserCodeIdentity.validRunningCode(guestAttributes: [kSecGuestAttributePid: processIdentifier]) else {
            return nil
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(runningCode, [], &staticCode) == errSecSuccess, let staticCode,
              let signingIdentifier = BrowserCodeIdentity.signingInformation(of: staticCode)?[kSecCodeInfoIdentifier as String] as? String,
              let browserFamily = BrowserFamily.family(ofSigningIdentifier: signingIdentifier) else {
            return nil
        }
        let requirementText = #"anchor apple generic and certificate leaf[subject.OU] = "\#(browserFamily.developerTeamIdentifier)""#
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(requirementText as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecCodeCheckValidity(runningCode, [], requirement) == errSecSuccess else {
            return nil
        }
        return browserFamily
    }
}
