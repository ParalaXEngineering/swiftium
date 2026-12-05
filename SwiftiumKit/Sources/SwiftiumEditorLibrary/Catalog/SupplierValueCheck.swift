import Foundation

/// One checked value (Component AI, D4): the rules' verdict, or the on-device model's when it answered. `same` false = the values are different facts (or the
/// rules call them different and the model did not run); `byModel` says who decided. It is information for the user: it never writes, ticks or picks.
public struct SupplierValueFinding: Equatable, Sendable, Identifiable {
    public let id: String
    /// The database column the value is for.
    public let column: String
    public let same: Bool
    public let reason: String
    public let byModel: Bool
}

/// Check values: the rules first (`ComponentSuppliers.differ` and the draft comparison already made the rows), then one `SupplierValueChecker` call over the rows
/// the rules call different. A pure run over values: both pages (`ComponentDetail`, `ComponentBatch`) build the questions from their own rows.
enum SupplierValueCheck {
    struct Question {
        let id, column: String
        /// The database's value, only when the rules compare it with the suppliers' (state different).
        let database: String?
        let values: [(supplier: String, value: String)]
        /// The rules' reason, kept when the model does not answer this row.
        let rule: String
    }
    static let differs = "Differs from the database", disagree = "Suppliers disagree"
    /// "Compared by rules only." (the pages' band).
    static let rulesOnlyText = "Compared by rules only."

    /// 6a: the proposals the rules call different (a value against the database) or disagreeing (suppliers among themselves). `sources` are the provider titles of `parts`.
    static func questions(_ rows: [SupplierEnrichment.Row], sources: [String]) -> [Question] {
        rows.compactMap { row in
            guard let column = row.column, row.state == .different || row.disagrees else { return nil }
            var values = zip(sources, row.values).compactMap { source, value in value.map { (supplier: source, value: $0) } }
            // A follower carries no per-part values: its one proposed value, named by its part.
            if values.isEmpty { values = [(sources.indices.contains(row.source) ? sources[row.source] : "Supplier", row.proposed)] }
            let different = row.state == .different
            return Question(id: row.id, column: column, database: different ? row.current : nil, values: values, rule: different ? differs : disagree)
        }
    }

    /// Rule findings first (same false), then one checker call when there is one and something to ask; an answered id replaces its finding, an unanswered one keeps the rule's.
    /// `rulesOnly`: no checker, or it did not run (nil).
    static func run(_ questions: [Question], checker: SupplierValueChecker?) async -> (findings: [String: SupplierValueFinding], rulesOnly: Bool) {
        var findings = Dictionary(questions.map { ($0.id, SupplierValueFinding(id: $0.id, column: $0.column, same: false, reason: $0.rule, byModel: false)) }, uniquingKeysWith: { first, _ in first })
        guard let checker else { return (findings, true) }
        guard !questions.isEmpty else { return (findings, false) }
        guard let answers = await checker(questions.map { ($0.id, $0.column, $0.database, $0.values) }) else { return (findings, true) }
        for question in questions {
            if let answer = answers[question.id] { findings[question.id] = SupplierValueFinding(id: question.id, column: question.column, same: answer.same, reason: answer.reason, byModel: true) }
        }
        return (findings, false)
    }
}
