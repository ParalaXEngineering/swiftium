import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import Testing
@testable import SwiftiumEditorPCB

/// The Contraintes board's design as saved rules: Default, three classes (Power, HighSpeed, I2C), the USB pair in HighSpeed,
/// a VBUS net rule, a profile-driven pair width, a class clearance, I2C and USB length limits, and one rule with another scope.
private let fixtureRules: [[String: String]] = {
    func rule(_ name: String, _ kind: String, _ priority: Int, _ scope: String, _ second: String = "All", _ values: [String: String] = [:]) -> [String: String] {
        ["NAME": name, "RULEKIND": kind, "PRIORITY": String(priority), "ENABLED": "TRUE", "SCOPE1EXPRESSION": scope, "SCOPE2EXPRESSION": second]
            .merging(values) { $1 }
    }
    func width(_ a: String, _ b: String, _ c: String) -> [String: String] { ["MINLIMIT": a, "PREFEREDWIDTH": b, "MAXLIMIT": c] }
    return [
        rule("W_USB", "Width", 1, "InDifferentialPair('USB')", "All", width("7.874mil", "7.874mil", "7.874mil")
            .merging(["IMPEDANCEPROFILEDRIVEN": "TRUE", "IMPEDANCEPROFILEID": "{P1}"]) { $1 }),
        rule("W_VBUS", "Width", 2, "InNet('VBUS')", "All", width("19.685mil", "31.496mil", "59.055mil")),
        rule("W_Power", "Width", 3, "InNetClass('Power')", "All", width("11.811mil", "19.685mil", "39.37mil").merging(["UNIQUEID": "WPOWER01"]) { $1 }),
        rule("W_I2C", "Width", 4, "InNetClass('I2C')", "All", width("5.906mil", "7.874mil", "11.811mil")),
        rule("W_Default", "Width", 5, "All", "All", width("5.906mil", "7.874mil", "19.685mil")),
        rule("W_U1", "Width", 6, "InComponent('U1')", "All", width("10mil", "10mil", "10mil")),
        rule("C_Power", "Clearance", 1, "InNetClass('Power')", "InNetClass('HighSpeed')", ["GAP": "11.811mil"]),
        rule("C_Default", "Clearance", 2, "All", "All", ["GAP": "5.906mil"]),
        rule("L_I2C", "Length", 1, "InNetClass('I2C')", "All", ["MINLIMIT": "0mil", "MAXLIMIT": "4724.4094mil"]),
        rule("M_USB", "MatchedLengths", 1, "InDifferentialPair('USB')", "All", ["TOLERANCE": "5.906mil"]),
        rule("M_SCL", "MatchedLengths", 2, "InNet('SCL')", "All", ["TOLERANCE": "3.937mil"]),
        rule("V_Default", "RoutingVias", 1, "All", "All", ["MINHOLEWIDTH": "7.874mil", "HOLEWIDTH": "11.811mil", "MAXHOLEWIDTH": "19.685mil",
                                                           "MINWIDTH": "15.748mil", "WIDTH": "23.622mil", "MAXWIDTH": "31.496mil", "VIASTYLE": "Through Hole"]),
        rule("D_USB", "DiffPairsRouting", 1, "InDifferentialPair('USB')", "All", ["MINLIMIT": "5mil", "MOSTFREQGAP": "6mil", "MAXLIMIT": "7mil",
                                                                               "MAXUNCOUPLEDLENGTH": "500mil"]),
        rule("SMD_Corner", "SMDToCorner", 1, "All", "All", ["DISTANCE": "50000"]),
    ]
}()

private var fixtureClasses: PcbClasses {
    var c = PcbClasses()
    c.netClasses = [.init(name: "All Nets", members: ["+3V3", "VBUS", "GND", "D+", "D-", "SCL", "SDA"], builtIn: true),
                    .init(name: "Power", members: ["+3V3", "VBUS", "GND"]), .init(name: "HighSpeed", members: ["D+", "D-"]),
                    .init(name: "I2C", members: ["SCL", "SDA"])]
    c.differentialPairs = [.init(name: "USB", positiveNet: "D+", negativeNet: "D-")]
    return c
}

