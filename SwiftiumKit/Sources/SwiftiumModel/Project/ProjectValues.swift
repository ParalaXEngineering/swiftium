import Foundation

public struct ProjectEntry: Codable, Sendable {
    public let key, value: String
    public init(key: String, value: String) { self.key = key; self.value = value }
}
public struct ProjectSection: Codable, Sendable {
    public let name: String
    public var entries: [ProjectEntry]
    public init(name: String, entries: [ProjectEntry]) { self.name = name; self.entries = entries }
    public func value(_ key:String) -> String? { entries.last { $0.key.caseInsensitiveCompare(key) == .orderedSame }?.value }
}
public struct ProjectReference: Codable, Sendable {
    public enum Status: String, Codable, Sendable { case found, missing, ambiguous, unsupported }
    public let section, path, kind: String
    public let status: Status
    public let candidates: [String]
    public let issue: String?
    public init(section: String, path: String, kind: String, status: Status, candidates: [String], issue: String?) {
        self.section = section; self.path = path; self.kind = kind; self.status = status; self.candidates = candidates; self.issue = issue
    }
}
