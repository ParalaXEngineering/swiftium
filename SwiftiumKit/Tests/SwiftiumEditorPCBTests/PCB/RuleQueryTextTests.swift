import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import Testing
@testable import SwiftiumEditorPCB

@Suite struct RuleQueryTextTests {
    /// gui2 item 5: several names picked in a finder become one term: a variadic keyword one call, another an Or group that
    /// a following And keeps intact; Insert as OR joins it by Or (parenthesizing an And query first); an apostrophe refuses.
    @Test func multiNameInsertion() throws {
        #expect(try RuleQueryText.call("InNet", ["VBUS", "GND"]) == "InNet('VBUS','GND')")
        let classes = try RuleQueryText.call("InNetClass", ["Power", "Analog"])
        #expect(classes == "(InNetClass('Power') or InNetClass('Analog'))")
        let joined = RuleQueryText.badging(RuleQueryText.inserting(classes, into: "IsVia", term: nil, caret: nil), old: "IsVia", committed: 5)
        #expect(joined.text == "IsVia and (InNetClass('Power') or InNetClass('Analog'))" && joined.committed == joined.text.utf16.count)
        #expect(RuleQueryText.badges(joined.text, committed: joined.committed).map(\.value) == ["IsVia", "Power, Analog"])
        #expect(PcbQuery.parse(joined.text).terms().count == 2)
        #expect(RuleQueryText.inserting(classes, into: "InNet('A') and IsVia", term: nil, caret: nil, op: .or).text
                == "(InNet('A') and IsVia) or (InNetClass('Power') or InNetClass('Analog'))")
        #expect(RuleQueryText.inserting("InNet('VBUS','GND')", into: "IsVia and IsPad", term: 10..<15, caret: nil, op: .or).text
                == "IsVia and (IsPad or InNet('VBUS','GND'))")
        #expect(throws: RuleQueryText.Refusal.self) { try RuleQueryText.call("InNetClass", ["Power", "Bob's"]) }
    }

    /// gui2 item 4: a tag forms only at the next word (the draft is never checked); the board's verdict on its term alone makes
    /// it incomplete (a value with no comparison, a call missing its arguments) or invalid, in words; a condition or a partial
    /// answer is no issue.
    @Test func incompleteTagDiagnostics() throws {
        #expect(RuleQueryText.committing("Width", all: true) == 0 && RuleQueryText.badges("IsVia and Wid", committed: 10).map(\.value) == ["IsVia"])
        let width = try #require(RuleQueryText.badges("Width and IsVia", committed: 10).first)
        #expect(width.source == "Width" && width.keyword == "Width")
        let invalid = PcbQueryMatch.Status.invalid(message: "The scope is not a Boolean condition")
        #expect(RuleQueryText.issue(width, invalid)?.hasPrefix("Incomplete: Width returns") == true)
        let empty = try #require(RuleQueryText.badges("InNet() and IsVia", committed: 12).first)
        #expect(RuleQueryText.issue(empty, .invalid(message: "InNet takes quoted names"))?.hasPrefix("Incomplete: InNet needs its arguments") == true)
        let typed = try #require(RuleQueryText.chips("InNet(5)").first)
        #expect(RuleQueryText.issue(typed, .invalid(message: "InNet takes quoted names")) == "Invalid: InNet takes quoted names")
        #expect(RuleQueryText.issue(width, .exact) == nil && RuleQueryText.issue(width, .partial(unsupported: ["Width"])) == nil && RuleQueryText.issue(width, nil) == nil)
        // A comparison chip names its keyword for the details.
        #expect(RuleQueryText.chips("(Width > 10) and IsVia").first?.keyword == "Width")
    }

    /// Review round 1: Return and Tab accept the row the user saw highlighted, and only if the current text and caret still
    /// offer it (never another row at the same index, nor a row of a list never shown); Return without a list ends the term,
    /// then (entry complete) submits OK, and does nothing on a draft that cannot be badged.
    @Test func returnActsOnTheRowShownAndThenOnOK() throws {
        var names = RuleQueryNames(); names.nets = ["VBUS", "VBAT", "GND"].map { .init(name: $0) }
        let shown = try #require(RuleQueryText.suggestions("in", caret: 2, names: names))
        let current = try #require(RuleQueryText.suggestions("inn", caret: 3, names: names))
        for i in shown.items.indices {
            let row = RuleQueryText.highlightedRow(shown, i, current: current)
            #expect(row.map(\.0.label) == (current.items.contains { $0.label == shown.items[i].label } ? shown.items[i].label : nil))
            #expect(row.map(\.1) ?? current.range == current.range)
        }
        // A list for other text (or none now) accepts nothing; the same list accepts its highlighted row.
        let stale = try #require(RuleQueryText.suggestions("IsV", caret: 3, names: names))
        #expect(RuleQueryText.highlightedRow(stale, 0, current: RuleQueryText.suggestions("IsVia and InNet(", caret: 16, names: names)) == nil)
        #expect(RuleQueryText.highlightedRow(stale, 0, current: nil) == nil && RuleQueryText.highlightedRow(stale, 0, current: stale)?.0 == stale.items[0])
        // Names that arrive later: the list made before them (none) is not the list made after them.
        #expect(RuleQueryText.suggestions("InNet(", caret: 6, names: RuleQueryNames()) == nil && RuleQueryText.suggestions("InNet(", caret: 6, names: names) != nil)
        // Return without a list.
        let t = "InNet('A') and IsVia"
        #expect(RuleQueryText.returnKey(t, committed: 15) == .endTerm(t, 20) && RuleQueryText.returnKey(t, committed: 20) == .submit)
        #expect(RuleQueryText.returnKey("All", committed: 3) == .submit && RuleQueryText.returnKey("", committed: 0) == .submit)
        #expect(RuleQueryText.returnKey("IsVia and Width", committed: 10) == .none)
        // A draft that does not parse becomes an error chip; a length suffix becomes AsMM/AsMils as the term ends.
        #expect(RuleQueryText.returnKey("InNet(", committed: 0) == .endTerm("InNet(", 6))
        #expect(RuleQueryText.returnKey("HoleDiameter = 25mm", committed: 0) == .endTerm("AsMM(HoleDiameter) = 25", 23))
        // A loaded (unedited) draft stays byte-identical: it becomes an error chip, not a rewrite.
        #expect(RuleQueryText.returnKey("HoleDiameter = 25mm", committed: 0, edited: false) == .endTerm("HoleDiameter = 25mm", 19))
        // A quoted length is a string, never a suffix to rewrite: the saved text stays as it is, edited or not.
        let nsp01 = "IsTrack And InNet('AMQ_A') And Width > AsMils('5mil')"
        for edited in [true, false] { #expect(RuleQueryText.returnKey(nsp01, committed: 0, edited: edited) == .endTerm(nsp01, nsp01.utf16.count)) }
        #expect(RuleQueryText.badges(nsp01, committed: nsp01.utf16.count).map(\.source).joined(separator: " And ") == nsp01)
        // After a badged joiner the comparison is parenthesized: `IsVia and Width = 1` would read `(IsVia and Width) = 1`.
        #expect(RuleQueryText.returnKey("IsVia and HoleDiameter = 25mm", committed: 10) == .endTerm("IsVia and (AsMM(HoleDiameter) = 25)", 35))
        #expect(RuleQueryText.editing("IsVia and ", committed: 10, draft: "Width > 1 ") == .init(text: "IsVia and (Width > 1) ", committed: 22, caret: 0))
        // Review round 2: with a finder open on any pane, Return goes to its Insert before the list or the draft (so never OK).
        #expect(RuleQueryText.returnTarget(true, finderOpen: true, listShown: true) == .finder && RuleQueryText.returnTarget(true, finderOpen: true, listShown: false) == .finder)
        #expect(RuleQueryText.returnTarget(true, finderOpen: false, listShown: true) == .list && RuleQueryText.returnTarget(true, finderOpen: false, listShown: false) == .query)
        #expect(RuleQueryText.returnTarget(false, finderOpen: true, listShown: true) == .other)
    }

    /// gui2 items 1 and 3: a row of a list worked out for an older text is accepted only if the current text still offers it;
    /// a partial answer reads "Match count may be incomplete" naming what is not evaluated, never a zero.
    @Test func staleListsAndIncompleteCounts() throws {
        var names = RuleQueryNames(); names.nets = [.init(name: "VBUS")]
        let stale = try #require(RuleQueryText.suggestions("IsV", caret: 3, names: names)), isVia = try #require(stale.items.first { $0.label == "IsVia" })
        let current = RuleQueryText.suggestions("IsVia and InNet(", caret: 16, names: names)
        #expect(RuleQueryText.reoffered(isVia, in: current) == nil && RuleQueryText.reoffered(isVia, in: stale) == isVia)
        #expect(RuleQueryText.reoffered(try #require(current?.items.first), in: current)?.label == "VBUS")
        var partial = PcbQueryMatch(status: .partial(unsupported: ["OnLayer"])); partial.unknownCount = 12
        let summary = RuleQueryText.summary(partial)
        #expect(summary.text == "Match count may be incomplete" && summary.ok == nil)
        #expect(summary.note?.contains("OnLayer") == true && summary.note?.contains("12 objects") == true && summary.note?.contains("not DRC") == true)
        partial.primitiveCount = 3
        #expect(RuleQueryText.summary(partial).text == "3 primitives · Match count may be incomplete")
        #expect(RuleQueryText.countNote(try #require(PcbQuery.keyword(named: "OnLayer")))?.hasPrefix("Match count may be incomplete") == true)
        #expect(RuleQueryText.countNote(try #require(PcbQuery.keyword(named: "IsVia"))) == nil)
        // The ranked keyword index answers as the per-call titling did.
        #expect(RuleQueryText.keywords(matching: "net").prefix(3).map(\.name).contains("InNet") && RuleQueryText.keywords(matching: "inpoly").first?.name == "InPolygon")
    }

    /// The token box's commit rule: badges run to the last joiner whose prefix plus one more term keeps that term last at the
    /// root; ending a complete term badges it whole; anything else stays in the draft.
    @Test func tokenBoxCommitRule() {
        let t = "InNet('GND') and IsVia"
        #expect(RuleQueryText.committing(t) == 17 && RuleQueryText.draft(t, committed: 17) == "IsVia")
        let badges = RuleQueryText.badges(t, committed: 17)
        #expect(badges.map(\.label) == ["Net"] && badges.map(\.value) == ["GND"] && badges[0].joiner == .and && badges[0].keyword == "InNet")
        #expect(RuleQueryText.committing(t, all: true) == 22 && RuleQueryText.badges(t, committed: 22).map(\.value) == ["GND", "IsVia"])
        // Pascal precedence: a prefix the next term would regroup stays text; only the honest part badges.
        #expect(RuleQueryText.committing("Width > 10 and IsV") == 0)
        #expect(RuleQueryText.committing("InNet('A') or IsVia and IsP") == 14)
        #expect(RuleQueryText.committing("(InNet('A') and IsV") == 0 && RuleQueryText.committing("IsVia and") == 0)
        #expect(RuleQueryText.committing(t, through: 16) == 0)
        // Loaded: a whole query badges whole; one that does not parse (or awaits a comparison) stays entirely in the draft.
        #expect(RuleQueryText.committing("InNet(GND", all: true) == 0 && RuleQueryText.committing("Width", all: true) == 0)
        #expect(RuleQueryText.badges("InNet(GND", committed: 0).isEmpty && RuleQueryText.draft("InNet(GND", committed: 0) == "InNet(GND")
    }

    /// Owner bugs: a rest ended with Return that does not parse is one error chip after the valid badges; a chip edited in place
    /// keeps the badges around it (an edit breaking the ones after it is refused); comparisons read as words.
    @Test func errorChipsAndInPlaceEdits() throws {
        let bad = RuleQueryText.badges("IsVia and HoleDiameter = 25 mmm", committed: 31)
        #expect(bad.map(\.tone) == [.other, .error] && bad[1].value == "HoleDiameter = 25 mmm" && bad[0].joiner == .and)
        #expect(RuleQueryText.issue(bad[1], nil) == "Invalid: Unexpected mmm")
        let t = "IsVia and (Width > 10) and InNet('A')", chips = RuleQueryText.badges(t, committed: 37)
        #expect(chips[1].label == "Width" && chips[1].value == "> 10" && RuleQueryText.editable(chips[1]) == "Width > 10")
        let edited = try #require(RuleQueryText.replacing(chips[1], with: "Width > 5mil", in: t, chips: chips, committed: 37))
        #expect(edited.text == "IsVia and (AsMils(Width) > 5) and InNet('A')" && edited.committed == 44)
        #expect(RuleQueryText.badges(edited.text, committed: edited.committed)[1].value == "> 5 mil")
        #expect(RuleQueryText.replacing(chips[1], with: "Width >", in: t, chips: chips, committed: 37) == nil)
        let last = try #require(RuleQueryText.replacing(chips[2], with: "InNet(", in: t, chips: chips, committed: 37))
        #expect(RuleQueryText.badges(last.text, committed: last.committed).last?.tone == .error)
        #expect(RuleQueryText.replacing(chips[0], with: " ", in: t, chips: chips, committed: 37)?.text == "(Width > 10) and InNet('A')")
        #expect(RuleQueryText.chips("AsMM(Hole) <= 0.3").first.map { [$0.label, $0.value] } == ["Hole Diameter", "<= 0.3 mm"])
    }

    /// Typing into the draft: a joiner badges what precedes it, Space after a complete term or Return badges it, a space keeps
    /// the draft off a badge, the first key replaces a lone All, and an edit inside the draft never badges past the caret.
    @Test func tokenBoxTyping() {
        var edit = RuleQueryText.Edit(text: "", committed: 0, caret: 0)
        for c in "InNet('GND') and IsVia" {
            edit = RuleQueryText.editing(edit.text, committed: edit.committed, draft: RuleQueryText.draft(edit.text, committed: edit.committed) + String(c))
        }
        #expect(edit == .init(text: "InNet('GND') and IsVia", committed: 17, caret: 5))
        #expect(RuleQueryText.editing(edit.text, committed: 17, draft: "IsVia\n") == .init(text: "InNet('GND') and IsVia", committed: 22, caret: 0))
        #expect(RuleQueryText.editing("IsVia", committed: 0, draft: "IsVia ") == .init(text: "IsVia ", committed: 6, caret: 0))
        #expect(RuleQueryText.editing("Width", committed: 0, draft: "Width ") == .init(text: "Width ", committed: 0, caret: 6))
        // The gap after a chip is badged with it: the draft is exactly what was typed, so the field is never rewritten.
        #expect(RuleQueryText.editing("IsVia", committed: 5, draft: "a") == .init(text: "IsVia a", committed: 6, caret: 1))
        for typed in ["A", "AN", "AND", "O", "OR"] {
            let edit = RuleQueryText.editing("IsVia", committed: 5, draft: typed)
            #expect(RuleQueryText.draft(edit.text, committed: edit.committed) == typed)
        }
        #expect(RuleQueryText.editing("All", committed: 3, draft: "I") == .init(text: "I", committed: 0, caret: 1))
        #expect(RuleQueryText.editing("InNet('GN') and ", committed: 0, draft: "InNet('GND') and ") == .init(text: "InNet('GND') and ", committed: 0, caret: 10))
    }

    /// Removing a chip keeps the draft; every helper, toolbar and completion path leaves the caret after its text, or at the
    /// draft's end when that text is badged.
    @Test func tokenBoxEditsAndCarets() throws {
        let t = "InNet('GND') and IsVia"
        let one = RuleQueryText.badges(t, committed: 17)
        #expect(RuleQueryText.removing(one[0], from: t, chips: one, committed: 17) == .init(text: "IsVia", committed: 0, caret: 5))
        let two = RuleQueryText.badges("IsVia and IsPad", committed: 15)
        #expect(RuleQueryText.removing(two[1], from: "IsVia and IsPad", chips: two, committed: 15) == .init(text: "IsVia", committed: 5, caret: 0))
        #expect(RuleQueryText.removing(two[0], from: "IsVia and IsPad", chips: two, committed: 15) == .init(text: "IsPad", committed: 5, caret: 0))
        let lone = RuleQueryText.badges("IsVia", committed: 5)
        #expect(RuleQueryText.removing(lone[0], from: "IsVia", chips: lone, committed: 5) == .init(text: "All", committed: 3, caret: 0))

        func helper(_ result: (text: String, caret: Int), _ old: String, _ committed: Int) -> RuleQueryText.Edit {
            RuleQueryText.badging(result, old: old, committed: committed)
        }
        // A finder appends after the badges; AND at the end badges the term before it; a finder then fills the operand.
        #expect(helper(RuleQueryText.inserting("InNet('GND')", into: "IsVia", term: nil, caret: nil), "IsVia", 5) == .init(text: "IsVia and InNet('GND')", committed: 22, caret: 0))
        #expect(helper(RuleQueryText.applying("and", to: "IsVia", term: nil, caret: nil), "IsVia", 5) == .init(text: "IsVia and ", committed: 10, caret: 0))
        #expect(helper(RuleQueryText.inserting("InNet('GND')", into: "IsVia and ", term: nil, caret: 10), "IsVia and ", 10) == .init(text: "IsVia and InNet('GND')", committed: 22, caret: 0))
        #expect(RuleQueryText.applying("not", to: "IsVia and ", term: nil, caret: nil).text == "IsVia and not ")
        #expect(RuleQueryText.inserting("IsPad", into: "IsVia and not ", term: nil, caret: nil).text == "IsVia and not IsPad")
        // ( ) at the end leaves the caret inside; a finder at that caret goes inside and the caret follows it.
        let group = helper(RuleQueryText.applying("()", to: "IsVia and ", term: nil, caret: nil), "IsVia and ", 10)
        #expect(group == .init(text: "IsVia and ()", committed: 10, caret: 1))
        #expect(helper(RuleQueryText.inserting("IsPad", into: group.text, term: nil, caret: 11), group.text, 10) == .init(text: "IsVia and (IsPad)", committed: 10, caret: 6))
        // Not on a selected chip: the whole query badges, caret at the (empty) draft's end.
        #expect(helper(RuleQueryText.applying("not", to: "IsVia and IsPad", term: 0..<5, caret: nil), "IsVia and IsPad", 15) == .init(text: "not IsVia and IsPad", committed: 19, caret: 0))
        // Completions: a name closes the term and badges it; a keyword with arguments stays in the draft, caret inside `(`.
        var names = RuleQueryNames(); names.nets = [.init(name: "VBUS")]
        let typed = "IsVia and InNet('VB", list = try #require(RuleQueryText.suggestions(typed, caret: typed.utf16.count, names: names))
        let name = try #require(list.items.first { $0.label == "VBUS" })
        #expect(name.closesTerm && RuleQueryText.badging(RuleQueryText.accepting(name, in: typed, range: list.range), old: typed, committed: 10, closes: name.closesTerm)
                == .init(text: "IsVia and InNet('VBUS')", committed: 23, caret: 0))
        let words = try #require(RuleQueryText.suggestions("IsVia and inn", caret: 13, names: names)), inNet = words.items[0]
        #expect(!inNet.closesTerm && RuleQueryText.badging(RuleQueryText.accepting(inNet, in: "IsVia and inn", range: words.range), old: "IsVia and inn", committed: 10, closes: false)
                == .init(text: "IsVia and InNet(", committed: 10, caret: 6))
        // Tooltips: a keyword row gives its meaning, an operator what it does.
        #expect(inNet.help.hasPrefix(try #require(PcbQuery.keyword(named: "InNet")).meaning) && RuleQueryText.operatorHelp["and"] != nil)
        #expect(RuleQueryText.toolbarHelp("not", selected: true) != RuleQueryText.toolbarHelp("not", selected: false))
    }

    /// Review round 1: pasted and loaded newlines stay (only one typed Return is consumed); an operand position takes an
    /// unfinished Function snippet or follows an open `(`; the insertion caret survives a finder's focus and the blur badge;
    /// Edit as Text reopens a chip and what follows it.
    @Test func tokenBoxRoundOneRegressions() throws {
        // 1. A multi-line paste keeps its newlines (the query reads them as spaces); a typed Return is consumed.
        #expect(RuleQueryText.editing("", committed: 0, draft: "IsVia\nand IsPad") == .init(text: "IsVia\nand IsPad", committed: 10, caret: 5))
        #expect(RuleQueryText.editing("IsVia\nand IsPa", committed: 0, draft: "IsVia\nand IsPad").text == "IsVia\nand IsPad")
        #expect(RuleQueryText.editing("InNet('A", committed: 0, draft: "InNet('A\nB").text == "InNet('A\nB")
        #expect(RuleQueryText.editing("IsVia", committed: 0, draft: "IsVia\n") == .init(text: "IsVia", committed: 5, caret: 0))
        #expect(RuleQueryText.editing("IsVia and IsPad", committed: 0, draft: "IsVia\n and IsPad") == .init(text: "IsVia and IsPad", committed: 15, caret: 0))
        // 2. After a pending joiner or an open `(`, the term is the operand even when it does not finish the query.
        #expect(RuleQueryText.inserting("(Width = )", into: "IsVia and ", term: nil, caret: nil).text == "IsVia and (Width = )")
        #expect(RuleQueryText.inserting("(Width = )", into: "IsVia or ", term: nil, caret: nil, op: .or).text == "IsVia or (Width = )")
        #expect(RuleQueryText.inserting("IsPad", into: "IsVia and (", term: nil, caret: nil).text == "IsVia and (IsPad")
        #expect(RuleQueryText.inserting("InNet()", into: "not", term: nil, caret: nil).text == "not InNet()")
        // 3. `IsVia`, caret at its start, a finder takes the focus (blur badges it; the text is unchanged), NOT gives `not IsVia`.
        let recorded = (text: "IsVia", caret: 0)
        #expect(RuleQueryText.committing("IsVia", all: true) == 5)
        let at = try #require(RuleQueryText.insertionCaret(recorded, in: "IsVia"))
        #expect(RuleQueryText.badging(RuleQueryText.applying("not", to: "IsVia", term: nil, caret: at), old: "IsVia", committed: 5)
                == .init(text: "not IsVia", committed: 9, caret: 0))
        #expect(RuleQueryText.insertionCaret((text: "Is", caret: 2), in: "IsVia") == nil)
        // 5. Edit as Text: the chip and what follows go back into the draft, the caret at the end of the chip's text.
        let t = "InNet('GND') and IsVia", chips = RuleQueryText.badges(t, committed: 22)
        #expect(RuleQueryText.reopening(chips[0], in: t) == .init(text: t, committed: 0, caret: 12))
        #expect(RuleQueryText.reopening(chips[1], in: t) == .init(text: t, committed: 17, caret: 5))
    }

    /// The completion list as a code editor's: ranked keywords for a word, names inside an argument, operators after a term
    /// (comparisons after a value), documented values after a comparison, and Ctrl-Space at an empty caret.
    @Test func codeEditorCompletions() throws {
        var names = RuleQueryNames()
        names.nets = ["VBUS", "VBAT", "GND", "AVB"].map { .init(name: $0, detail: "Power") }
        names.layers = ["Top Layer", "L2", "Bottom Layer"].map { .init(name: $0) }
        func labels(_ text: String, invoked: Bool = false) -> [String] {
            RuleQueryText.suggestions(text, caret: text.utf16.count, names: names, invoked: invoked)?.items.map(\.label) ?? []
        }
        #expect(labels("inn").first == "InNet" && labels("inn").contains("InNetClass"))
        #expect(labels("inn").allSatisfy { $0.lowercased().contains("inn") }, "\(labels("inn"))")
        #expect(labels("net").prefix(3).contains("InNet") && labels("net").contains("InNetClass"))
        #expect(labels("InNet(") == ["VBUS", "VBAT", "GND", "AVB"])
        #expect(labels("InNet('VB") == ["VBUS", "VBAT", "AVB", "VB*"])
        #expect(labels("InNet(g") == ["GND", "G*"])
        #expect(labels("OnLayer('") == ["Top Layer", "L2", "Bottom Layer"])
        #expect(Array(labels("IsPad ").prefix(4)) == ["and", "or", "xor", "and not"])
        #expect(labels("InNet('GND') o") == ["or"] + labels("o").filter { $0 != "or" }.prefix(7))
        #expect(Array(labels("Width ").prefix(6)) == ["=", "<>", "<", ">", "<=", ">="])
        #expect(labels("InPoly").first == "InPolygon")
        let property = try #require(PcbQuery.keywords.first { $0.editorGroup == .property && !$0.domain.isEmpty && $0.domain.allSatisfy { !$0.contains("'") } })
        #expect(labels("\(property.name) = ") == Array(property.domain.prefix(8)))
        #expect(labels("").isEmpty && labels("IsPad and ").isEmpty && labels("", invoked: true).first == "InNet")
        // Accepting a keyword opens its argument's names; a name closes the call.
        let list = try #require(RuleQueryText.suggestions("IsVia and inn", caret: 13, names: names))
        let opened = RuleQueryText.accepting(list.items[0], in: "IsVia and inn", range: list.range)
        #expect(opened == ("IsVia and InNet(", 16) && labels(opened.text).first == "VBUS")
        let named = try #require(RuleQueryText.suggestions(opened.text, caret: opened.caret, names: names))
        #expect(RuleQueryText.accepting(named.items[0], in: opened.text, range: named.range) == ("IsVia and InNet('VBUS')", 23))
    }

    /// A diagnostic of the token being typed (caret inside or at its end, or the list showing) waits; elsewhere it shows.
    @Test func diagnosticsWaitForTheTokenBeingTyped() {
        let text = "IsVia and InNet('DAC"
        #expect(RuleQueryText.typing(text, caret: text.utf16.count, listShowing: false))
        #expect(RuleQueryText.typing(text, caret: 3, listShowing: true))
        #expect(!RuleQueryText.typing(text, caret: 3, listShowing: false) && !RuleQueryText.typing(text, caret: nil, listShowing: false))
        #expect(RuleQueryText.typing("IsPad and inn", caret: 13, listShowing: false) && !RuleQueryText.typing("inn and IsPad", caret: 13, listShowing: false))
        #expect(!RuleQueryText.typing("InNet('A')", caret: 10, listShowing: true))
    }

    /// After `InNet(` (and inside its quoted name) the caret completes a net, closing the call; a word completes a keyword.
    @Test func completions() {
        let keyword = PcbQuery.keyword(named: "InNet")!
        #expect(RuleQueryText.completion("InNet(", caret: 6) == .names(keyword, prefix: "", range: 6..<6, close: true))
        #expect(RuleQueryText.completion("InNet('VB') and IsVia", caret: 9) == .names(keyword, prefix: "VB", range: 6..<10, close: false))
        #expect(RuleQueryText.completion("IsTrack and InN", caret: 15) == .keyword(prefix: "InN", range: 12..<15))
        #expect(RuleQueryText.completion("InNet('A')", caret: 10) == nil)
        #expect(RuleQueryText.wildcard("VB*", "vbat_sense") && RuleQueryText.wildcard("US?_N", "USB_N") && !RuleQueryText.wildcard("VB?", "VBUS"))
        // Many stars against a long name that fails: linear in the pattern times the name, not exponential.
        #expect(!RuleQueryText.wildcard(String(repeating: "*a", count: 40) + "*b", String(repeating: "a", count: 400)))
        #expect(RuleQueryText.wildcard("*a*b*", "xxaxxbxx") && RuleQueryText.wildcard("**", "") && !RuleQueryText.wildcard("?", ""))
    }

    /// Chips follow the root's And/Or terms; a finder replaces the selected chip, refuses apostrophes, chains a non-variadic
    /// keyword with Or, and parenthesizes an existing query that would bind differently.
    @Test func chipsAndFinderInsertion() throws {
        let text = "InDifferentialPair('USB') and OnLayer('L1')"
        let chips = RuleQueryText.chips(text)
        #expect(chips.map(\.label) == ["Pair", "Layer"] && chips.map(\.value) == ["USB", "L1"] && chips[0].joiner == .and && chips[1].tone == .layer)
        #expect(RuleQueryText.chips("(OnLayer('L1') or OnLayer('L4')) and IsTrack").map(\.value) == ["L1, L4", "IsTrack"])

        #expect(try RuleQueryText.call("InNet", ["VBUS", "VBAT"]) == "InNet('VBUS','VBAT')")
        #expect(try RuleQueryText.call("OnLayer", ["L1", "L4"]) == "(OnLayer('L1') or OnLayer('L4'))")
        #expect(throws: PcbConstraintsModel.Refusal.self) { try RuleQueryText.call("InComponent", ["J'1"]) }

        // The selected chip is replaced; Insert as OR keeps it beside the new term.
        #expect(RuleQueryText.inserting("OnLayer('L4')", into: text, term: chips[1].range, caret: nil).text == "InDifferentialPair('USB') and OnLayer('L4')")
        #expect(RuleQueryText.inserting("InNet('VBUS')", into: text, term: chips[0].range, caret: nil, op: .or).text
                == "(InDifferentialPair('USB') or InNet('VBUS')) and OnLayer('L1')")
        // All is replaced; an Or query joined by And is parenthesized, a matching chain is not; a comparison always is.
        #expect(RuleQueryText.inserting("InNet('GND')", into: "All", term: nil, caret: nil).text == "InNet('GND')")
        #expect(RuleQueryText.inserting("IsTrack", into: "InNet('A') or InNet('B')", term: nil, caret: nil).text == "(InNet('A') or InNet('B')) and IsTrack")
        #expect(RuleQueryText.inserting("IsVia", into: "InNet('A') or InNet('B')", term: nil, caret: nil, op: .or).text == "InNet('A') or InNet('B') or IsVia")
        #expect(RuleQueryText.inserting("IsTrack", into: "Width > 10", term: nil, caret: nil).text == "(Width > 10) and IsTrack")
        // At a caret inside the text the generated text goes there.
        #expect(RuleQueryText.inserting("IsVia", into: "(  ) and IsPad", term: nil, caret: 2).text == "( IsVia ) and IsPad")
        // Operators: Not wraps the chip (parenthesized when needed), ( ) wraps it, And goes at the caret.
        #expect(RuleQueryText.applying("not", to: "IsTrack and InNet('A')", term: 0..<7, caret: nil).text == "not IsTrack and InNet('A')")
        #expect(RuleQueryText.applying("not", to: "(Width > 1) or IsVia", term: 0..<11, caret: nil).text == "not (Width > 1) or IsVia")
        #expect(RuleQueryText.applying("()", to: "IsTrack", term: 0..<7, caret: nil).text == "(IsTrack)")
        #expect(RuleQueryText.applying("and", to: "IsTrack", term: nil, caret: nil).text == "IsTrack and ")
        #expect(RuleQueryText.removing(chips[0], from: text, chips: chips, committed: text.utf16.count).text == "OnLayer('L1')")
        #expect(try RuleQueryText.snippet(try #require(PcbQuery.keyword(named: "Width")), argument: "") == ("(Width = )", 1))
        #expect(try RuleQueryText.snippet(try #require(PcbQuery.keyword(named: "InNetClass")), argument: "Power") == ("InNetClass('Power')", 0))
    }

    /// gui2 item 2: a Function menu click inserts the function unfinished, one empty slot per catalogue argument (one for a
    /// variadic keyword, as the catalogue marks HasCompParameterValue), the caret in the first; it stays in the draft (never a tag) with the caret inside, whatever the
    /// insertion path. Zero arguments: a condition is whole (and badges), a value awaits its comparison.
    @Test func functionInsertionLeavesTheCaretInside() throws {
        func snippet(_ name: String) throws -> (text: String, back: Int) { try RuleQueryText.snippet(try #require(PcbQuery.keyword(named: name)), argument: "") }
        #expect(try snippet("IsVia") == ("IsVia", 0))
        #expect(try snippet("Width") == ("(Width = )", 1))
        #expect(try snippet("InNetClass") == ("InNetClass()", 1) && (try snippet("InNet")) == ("InNet()", 1))
        #expect(try snippet("StrToNumber") == ("(StrToNumber(, ) = )", 7) && (try snippet("MAX")) == ("(MAX(, ) = )", 7) && (try snippet("HasCompParameterValue")) == ("HasCompParameterValue()", 1))
        func insert(_ name: String, into text: String, committed: Int, term: Range<Int>? = nil, op: PcbQuery.Operator = .and) throws -> RuleQueryText.Edit {
            let (generated, back) = try snippet(name)
            let result = RuleQueryText.inserting(generated, into: text, term: term, caret: nil, op: op, back: back)
            return RuleQueryText.badging(result, old: text, committed: committed, closes: back > 0 ? false : nil)
        }
        // One argument: `InNet(|)` in the draft, not a tag (it parses, so only `closes: false` keeps it out of the badges).
        #expect(try insert("InNet", into: "All", committed: 3) == .init(text: "InNet()", committed: 0, caret: 6))
        // Several arguments after a tag: the tag stays, the call is the draft, caret right after `StrToNumber(`.
        let several = try insert("StrToNumber", into: "IsVia", committed: 5)
        #expect(several == .init(text: "IsVia and (StrToNumber(, ) = )", committed: 10, caret: 13))
        #expect(RuleQueryText.draft(several.text, committed: several.committed).utf16.prefix(several.caret).elementsEqual("(StrToNumber(".utf16))
        // Zero arguments: a value keyword's caret is after `= `; a condition is a whole term and badges.
        #expect(try insert("Width", into: "IsVia", committed: 5) == .init(text: "IsVia and (Width = )", committed: 10, caret: 9))
        #expect(try insert("IsPad", into: "IsVia", committed: 5) == .init(text: "IsVia and IsPad", committed: 15, caret: 0))
        // Insert as OR on a selected tag: the caret is still inside the call, before the group's `)`.
        let or = RuleQueryText.inserting("InNet()", into: "IsVia and IsPad", term: 0..<5, caret: nil, op: .or, back: 1)
        #expect(or.text == "(IsVia or InNet()) and IsPad" && or.caret == 16)
        // Typing a name inside keeps the draft and badges nothing until the term ends.
        #expect(RuleQueryText.editing("InNet()", committed: 0, draft: "InNet('A')", selection: 6..<6) == .init(text: "InNet('A')", committed: 0, caret: 9))
    }

    /// Review round 2: a replacing paste keeps its newline; a helper inserting mid-draft badges nothing past its caret and keeps
    /// the caret there, while one replacing a badge keeps the badges before the draft; only none or a whole-draft selection
    /// (focus) leaves a pending caret.
    @Test func tokenBoxRoundTwoRegressions() {
        // 1. Select A in InNet('AB') and paste "X\n": a replacement, not a Return.
        #expect(RuleQueryText.editing("InNet('AB')", committed: 0, draft: "InNet('X\nB')") == .init(text: "InNet('X\nB')", committed: 0, caret: 9))
        #expect(RuleQueryText.editing("IsVia", committed: 0, draft: "IsVia\n").committed == 5)
        // 2. `IsVia and IsP` reopened, caret at the start, NOT: boundary 0, caret right after `not `.
        let reopened = RuleQueryText.applying("not", to: "IsVia and IsP", term: nil, caret: 0)
        #expect(RuleQueryText.badging(reopened, old: "IsVia and IsP", committed: 0) == .init(text: "not IsVia and IsP", committed: 0, caret: 4))
        // A finder replacing a badge before a typed draft keeps the badges up to the draft.
        let old = "IsVia and IsPad and Is", replaced = RuleQueryText.inserting("InNet('A')", into: old, term: 0..<5, caret: nil)
        #expect(RuleQueryText.badging(replaced, old: old, committed: 20) == .init(text: "InNet('A') and IsPad and Is", committed: 25, caret: 2))
        // Round 3: with the selection before the edit, a replacing paste ending in a newline is no Return, and a paste repeating
        // the text after it badges nothing past its real caret.
        #expect(RuleQueryText.editing("InNet('AB')", committed: 0, draft: "InNet('A\nB')", selection: 7..<8) == .init(text: "InNet('A\nB')", committed: 0, caret: 9))
        #expect(RuleQueryText.editing("IsVia", committed: 0, draft: "IsVia\n", selection: 5..<5).committed == 5)
        #expect(RuleQueryText.editing("IsVia and IsPad", committed: 0, draft: "IsVia and IsVia and IsPad", selection: 0..<0)
                == .init(text: "IsVia and IsVia and IsPad", committed: 10, caret: 0))
        // A stale selection that the new draft contradicts falls back to the inferred edit.
        #expect(RuleQueryText.editing("Is", committed: 0, draft: "Isa", selection: 3..<3) == .init(text: "Isa", committed: 0, caret: 3))
        // 3. Only a focus change's selection (none, or the whole draft) keeps the caret request.
        let d = "IsVia"
        #expect(RuleQueryText.coversDraft(d.startIndex..<d.endIndex, in: d))
        #expect(!RuleQueryText.coversDraft(d.startIndex..<d.startIndex, in: d))
        #expect(!RuleQueryText.coversDraft(d.index(before: d.endIndex)..<d.endIndex, in: d))
    }

    /// Accepting replaces the whole token (ASCII or not, quoted or a keyword), reuses an existing `(`, and parenthesizes a
    /// comparison before a logical operator; only unmodified keys drive the list.
    @Test func acceptingReplacesTheWholeToken() throws {
        var names = RuleQueryNames()
        names.nets = ["VBUS", "Ü_NET", "µA"].map { .init(name: $0) }
        func accept(_ text: String, caret: Int, _ label: String) throws -> String {
            let list = try #require(RuleQueryText.suggestions(text, caret: caret, names: names))
            return RuleQueryText.accepting(try #require(list.items.first { $0.label == label }), in: text, range: list.range).text
        }
        #expect(try accept("InNet('VBUS')", caret: 9, "VBUS") == "InNet('VBUS')")
        #expect(try accept("InNet('Ü_NET') and IsVia", caret: 8, "Ü_NET") == "InNet('Ü_NET') and IsVia")
        #expect(try accept("InNet('µA')", caret: 8, "µA") == "InNet('µA')")
        #expect(try accept("IsTrack and IsVia", caret: 4, "IsTrack") == "IsTrack and IsVia")
        #expect(try accept("IsTr", caret: 3, "IsTrack") == "IsTrack")
        #expect(try accept("InN('GND')", caret: 3, "InNet") == "InNet('GND')")
        #expect(try accept("IsPad = True ", caret: 13, "and") == "(IsPad = True) and ")
        #expect(try accept("IsVia and Width > 10 ", caret: 21, "or") == "(IsVia and Width > 10) or ")
        #expect(try accept("IsPad ", caret: 6, "and") == "IsPad and ")
    }

    /// Finder and Function-menu names follow the keyword's argument, not its editor group; spatial predicates are Geometry.
    @Test func argumentDomainsAndMenuColumns() throws {
        #expect(RuleQueryNames.domain("HasFootprint") == .footprints && RuleQueryNames.domain("InComponentClass") == .componentClasses)
        #expect(RuleQueryNames.domain("InDifferentialPairClass") == .pairClasses && RuleQueryNames.domain("InPadClass") == nil)
        var names = RuleQueryNames()
        names.components = [.init(name: "U1", detail: "QFN32")]; names.footprints = [.init(name: "QFN32")]
        #expect(names.items(for: "HasFootprint").map(\.name) == ["QFN32"] && names.items(for: "InComponentClass").isEmpty)
        for name in ["InPolygon", "InNamedPolygon", "WithinRoom", "TouchesRoom", "OnGrid"] {
            #expect(RuleQueryText.menuColumn(try #require(PcbQuery.keyword(named: name))) == "Geometry")
        }
        #expect(RuleQueryText.menuColumn(try #require(PcbQuery.keyword(named: "InComponentClass"))) == "Membership")
    }

    /// DF-166: the word under the pointer in a typed draft gives its keyword's signature and meaning; spaces, unknown words,
    /// literals and operators give nothing.
    @Test func hoverWordHelp() throws {
        let draft = "IsVia and InNet('A') or Width > 5"
        let via = try #require(PcbQuery.keyword(named: "IsVia"))
        let hit = try #require(RuleQueryText.hoverWord(in: draft, at: 2))
        #expect(hit.range == 0..<5 && hit.help == RuleQueryText.signature(via) + "\n" + RuleQueryText.help(via))
        #expect(RuleQueryText.hoverWord(in: draft, at: 0)?.range == 0..<5 && RuleQueryText.hoverWord(in: draft, at: 4)?.range == 0..<5)
        #expect(RuleQueryText.hoverWord(in: draft, at: 5) == nil && RuleQueryText.hoverWord(in: draft, at: 6) == nil)
        #expect(RuleQueryText.hoverWord(in: draft, at: 10)?.range == 10..<15)
        #expect(RuleQueryText.hoverWord(in: draft, at: 17) == nil && RuleQueryText.hoverWord(in: draft, at: 100) == nil)
        #expect(RuleQueryText.hoverWord(in: "Bogus and IsVia", at: 2) == nil)
    }
}
