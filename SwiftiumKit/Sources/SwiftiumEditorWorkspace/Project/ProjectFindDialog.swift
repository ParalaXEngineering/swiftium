import Foundation
import Observation
import SwiftiumModel
import SwiftiumSession

@MainActor @Observable public final class ProjectFindDialog: Identifiable {
    public let id = UUID()
    public let session: ProjectSession
    public let path: String?
    public let replacing: Bool
    public var text = "" { didSet { invalidate() } }
    public var replacement = "" { didSet { invalidate() } }
    public var matchCase = false { didSet { invalidate() } }
    public var wholeWord = false { didSet { invalidate() } }
    public var currentSheet = false { didSet { invalidate() } }
    public var kinds = Set(ProjectTextKind.allCases) { didSet { invalidate() } }
    public private(set) var matches: [ProjectTextMatch] = []
    public private(set) var plan: ProjectTextPlan?
    public private(set) var busy = false
    public var message: String?
    public var canApply: Bool { !busy && plan?.changes.isEmpty == false }
    public init(session: ProjectSession, path: String?, replacing: Bool) { self.session = session; self.path = path; self.replacing = replacing }
    private func invalidate() { matches = []; plan = nil; message = nil }
    public func refresh() async {
        guard !busy else { return }
        busy = true; invalidate(); defer { busy = false }
        var options = ProjectFindOptions(text: text)
        options.matchCase = matchCase; options.wholeWord = wholeWord; options.kinds = kinds; options.sheet = currentSheet ? path : nil
        do {
            matches = try await session.find(options)
            if replacing { plan = try await session.replacementPlan(options, with: replacement) }
            if matches.isEmpty { message = "No matches." }
        } catch { message = String(describing: error) }
    }
    public func apply() async -> Bool {
        guard canApply, let plan else { return false }
        busy = true; defer { busy = false }
        do { try await session.apply(plan); self.plan = nil; matches = []; message = "Replacement applied. Use Undo in each changed sheet to restore it."; return true }
        catch { self.plan = nil; message = String(describing: error); return false }
    }
}
