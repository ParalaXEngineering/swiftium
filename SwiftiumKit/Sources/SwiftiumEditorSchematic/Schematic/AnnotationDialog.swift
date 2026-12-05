import Foundation
import Observation
import SwiftiumSession

@MainActor @Observable public final class AnnotationDialog: Identifiable {
    public let id = UUID()
    public let session: ProjectSession
    public let path: String
    public var order: AnnotationOrder = .acrossThenDown { didSet { invalidate() } }
    public var currentSheet = false { didSet { invalidate() } }
    public private(set) var resetOnly: Bool
    public private(set) var renumber = false
    public private(set) var plan: AnnotationPlan?
    public private(set) var busy = false
    public var message: String?
    public var canAccept: Bool { !busy && plan?.changes.isEmpty == false }

    public init(session: ProjectSession, path: String, reset: Bool) {
        self.session = session; self.path = path; resetOnly = reset
    }
    private func invalidate() { plan = nil; message = "Update Changes List to review these options." }
    public func resetAll() async { resetOnly = true; renumber = false; await refresh() }
    public func update() async {
        if resetOnly { resetOnly = false; renumber = true }
        await refresh()
    }
    public func refresh() async {
        guard !busy else { return }
        busy = true; plan = nil; message = nil
        defer { busy = false }
        do {
            plan = try await session.annotationPlan(reset: renumber, resetOnly: resetOnly, order: order, sheet: currentSheet ? path : nil)
            if plan?.changes.isEmpty == true { message = "No designators need changes." }
        } catch { message = String(describing: error) }
    }
    public func accept() async -> Bool {
        guard canAccept, let plan else { return false }
        busy = true; defer { busy = false }
        do {
            let result = try await session.annotate(reset: renumber, resetOnly: resetOnly, order: order, sheet: currentSheet ? path : nil, accepting: plan)
            guard !result.refused.isEmpty else { return true }
            self.plan = nil; message = result.summary; return false
        } catch { self.plan = nil; message = String(describing: error); return false }
    }
}
