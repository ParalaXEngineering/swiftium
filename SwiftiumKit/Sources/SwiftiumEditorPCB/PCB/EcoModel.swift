import Foundation
import Observation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession

/// The ECO popup's state (eco-sync-plan EC6): it evaluates the schematic against one board as soon as it exists, keeps every line
/// as an `EcoChangeList` (by kind or by component, each line ready, blocked or waiting), and applies everything applicable as one
/// undo step.
@MainActor @Observable public final class EcoModel {
    public enum State: Equatable { case evaluating, ready, applying, done, failed(String) }

    public let path: String
    public private(set) var state = State.evaluating
    public private(set) var plan: EcoPlan? { didSet { list = EcoChangeList(plan?.lines ?? []) } }
    /// The plan's lines as the popup draws them, built once per plan.
    public private(set) var list = EcoChangeList([])
    /// The popup's grouping and its "Show only blocked" filter.
    public var grouping = EcoChangeList.Grouping.kind
    public var onlyBlocked = false
    /// The board moved while the popup was open, or the apply's commit check refused a line evaluate passed
    /// (`EcoReplanned`): the plan shown is the new one.
    public private(set) var reevaluated = false
    @ObservationIgnored private let project: ProjectSession
    @ObservationIgnored private var task: Task<Void, Never>?

    /// Starts evaluating at once (the Session call runs off the main actor).
    public init(project: ProjectSession, path: String) {
        self.project = project; self.path = path
        task = Task { await evaluate() }
    }

    /// The sections shown: `list`'s, by `grouping`, filtered by `onlyBlocked`.
    public var sections: [EcoChangeList.Section] { list.sections(grouping, onlyBlocked: onlyBlocked) }
    /// The lines the apply commits (what the button counts).
    public var applicableCount: Int { plan?.applied.values.reduce(0, +) ?? 0 }
    public var canApply: Bool { state == .ready && plan.map { !$0.delta.isEmpty } == true }

    /// Waits for the evaluation or apply in flight (tests).
    public func settled() async { await task?.value }

    private func evaluate() async {
        state = .evaluating
        do {
            plan = try await project.ecoEvaluate(pcb: path)
            state = .ready
        } catch is CancellationError {
        } catch { state = .failed(Self.message(error)) }
    }

    /// One `ecoApply` (one undo step), in the background behind `applying`. A board that moved since the evaluation is evaluated
    /// again, a plan the commit check refused is replaced by its re-plan; either is left for another press.
    public func apply() {
        guard canApply, let plan else { return }
        state = .applying
        task = Task {
            do {
                _ = try await project.ecoApply(plan)
                state = .done
            } catch CommandError.staleVersion {
                reevaluated = true
                await evaluate()
            } catch let replanned as EcoReplanned {
                // The commit check refused what evaluate passed: the new problem lines, nothing applied.
                self.plan = replanned.plan
                reevaluated = true
                state = .ready
            } catch is CancellationError {
            } catch { state = .failed(Self.message(error)) }
        }
    }

    /// Stops an evaluation in flight; an apply already running is not interrupted (its commit is atomic).
    public func cancel() { if state == .evaluating { task?.cancel() } }

    private static func message(_ error: any Error) -> String {
        if case let CommandError.refused(reason)? = error as? CommandError { return reason }
        return String(describing: error)
    }
}