private func fixtureView() -> PcbConstraintView {
    var stack = PcbLayerStack(source: nil, layers: [], drillPairs: [], raw: [], issues: [])
    var profile = PcbLayerStack.ImpedanceProfile(id: "{P1}")
    profile.name = "USB_90"
    stack.impedanceProfiles = [profile]
    return PcbConstraintView(rules: PcbRules(records: fixtureRules), classes: fixtureClasses, stack: stack, nets: [])
}

private func flat(_ rows: [PcbConstraintView.Row]) -> [PcbConstraintView.Row] { rows.flatMap { [$0] + flat($0.children) } }

@Suite struct ConstraintFactsTests {
    @Test func loadedConstraintFactsReuseUnitIndependentIndexes() throws {
        let content = ConstraintsContent(view: fixtureView(), profiles: [], classCount: 3, pairCount: 1)
        let mil = ConstraintFacts(content: content, unit: .mil), mm = ConstraintFacts(content: content, unit: .mm)
        #expect(mil.index === content.index && mm.index === content.index)
        #expect(mil.entries == mm.entries)
        let rows = mil.visible(content.view.rows, collapsed: [])
        for row in rows { #expect(mm.row(row.row.id) == row.row) }
        let width = try #require(mil.columns(.physical).first { $0.name == "Width" })
        let root = try #require(content.view.rows.first)
        #expect(mil.cell(root, width).text != mm.cell(root, width).text)
    }

    @Test func domainSwitchChangesTheColumns() {
        let f = ConstraintFacts(view: fixtureView(), unit: .mm)
        #expect(f.columns(.physical).map(\.title) == ["Width min / pref. / max", "Clearance", "Impedance Profile", "Via hole / dia.", "Routing Layers", "Length"])
        #expect(f.columns(.electrical).map(\.title) == ["Clearance", "Short-Circuit", "Un-Routed Net"])
        #expect(f.columns(.highSpeed).map(\.title) == ["Length", "Matched Lengths", "Impedance Profile", "Diff. Pair Gap min / pref. / max"])
        #expect(f.columns(.manufacturing).count == 7)
        #expect(PcbConstraintView.Domain.allCases.map(ConstraintFacts.title) == ["Physical", "Electrical", "High Speed", "Fabrication"])
        // Every column names one of Q7c's columns.
        #expect(PcbConstraintView.Domain.allCases.flatMap(f.columns).allSatisfy { !$0.parts.isEmpty })
    }

    /// Review Q7C-ui P2: a jump clears the destination's filter and focus so the selected rule or row is shown.
    @Test func jumpsClearTheFilter() throws {
        let f = ConstraintFacts(view: fixtureView(), unit: .mm)
        var state = ConstraintsState()
        state.page = .byRule; state.query = "W_Power"; state.focus = .pairs
        let power = try #require(f.view.byRule.flatMap(\.rules).first { $0.rule.name == "W_Power" })
        let target = try #require(f.objectCell(forRule: power.id))
        state.show(cell: target.cell, in: target.domain)
        #expect(state.page == .byObject && state.query.isEmpty && state.focus == nil && state.cell == target.cell)
        #expect(f.visible(f.focused(f.view.rows(matching: state.query), state.focus), collapsed: f.defaultCollapsed).contains { $0.row.id == target.cell.row })
        state.query = "VBUS"
        let width = try #require(f.columns(.physical).first { $0.name == "Width" })
        let root = try #require(f.cell(f.view.rows[0], width).rule)
        state.show(rule: root)
        #expect(state.page == .byRule && state.rule == root && state.query.isEmpty && state.category == nil)
        state.query = "x"; state.show(.classes)
        #expect(state.focus == .classes && state.query.isEmpty)
    }

    @Test func searchAndNavigatorFocusFilterRows() {
        let f = ConstraintFacts(view: fixtureView(), unit: .mm)
        func names(_ rows: [PcbConstraintView.Row]) -> [String] { f.visible(rows, collapsed: []).map(\.row.name) }
        #expect(names(f.view.rows(matching: "vbus")) == ["Default", "Power", "VBUS"])
        #expect(names(f.view.rows(matching: "i2c")) == ["Default", "I2C", "SCL", "SDA"])
        #expect(names(f.focused(f.view.rows, .classes)) == ["Default", "Power", "HighSpeed", "I2C"])
        #expect(names(f.focused(f.view.rows, .pairs)) == ["Default", "HighSpeed", "USB", "D+", "D-"])
        #expect(names(f.view.rows).count == 12 && f.visible(f.view.rows, collapsed: ["class:0"]).count == 9)
        // Review Q7C-ui P2: class counts come from the unfiltered class, not from the rows a filter leaves.
        let power = { (rows: [PcbConstraintView.Row]) in rows[0].children.first { $0.name == "Power" }.map { f.label($0).count } }
        #expect(power(f.view.rows(matching: "vbus")) == "3")
        #expect(power(f.focused(f.view.rows, .classes)) == "3")
    }

    @Test func otherScopesAndRoutingLayersText() {
        let v = fixtureView()
        #expect(v.otherScopes.map(\.rule.name) == ["W_U1"])
        #expect(ConstraintFacts(view: v, unit: .mm).scopeText(v.otherScopes[0].rule) == "InComponent('U1')")
        #expect(ConstraintFacts.layers("BOTTOM LAYER_V5=TRUE, MID LAYER 1_V5=TRUE, TOP LAYER_V5=TRUE") == "All")
        #expect(ConstraintFacts.layers("BOTTOM LAYER_V5=FALSE, MID LAYER 1_V5=FALSE, MID LAYER 2_V5=FALSE, TOP LAYER_V5=TRUE") == "Top")
        #expect(ConstraintFacts.layers((1...10).map { "MID LAYER \($0)_V5=\($0 <= 3 ? "TRUE" : "FALSE")" }.joined(separator: ", ")
            + ", TOP LAYER_V5=TRUE, BOTTOM LAYER_V5=TRUE") == "Top, Mid 1–3, Bottom")
        #expect(ConstraintFacts.layers("BOTTOM LAYER=Automatic, BOTTOM LAYER_V5=FALSE, MID LAYER 1_V5=TRUE, TOP LAYER_V5=TRUE") == "All but Bottom")
        #expect(ConstraintFacts.kindTitle("MinimumAnnularRing") == "Minimum Annular Ring")
    }

    @Test func byObjectRowsShowDefinedHereAndInheritedValues() throws {
        let f = ConstraintFacts(view: fixtureView(), unit: .mm, locale: Locale(identifier: "en_US")), rows = f.visible(f.view.rows, collapsed: [])
        #expect(rows.map { f.label($0.row).title } == ["Default · all nets", "Class Power", "+3V3", "VBUS", "GND", "Class HighSpeed",
                                                       "USB (D+ / D-)", "D+", "D-", "Class I2C", "SCL", "SDA"])
        #expect(rows.map(\.depth) == [0, 1, 2, 2, 2, 1, 2, 3, 3, 1, 2, 2])
        #expect(f.label(rows[1].row).count == "3")
        let width = try #require(f.columns(.physical).first { $0.name == "Width" })
        let root = rows[0].row, power = rows[1].row, plus = rows[2].row, vbus = rows[3].row, pair = rows[6].row
        // QV-B 11: one precision per column, 2 to 4 decimals.
        #expect(f.cell(root, width) == .init(text: "0.15 / 0.20 / 0.50", source: .definedHere, rule: 4, part: width.parts[0]))
        #expect(f.cell(power, width).text == "0.30 / 0.50 / 1.00" && f.cell(power, width).source == .overrides)
        #expect(f.cell(plus, width).source == .inherited(from: power.reference))
        #expect(f.level(f.cell(plus, width), row: plus) == "Inherited from Class Power")
        #expect(f.cell(vbus, width).text == "0.50 / 0.80 / 1.50")
        #expect(f.cell(pair, width).note == "from profile")
        let profile = try #require(f.columns(.physical).first { $0.name == "Impedance Profile" })
        #expect(f.cell(pair, profile).text == "USB_90" && f.cell(root, profile).text == "—")
        let length = try #require(f.columns(.physical).first { $0.name == "Length" })
        #expect(f.cell(rows[9].row, length).text == "max 120.00")
        #expect(f.cell(pair, length).text == "±0.15")
        #expect(f.cell(power, try #require(f.columns(.physical).first { $0.name == "Via" })).text == "0.30 / 0.60")
        // In mil, values are the decoder's mil text.
        #expect(ConstraintFacts(view: f.view, unit: .mil, locale: Locale(identifier: "en_US")).cell(root, width).text == "5.906 / 7.874 / 19.685")
    }

    /// A pressed cell or rule row is the one selection; the manager starts on By Rule with nothing selected.
    @Test func pressingACellOrARuleSelectsOnlyIt() throws {
        let f = ConstraintFacts(view: fixtureView(), unit: .mm, locale: Locale(identifier: "en_US"))
        let width = try #require(f.categories().flatMap(\.items).first { $0.title == "Width" })
        let ids = f.entries(width).map(\.id)
        var state = ConstraintsState()
        #expect(state.page == .byRule && state.cell == nil && state.rule == nil)
        let ref = ConstraintsState.CellRef(row: "r", column: "Width")
        state.select(cell: ref)
        #expect(state.cell == ref && state.rule == nil)
        state.select(rule: ids[2])
        #expect(state.rule == ids[2] && state.cell == nil)
        state.select(cell: ref)
        #expect(state.cell == ref && state.rule == nil)
    }

    @Test func byRuleListsPrioritiesInOrderAndKeepsEveryKind() throws {
        let f = ConstraintFacts(view: fixtureView(), unit: .mm, locale: Locale(identifier: "en_US")), groups = f.categories()
        #expect(groups.map(\.group) == ["Electrical", "Routing", "High Speed", "Plane · SMT · Fabrication", "Testpoint", "Placement"])
        let width = try #require(groups.flatMap(\.items).first { $0.title == "Width" })
        #expect(f.count(width) == 6)
        #expect(f.entries(width).map(\.rule.priority) == [1, 2, 3, 4, 5, 6])
        #expect(f.entries(width).map { f.chips($0).map(\.text) } == [["Pair USB"], ["Net VBUS"], ["Class Power"], ["Class I2C"], ["All nets"], ["Other scope"]])
        #expect(f.entries(width).map(\.definedIn)[0] == "Impedance profile USB_90")
        #expect(f.text("Width", f.values(f.entries(width)[2].rule)) == "0.30 / 0.50 / 1.00")
        // B1794: an unnamed kind sits under its Altium category; every creatable kind is listed, with no rule here.
        #expect(groups[3].items.map(\.title).contains("SMD To Corner"))
        let electrical = groups[0].items.map(\.title)
        #expect(electrical.contains("Creepage") && f.count(groups[0].items.first { $0.title == "Creepage" }!) == 0)
        let listed = Set(groups.flatMap(\.items).flatMap(\.kinds))
        #expect(PcbNewRule.defaults.keys.allSatisfy(listed.contains) && !listed.contains("SilkToBoardRegionClearance"))
        #expect(groups.flatMap(\.items).reduce(0) { $0 + f.count($1) } == fixtureRules.count)
        let topology = try #require(groups.flatMap(\.items).first { $0.title == "Topology" })
        #expect(f.count(topology) == 0)
        let clearance = try #require(groups.flatMap(\.items).first { $0.title == "Clearance" })
        #expect(f.chips(f.entries(clearance)[0]).map(\.text) == ["Class Power", "Class HighSpeed"])
    }

    /// Review Q7C-ui P2: By Rule and the selection bar keep every decoded value (via ranges and style, maximum uncoupled length).
    @Test func byRuleShowsViaRangesStyleAndUncoupledLength() throws {
        let f = ConstraintFacts(view: fixtureView(), unit: .mm, locale: Locale(identifier: "en_US"))
        let rules = f.view.byRule.flatMap(\.rules).map(\.rule)
        let via = try #require(rules.first { $0.name == "V_Default" }), pair = try #require(rules.first { $0.name == "D_USB" })
        #expect(f.ruleText(via) == "hole 0.20 / 0.30 / 0.50 · dia. 0.40 / 0.60 / 0.80 · Through Hole")
        #expect(f.ruleText(pair) == "0.127 / 0.1524 / 0.1778 · uncoupled ≤ 12.70")
        let bar = try #require(f.info(rule: pair.index))
        #expect(bar.properties.contains { $0.name == "Max uncoupled" })
        #expect(try #require(f.info(rule: via.index)).properties.contains { $0.name == "Style" && $0.value == "Through Hole" })
    }

    /// Review Q7C-ui P2: an inherited maximum length beside an own matched-length tolerance keeps each value's source and rule.
    @Test func combinedLengthCellKeepsEachValuesProvenance() throws {
        let f = ConstraintFacts(view: fixtureView(), unit: .mm, locale: Locale(identifier: "en_US"))
        let scl = try #require(flat(f.view.rows).first { $0.name == "SCL" }), i2c = try #require(flat(f.view.rows).first { $0.name == "I2C" })
        let length = try #require(f.columns(.physical).first { $0.name == "Length" })
        let c = f.cell(scl, length)
        #expect(c.text == "max 120.00 · ±0.10")
        #expect(c.pieces.map(\.text) == ["max 120.00", "±0.10"])
        #expect(c.pieces.map(\.source) == [.inherited(from: i2c.reference), .definedHere])
        let info = try #require(f.info(.init(row: scl.id, column: length.id)))
        #expect(info.properties.map(\.name) == ["Value", "Length level", "Length rule", "Length scope query",
                                                "Matched Lengths level", "Matched Lengths rule", "Matched Lengths scope query", "Objects"])
        #expect(info.properties.map(\.value) == ["max 120.00 · ±0.10 mm", "Inherited from Class I2C", "L_I2C · priority 1 / 1", "InNetClass('I2C')",
                                                 "Defined on SCL", "M_SCL · priority 2 / 2", "InNet('SCL')", "1 net"])
        // One value keeps the single-rule fields.
        #expect(f.cell(i2c, length).pieces.isEmpty)
    }

    /// B97: a zero minimum is hidden by its raw value, not by the locale-formatted text ("0,00" is not a number to `Double`).
    @Test func lengthCellHidesAZeroMinimumInACommaLocale() throws {
        let f = ConstraintFacts(view: fixtureView(), unit: .mm, locale: Locale(identifier: "fr_BE"))
        let i2c = try #require(flat(f.view.rows).first { $0.name == "I2C" })
        let length = try #require(f.columns(.physical).first { $0.name == "Length" })
        #expect(f.cell(i2c, length).text == "max 120,00")
        #expect(f.length("2") == "2")
        #expect(f.length("2.5 %") == "2,5 %")
        #expect(f.text("HoleSize", [.init(key: "Absolute", value: "No"), .init(key: "Min %", value: "2.5 %"), .init(key: "Max %", value: "10 %")]) == "2,5 % / 10 %")
    }

    // Moved from the hosted ConstraintManagerTests (DF-244).
    @Test func selectionBarFieldsForARuleAndACell() throws {
        let f = ConstraintFacts(view: fixtureView(), unit: .mm, locale: Locale(identifier: "en_US"))
        let power = try #require(f.view.byRule.flatMap(\.rules).first { $0.rule.name == "W_Power" })
        let info = try #require(f.info(rule: power.id))
        #expect(info.kind == "Rule" && info.title == "W_Power" && info.subtitle == "Width · priority 3 / 6")
        // Constraint facts, then the shared rule details (Enabled, decoded values) and the undecoded keys as the record.
        #expect(info.properties.map(\.name) == ["Scope query", "Origin", "Objects", "Masked for", "Enabled", "Min", "Preferred", "Max"])
        #expect(info.properties.map(\.value).prefix(5) == ["InNetClass('Power')", "Rule", "3 nets", "VBUS (priority 2)", "Yes"])
        #expect(info.parameters.map(\.name) == ["UNIQUEID"] && info.parameters.map(\.value) == ["WPOWER01"])
        let row = try #require(flat(f.view.rows).first { $0.name == "Power" })
        let width = try #require(f.columns(.physical).first { $0.name == "Width" })
        let cell = try #require(f.info(.init(row: row.id, column: width.id)))
        #expect(cell.kind == "Constraint" && cell.title == "Width" && cell.subtitle == "Class Power")
        #expect(cell.properties.map(\.name) == ["Value", "Level", "Rule", "Scope query", "Objects"])
        #expect(cell.properties.map(\.value) == ["0.30 / 0.50 / 1.00 mm", "Defined on Class Power · overrides inherited", "W_Power · priority 3 / 6",
                                                 "InNetClass('Power')", "3 nets"])
        let target = try #require(f.objectCell(forRule: power.id))
        #expect(target.domain == .physical && target.cell == .init(row: row.id, column: width.id))
        #expect(f.nets(row) == ["+3V3", "VBUS", "GND"])
        let pair = try #require(flat(f.view.rows).first { $0.kind == .differentialPair })
        let profile = try #require(f.columns(.physical).first { $0.name == "Impedance Profile" })
        #expect(f.profileIndex(.init(row: pair.id, column: profile.id), profiles: [["USB_90"]]) == 0)
    }
}
