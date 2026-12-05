import AltiumFormats
import Foundation
import SwiftiumModel

/// The Outputs page's Session side: an output entry's `.OutJob` as parsed, or why it cannot be shown.
extension ProjectTemplate {
    public struct OutputRead: Sendable {
        public var job: OutputJob?
        public var error: String?
        public init(job: OutputJob? = nil, error: String? = nil) { self.job = job; self.error = error }
    }

    /// Reads every output entry (a file the check reports missing, unreadable or outside the folder is not read).
    public static func readOutputs(_ template: ProjectTemplate, issues: [Issue], in folder: URL) -> [String: OutputRead] {
        var reads: [String: OutputRead] = [:]
        for entry in template.outputs {
            if let issue = issues.first(where: { $0.path == entry.path && $0.isFileAccess }) { reads[entry.path] = OutputRead(error: issue.message); continue }
            do { reads[entry.path] = OutputRead(job: try OutputJob(contentsOf: folder.appending(path: entry.path))) }
            catch { reads[entry.path] = OutputRead(error: String(describing: error)) }
        }
        return reads
    }
}
