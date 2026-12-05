import Foundation
import SwiftiumModel
import SwiftiumSession
import Testing
@testable import SwiftiumEditorLibrary

private let none = ["Part Number", "Capacitance", "Package / Case", "Tolerance", "Voltage - Rated", "Temperature Coefficient", "Description", "Comment"]
private func pairs(_ proposals: [ComponentAssist.Proposal]) -> [String: String] {
    Dictionary(proposals.map { ($0.column, $0.value) }, uniquingKeysWith: { first, _ in first })
}

/// Plan 5.1: a value with unit, the package code, the tolerance, the voltage (also spaced) and the dielectric go to their columns by the name
/// rule; Description takes the whole text; under Swiftium a quantity column takes its notation and a unit mismatch proposes nothing.
@Test func describeItProposesValuePackageAndToleranceByRules() {
    let text = "100nF 0402 X7R 16 V 10%"
    let proposals = ComponentAssist.describeByRules(text, columns: none, description: "Description", convention: .none)
    #expect(pairs(proposals) == ["Capacitance": "100nF", "Package / Case": "0402", "Temperature Coefficient": "X7R", "Voltage - Rated": "16V",
                                 "Tolerance": "10%", "Description": text])
    #expect(proposals.allSatisfy { !$0.byModel })
    let swiftium = ComponentAssist.describeByRules("100nF 0402 10%", columns: ["Value, F", "Value, R", "Package", "Tolerance"], description: nil, convention: .swiftium)
    #expect(pairs(swiftium) == ["Value, F": Quantity.written(supplier: "100nF", header: ColumnHeader.parse("Value, F")).text!, "Package": "0402", "Tolerance": "10%"])
    #expect(ComponentAssist.describeByRules("hello", columns: none, description: nil, convention: .none).isEmpty)
}

/// Plan 6: the category path picks Capacitors over Regulators by rules; two tables tied at the top go to the model, whose answer counts only
/// when it names a tied table.
@Test func tableSuggestionPicksByCategoryAndAsksTheModelOnlyForATie() async {
    let tables: [(name: String, label: String?)] = [("Regulators", "Table1"), ("Capacitors", "Table2"), ("Resistors", nil)]
    let ranking = ComponentAssist.rankTables(category: "Capacitors > Ceramic Capacitors", description: "CAP CER 0.1UF 16V X7R 0402", tables: tables)
    #expect(ranking == .init(best: "Capacitors", tied: []))
    let tied: [(name: String, label: String?)] = [("Capacitors", nil), ("Capacitors_Old", nil), ("Regulators", nil)]
    #expect(ComponentAssist.rankTables(category: "Capacitors > Ceramic Capacitors", description: "", tables: tied) == .init(best: nil, tied: ["Capacitors", "Capacitors_Old"]))
    #expect(await ComponentAssist.suggestTable(category: "Capacitors", description: "", tables: tied, model: { _, _, names in names.last }) == "Capacitors_Old")
    #expect(await ComponentAssist.suggestTable(category: "Capacitors", description: "", tables: tied, model: { _, _, _ in "Regulators" }) == nil)
    #expect(await ComponentAssist.suggestTable(category: "Capacitors > Ceramic", description: "", tables: tables, model: { _, _, _ in "Regulators" }) == "Capacitors")
    #expect(ComponentAssist.rankTables(category: "Connectors", description: "", tables: tables) == .init(best: nil, tied: []))
}

/// Plan 6 fallback: with the three closures nil (no model, toggle off, unavailable) the table, Describe it and the template stand on the rules;
/// with a model, Describe it adds only the columns the rules left, in a listed column.
@MainActor @Test func withoutTheModelEveryStepRunsOnRules() async {
    #expect(CatalogViewModel.tableSuggester == nil && CatalogViewModel.templateSuggester == nil && CatalogViewModel.describer == nil)
    let tables: [(name: String, label: String?)] = [("Capacitors", nil), ("Capacitors_Old", nil)]
    #expect(await ComponentAssist.suggestTable(category: "Capacitors", description: "", tables: tables, model: CatalogViewModel.tableSuggester) == nil)
    let text = "100nF 0402 10% low ESR"
    let rules = ComponentAssist.describeByRules(text, columns: none, description: nil, convention: .none)
    let off = await ComponentAssist.describe(text, columns: none, description: nil, convention: .none, model: CatalogViewModel.describer)
    #expect(off.proposals == rules && !off.byModel && pairs(rules) == ["Capacitance": "100nF", "Package / Case": "0402", "Tolerance": "10%"])
    let on = await ComponentAssist.describe(text, columns: none, description: nil, convention: .none, model: { _, _ in
        ["Capacitance": "1uF", "Comment": "low ESR", "Nope": "x"]
    })
    #expect(on.byModel && pairs(on.proposals) == ["Capacitance": "100nF", "Package / Case": "0402", "Tolerance": "10%", "Comment": "low ESR"])
    #expect(on.proposals.first { $0.column == "Comment" }?.byModel == true)
    #expect(ComponentSeries.proposeTemplate("TVS 5V", .init(provider: .digikey, manufacturer: "", manufacturerPartNumber: "", description: "", parameters: ["V": "5V"]), ["V"]) == "TVS {V}")
}
