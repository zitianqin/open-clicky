import Foundation

// A CLI version made of dotted numbers ("0.167.0"), shared by `ClaudeCodeVersion` and
// `CodexVersion`. Conforming types supply the components and the minimum version this
// package was tested against; comparison and formatting come from here.
public protocol AgentCLIVersion: Sendable, Comparable, CustomStringConvertible {
    static var minimumTestedVersion: Self { get }
    var numericComponents: [Int] { get }
}

extension AgentCLIVersion {
    public var description: String {
        numericComponents.map(String.init).joined(separator: ".")
    }

    public var isAtLeastMinimumTestedVersion: Bool {
        self >= Self.minimumTestedVersion
    }

    // Missing trailing components count as zero, so "0.167" equals "0.167.0".
    public static func == (lhs: Self, rhs: Self) -> Bool {
        !(lhs < rhs) && !(rhs < lhs)
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        let componentCount = max(lhs.numericComponents.count, rhs.numericComponents.count)
        for componentIndex in 0..<componentCount {
            let lhsComponent = componentIndex < lhs.numericComponents.count ? lhs.numericComponents[componentIndex] : 0
            let rhsComponent = componentIndex < rhs.numericComponents.count ? rhs.numericComponents[componentIndex] : 0
            if lhsComponent != rhsComponent {
                return lhsComponent < rhsComponent
            }
        }
        return false
    }
}
