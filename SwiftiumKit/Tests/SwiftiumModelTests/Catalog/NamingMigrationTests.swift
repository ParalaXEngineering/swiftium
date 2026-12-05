import Foundation
import SwiftiumModel
import Testing

@Suite struct NamingMigrationTests {
    /// DF-1114: the plan proposes the header, the converted values and what cannot be converted.
    @Test func migrationPlan() {
        let plan = NamingMigration.plan(headers: ["Capacitance", "_Notes", "Value, R"], values: [["100nF", "4.7µF", "n/a", ""], ["x", "y"], ["10K"]], convention: .swiftium)
        #expect(plan.renames == [.init(header: "Capacitance", proposed: "Capacitance, F")])
        #expect(plan.conversions == [.init(header: "Capacitance", row: 0, old: "100nF", new: "100n"), .init(header: "Capacitance", row: 1, old: "4.7µF", new: "4.7µ")])
        #expect(plan.cannotConvert.map(\.value) == ["n/a"])
        #expect(NamingMigration.plan(headers: ["Capacitance"], values: [["100nF"]], convention: .none) == NamingMigration())
    }
}
