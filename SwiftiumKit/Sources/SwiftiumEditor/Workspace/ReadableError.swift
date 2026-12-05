import Foundation

/// An `Error`'s `case("reason")` description turned into its reason text.
public func readableError(_ error: String) -> String {
    guard let match = error.wholeMatch(of: /\w+\((?:reason: )?"(.*)"\)/) else { return error }
    return String(match.1).replacingOccurrences(of: "\\\"", with: "\"")
}
