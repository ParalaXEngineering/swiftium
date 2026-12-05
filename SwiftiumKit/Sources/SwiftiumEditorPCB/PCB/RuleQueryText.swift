import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession

/// The text the rule editor generates and edits: finder calls, operator insertion, chips over the root's
/// terms, completions and the live match summary. The query text stays the source of truth; offsets are UTF-16.
public enum RuleQueryText {
    public typealias Refusal = PcbImpedanceDetail.Refusal

    /// `InNet('A')`, `InNet('A','B')` for a variadic keyword, else `(OnLayer('A') or OnLayer('B'))`; a name with an apostrophe
    /// is refused (no documented escape).
    public static func call(_ keyword: String, _ names: [String]) throws(Refusal) -> String {
        var literals: [String] = []
        for name in names {
            guard let literal = PcbQuery.literal(name) else {
                throw Refusal(reason: "“\(name)” contains an apostrophe, which a query string cannot hold (the language documents no escape).")
            }
            literals.append(literal)
        }
        let variadic = PcbQuery.keyword(named: keyword)?.variadic ?? false
        if literals.count == 1 || variadic { return "\(keyword)(\(literals.joined(separator: ",")))" }
        return "(" + literals.map { "\(keyword)(\($0))" }.joined(separator: " or ") + ")"
    }

    /// Whether `text` must be parenthesized as an operand of `op`: anything but a call, keyword, group, literal, Not or a chain
    /// of `op` itself (so `A or B` joined by and becomes `(A or B) and C`, and every comparison is parenthesized).
    public static func needsParentheses(_ text: String, as operand: PcbQuery.Operator) -> Bool {
        guard let root = PcbQuery.parse(text).root else { return false }
        switch root.kind {
        case .number, .string, .boolean, .identifier, .call, .group: return false
        case .unary(let op, _): return op != .not
        case .binary(let op, _, _): return op != operand
        case .comparison, .between: return true
        }
    }

    /// `text` with `generated` added: replacing the selected term (`Insert as OR` makes it `(term or generated)`), else at a caret
    /// inside the text, else joined after the whole query by `op` (an empty query or `All` is replaced). Returns the text and
    /// the caret after the insertion, or `back` UTF-16 units before the generated text's end (inside an unfinished call).
    public static func inserting(_ generated: String, into text: String, term: Range<Int>?, caret: Int?, op: PcbQuery.Operator = .and, back: Int = 0) -> (text: String, caret: Int) {
        let query = PcbQuery.parse(text), length = text.utf16.count
        if let term {
            let replacement = op == .or ? "(\(query.text(in: term)) or \(generated))" : generated
            return (query.replacing(term, with: replacement), term.lowerBound + replacement.utf16.count - (op == .or ? 1 : 0) - back)
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.lowercased() == "all" { return (generated, generated.utf16.count - back) }
        let end = length - text.reversed().prefix { $0.isWhitespace }.count
        if let caret, caret < end { return (query.replacing(caret..<caret, with: generated), caret + generated.utf16.count - back) }
        // A query ending with an operator, `(` or `,` (`A and `, `not `, `(`) takes the term as its operand, whether or not the
        // term finishes the query (the Function menu's `(Width = )` does not).
        if let last = PcbQuery.parse(trimmed).tokens.last,
           (last.kind == .reserved && ["and", "or", "xor", "not"].contains(last.text.lowercased())) || ["(", ",", "&&", "||"].contains(last.text) {
            let gap = text.last.map { $0.isWhitespace || $0 == "(" } ?? true ? "" : " ", joined = text + gap + generated
            return (joined, joined.utf16.count - back)
        }
        let base = needsParentheses(trimmed, as: op) ? "(\(trimmed))" : trimmed
        let joined = base + " \(op.rawValue) " + generated
        return (joined, joined.utf16.count - back)
    }

    /// The toolbar's And, Or, Not and ( ): Not and ( ) around the selected term (`not X`, `(X)`), else each at the caret (the
    /// end without one).
    public static func applying(_ op: String, to text: String, term: Range<Int>?, caret: Int?) -> (text: String, caret: Int) {
        let query = PcbQuery.parse(text)
        if let term, op == "not" || op == "()" {
            let t = query.text(in: term)
            let replacement = op == "()" ? "(\(t))" : needsParentheses(t, as: .not) ? "not (\(t))" : "not \(t)"
            return (query.replacing(term, with: replacement), term.lowerBound + replacement.utf16.count)
        }
        let u = Array(text.utf16), at = min(caret ?? u.count, u.count)
        // A space after a word or `)`, none after a space or `(` (`IsVia not ` is never `IsVianot `).
        let lead = at > 0 && ![32, 9, 10, 13, 40].contains(u[at - 1]) ? " " : ""
        let piece = lead + (op == "()" ? "()" : "\(op) ")
        return (query.replacing(at..<at, with: piece), at + (op == "()" ? lead.utf16.count + 1 : piece.utf16.count))
    }

    /// One root term drawn as a chip: a membership call as its group and names (`Pair` `USB`), an object type as `Object`, a
    /// keyword compared with a literal as its spaced name and comparison (`Hole Diameter` `= 25 mm`), else its text. An `error`
    /// chip is the rest of a query the user ended (Return) that does not parse.
    public struct Chip: Equatable {
        public enum Tone { case membership, layer, other, error }
        public var label: String?
        public var value: String
        public var tone: Tone
        public var range: Range<Int>
        public var joiner: PcbQuery.Operator?
        /// The catalogue keyword the chip shows (membership, object), else the term's first catalogue keyword: its tooltip and
        /// the selected chip's details.
        public var keyword: String?
        /// The term's text, which the board checks on its own (an incomplete or invalid tag turns red).
        public var source = ""
    }

    public static func chips(_ text: String) -> [Chip] {
        let query = PcbQuery.parse(text)
        return query.terms().map { term in
            let piece = query.text(in: term.range)
            var chip = Chip(label: nil, value: piece, tone: .other, range: term.range, joiner: term.joiner, source: piece)
            chip.keyword = PcbQuery.parse(piece).tokens.lazy.filter { $0.kind == .identifier }.compactMap { PcbQuery.keyword(named: $0.text)?.name }.first
            if let root = PcbQuery.parse(piece).root, let (keyword, names) = membership(root) {
                let group = keyword.editorGroup
                chip.label = group == .netClass ? "Class" : group.rawValue
                chip.value = names.joined(separator: ", ")
                chip.tone = group == .layer ? .layer : .membership
                chip.keyword = keyword.name
            } else if case .identifier(let name)? = PcbQuery.parse(piece).root?.kind, let keyword = PcbQuery.keyword(named: name), keyword.editorGroup == .objectType {
                chip.label = "Object"; chip.value = keyword.name; chip.keyword = keyword.name
            } else if let root = PcbQuery.parse(piece).root, let (keyword, value) = comparison(root, in: PcbQuery.parse(piece)) {
                chip.label = spaced(keyword.name); chip.value = value; chip.keyword = keyword.name
            }
            return chip
        }
    }

    /// A keyword (or its AsMM/AsMils) compared with a literal: the keyword and `= 25 mm`.
    private static func comparison(_ node: PcbQuery.Node, in query: PcbQuery) -> (PcbQuery.Keyword, String)? {
        switch node.kind {
        case .group(let inner): return comparison(inner, in: query)
        case .comparison(let op, let lhs, let rhs):
            var subject = lhs, unit = ""
            if case .call(let name, let arguments) = lhs.kind, arguments.count == 1, let u = ["asmm": " mm", "asmils": " mil"][name.lowercased()] {
                subject = arguments[0]; unit = u
            }
            guard case .identifier(let name) = subject.kind, let keyword = PcbQuery.keyword(named: name) else { return nil }
            switch rhs.kind {
            case .number, .string, .boolean, .unary(.minus, _): break
            default: return nil
            }
            return (keyword, "\(op == .like ? "Like" : op.rawValue) \(query.text(in: rhs.range))\(unit)")
        default: return nil
        }
    }

    /// `HoleDiameter` → `Hole Diameter`.
    private static func spaced(_ name: String) -> String {
        var s = ""
        for c in name { if c.isUppercase, s.last?.isLowercase == true { s.append(" ") }; s.append(c) }
        return s
    }

    /// A call of a membership keyword with string names, or an Or chain (or group) of the same one.
    private static func membership(_ node: PcbQuery.Node) -> (PcbQuery.Keyword, [String])? {
        switch node.kind {
        case .group(let inner): return membership(inner)
        case .call(let name, let arguments):
            guard let keyword = PcbQuery.keyword(named: name), [.net, .netClass, .pair, .component, .layer, .region].contains(keyword.editorGroup) else { return nil }
            let names = arguments.compactMap { if case .string(let v) = $0.kind { v } else { nil } }
            return names.count == arguments.count ? (keyword, names) : nil
        case .binary(.or, let lhs, let rhs), .binary(.orElse, let lhs, let rhs):
            guard let a = membership(lhs), let b = membership(rhs), a.0.name == b.0.name else { return nil }
            return (a.0, a.1 + b.1)
        default: return nil
        }
    }

    // MARK: Token editor: badges and the draft

    /// A token-editor edit: the query, where its badges end and the caret in the draft that follows them (UTF-16).
    public struct Edit: Equatable {
        public var text: String; public var committed: Int; public var caret: Int
        public init(text: String, committed: Int, caret: Int) { self.text = text; self.committed = committed; self.caret = caret }
    }

    /// Whether `text` is a whole query whose last term is finished: it parses cleanly and does not end in a bare value keyword
    /// (`Width` still awaits its comparison).
    public static func complete(_ text: String) -> Bool {
        let query = PcbQuery.parse(text)
        guard query.root != nil, query.diagnostics.isEmpty, let last = query.terms().last else { return false }
        if case .identifier(let name)? = PcbQuery.parse(query.text(in: last.range)).root?.kind, let k = PcbQuery.keyword(named: name) {
            return k.returns.caseInsensitiveCompare("Boolean") == .orderedSame
        }
        return true
    }

    private static func isSpace(_ c: UInt16) -> Bool { c == 32 || c == 9 || c == 10 || c == 13 }

    /// Where the badged part of `text` ends (UTF-16); the rest is the draft typed in the box. The commit rule: the badges run to
    /// the last And/Or joiner (with the spaces after it) at or after `from`, and not past `through` (the caret) when given,
    /// such that the text before it plus one more term parses with that term as the root's last. Typing
    /// `InNet('GND') and IsVia` badges `InNet('GND') and ` (chip Net GND, joiner AND) and leaves `IsVia` as the draft; a
    /// prefix that the next term would regroup stays text (`Width > 10 and ` reads `Width > (10 and …)` under Pascal
    /// precedence, `A or B and ` badges only `A or `). With `all` a complete query is badged whole: the user ended the term
    /// (Return, Space after it, a completion that closes it, focus leaving, a helper appending) or the query was loaded.
    /// Text with no such prefix stays entirely in the draft.
    public static func committing(_ text: String, from: Int = 0, through: Int? = nil, all: Bool = false) -> Int {
        let u = Array(text.utf16)
        if all, complete(text) { return u.count }
        var best = min(from, u.count)
        for token in PcbQuery.parse(text).tokens where token.range.lowerBound >= from && ["and", "or", "&&", "||"].contains(token.text.lowercased()) {
            var p = token.range.upperBound
            guard p < u.count, isSpace(u[p]) else { continue }
            while p < u.count, isSpace(u[p]) { p += 1 }
            if let through, p > through { continue }
            let probe = PcbQuery.parse(String(decoding: u[..<p], as: UTF16.self) + "All")
            if probe.diagnostics.isEmpty, probe.terms().last?.range == p..<p + 3 { best = max(best, p) }
        }
        return best
    }

    /// The text as its draft's term ends (Return, a space after it, blur): length suffixes become the documented AsMM/AsMils
    /// (never saved as typed), and a comparison after a badged joiner is parenthesized as generated text must be (for example
    /// `IsVia and Width = 1` reads `(IsVia and Width) = 1`). The badges are never rewritten.
    public static func ended(_ text: String, committed: Int) -> String {
        let u = Array(text.utf16), c = min(committed, u.count), head = String(decoding: u[..<c], as: UTF16.self)
        let draft = PcbQuery.normalizingLengthSuffixes(String(decoding: u[c...], as: UTF16.self)).text
        let body = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let op = badges(text, committed: c).last?.joiner, let root = PcbQuery.parse(body).root else { return head + draft }
        switch root.kind {
        case .comparison, .between:
            let lead = draft.prefix { $0.isWhitespace }, trail = String(draft.reversed().prefix { $0.isWhitespace }.reversed())
            return needsParentheses(body, as: op) ? head + lead + "(" + body + ")" + trail : head + draft
        default: return head + draft
        }
    }

    /// The draft: the text after the badges.
    public static func draft(_ text: String, committed: Int) -> String {
        let u = Array(text.utf16)
        return String(decoding: u[min(committed, u.count)...], as: UTF16.self)
    }

    /// The badges of `text[..<committed]`: its chips when it parses, else (it ends with a joiner) the chips of the terms before
    /// that joiner, the last one carrying it, else (Return ended a rest that does not parse) the badges before that rest and the
    /// rest as one error chip.
    public static func badges(_ text: String, committed: Int) -> [Chip] {
        let u = Array(text.utf16), head = String(decoding: u[..<min(committed, u.count)], as: UTF16.self)
        guard !head.allSatisfy(\.isWhitespace) else { return [] }
        if PcbQuery.parse(head).root != nil { return chips(head) }
        let probe = chips(head + "All")
        if probe.last?.range.lowerBound == head.utf16.count { return Array(probe.dropLast()) }
        let valid = committing(head), end = head.utf16.count - head.reversed().prefix(while: \.isWhitespace).count
        guard valid < end else { return [] }
        let rest = String(decoding: Array(head.utf16)[valid..<end], as: UTF16.self)
        return badges(head, committed: valid) + [Chip(label: nil, value: rest, tone: .error, range: valid..<end, joiner: nil, source: rest)]
    }

    /// The caret in the draft for a caret in the text: after the inserted text, or the draft's end when that text was badged.
    private static func local(_ caret: Int, _ text: String, _ committed: Int) -> Int {
        let n = text.utf16.count
        return caret >= committed ? min(caret, n) - committed : n - committed
    }

    /// The draft field changed to `typed`. The badges stay; a space separates the draft from a badge it would run into (the space belongs to the badges, so the draft is exactly what was typed); the first
    /// character replaces a lone `All` badge; one newline typed alone (Return on a soft keyboard) is consumed and ends the term,
    /// as does a space typed at the end after a complete term (pasted or loaded newlines stay, the query treats them as
    /// spaces); a joiner typed before the caret badges what precedes it.
    /// `selection` is the draft's selection before the edit (UTF-16, in the old draft): the range the typed or pasted text
    /// replaced.
    public static func editing(_ text: String, committed: Int, draft typed: String, selection: Range<Int>? = nil) -> Edit {
        let u = Array(text.utf16), c = min(committed, u.count), old = Array(u[c...])
        var head = String(decoding: u[..<c], as: UTF16.self), new = Array(typed.utf16)
        // The edit: `old[lo..<hi]` became `new[lo..<caret]`. The pre-edit selection gives it when the new draft agrees with it
        // (old text kept before lo and after hi); else it is inferred (common prefix, then common suffix), a fallback that
        // misplaces a paste repeating its neighbours' text.
        var lo: Int, hi: Int
        if let selection, selection.upperBound <= old.count, new.count >= old.count - selection.count,
           new[..<selection.lowerBound].elementsEqual(old[..<selection.lowerBound]),
           new[(new.count - (old.count - selection.upperBound))...].elementsEqual(old[selection.upperBound...]) {
            (lo, hi) = (selection.lowerBound, selection.upperBound)
        } else {
            lo = zip(old, new).prefix { $0 == $1 }.count
            hi = old.count - min(zip(old.reversed(), new.reversed()).prefix { $0 == $1 }.count, min(old.count, new.count) - lo)
        }
        var caret = new.count - (old.count - hi)
        // Return: a newline typed alone at a caret (nothing selected, nothing else inserted).
        let returned = lo == hi && caret - lo == 1 && (new[lo] == 10 || new[lo] == 13)
        if returned { new.remove(at: lo); caret -= 1 }
        let plain = String(decoding: new, as: UTF16.self)
        if old.isEmpty, !plain.isEmpty, head.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("All") == .orderedSame { head = "" }
        let gap = head.last.map { !$0.isWhitespace } == true && plain.first.map { !$0.isWhitespace } == true ? " " : ""
        var result = head + gap + plain
        caret += head.utf16.count + gap.utf16.count
        let ends = returned || (new.count > old.count && plain.last?.isWhitespace == true && caret == result.utf16.count)
        let normalized = ends ? ended(result, committed: head.utf16.count) : result
        if normalized != result { caret = max(head.utf16.count, caret + normalized.utf16.count - result.utf16.count); result = normalized }
        let end = committing(result, from: head.utf16.count + gap.utf16.count, through: caret, all: ends)
        return Edit(text: result, committed: end, caret: local(caret, result, end))
    }

    /// Where the badges end after a helper, a toolbar operator or a completion gave `result`: the whole query when the edit ends
    /// the term (`closes`; for a helper, when the draft was empty or the insertion is at the end) and it is complete, else the
    /// last complete term before a joiner, never past the insertion. The caret stays after the inserted text (the draft's end
    /// when that text is badged).
    public static func badging(_ result: (text: String, caret: Int), old: String, committed: Int, closes: Bool? = nil) -> Edit {
        let ends = closes ?? (draft(old, committed: committed).allSatisfy(\.isWhitespace) || result.caret >= result.text.utf16.count)
        // Never past the insertion caret, nor (an insertion in the badges) past where the draft started, shifted by the edit.
        let through = max(result.caret, committed + result.text.utf16.count - old.utf16.count)
        let end = committing(result.text, through: through, all: ends)
        return Edit(text: result.text, committed: end, caret: local(result.caret, result.text, end))
    }

    /// A chip's Edit as Text: it and everything after it go back into the draft, the caret at the end of its text.
    public static func reopening(_ chip: Chip, in text: String) -> Edit {
        let n = text.utf16.count, start = min(chip.range.lowerBound, n)
        return Edit(text: text, committed: start, caret: min(chip.range.upperBound, n) - start)
    }

    /// Where a helper inserts: the caret recorded while the draft had focus, while the text is still the one it was recorded on
    /// (a finder's search field takes the focus, and blur may badge the draft without changing the text).
    public static func insertionCaret(_ recorded: (text: String, caret: Int)?, in text: String) -> Int? {
        guard let recorded, recorded.text == text else { return nil }
        return min(recorded.caret, text.utf16.count)
    }

    /// The toolbar operators' tooltips: And/Or join at the caret; Not and ( ) wrap the selected chip, else go in at the caret.
    public static func toolbarHelp(_ op: String, selected: Bool) -> String {
        switch op {
        case "and": "Join the next term with And: both conditions must hold"
        case "or": "Join the next term with Or: either condition may hold"
        case "not": selected ? "Negate the selected chip" : "Insert Not: the next term must not hold"
        default: selected ? "Wrap the selected chip in parentheses" : "Insert parentheses to group terms"
        }
    }

    /// The text a chip edits in place: its term without the parentheses around it (put back as needed by `replacing`).
    public static func editable(_ chip: Chip) -> String {
        let query = PcbQuery.parse(chip.source)
        if case .group(let inner)? = query.root?.kind { return query.text(in: inner.range) }
        return chip.source
    }

    /// A chip edited in place: its term becomes `typed` (length suffixes rewritten, parenthesized as an operand of the chain's
    /// joiner), the badges around it kept and the draft untouched; an empty edit removes the chip. Nil when the edit would break
    /// or regroup the badges after it (the editor keeps the edit open with its diagnostic); the last chip may become an error
    /// chip.
    public static func replacing(_ chip: Chip, with typed: String, in text: String, chips: [Chip], committed: Int) -> Edit? {
        let typed = PcbQuery.normalizingLengthSuffixes(typed.trimmingCharacters(in: .whitespacesAndNewlines)).text
        guard !typed.isEmpty else { return removing(chip, from: text, chips: chips, committed: committed) }
        let op = chips.lazy.compactMap(\.joiner).first
        let piece = op.map { needsParentheses(typed, as: $0) } == true ? "(\(typed))" : typed
        let new = PcbQuery.parse(text).replacing(chip.range, with: piece), end = committed + piece.utf16.count - chip.range.count
        let after = badges(new, committed: end)
        guard chip == chips.last || (after.count == chips.count && !after.contains { $0.tone == .error }) else { return nil }
        return Edit(text: new, committed: end, caret: new.utf16.count - end)
    }

    /// The text without a badge and its joiner (a last badge's joiner before the draft goes with it) and where the badges then
    /// end; an empty query becomes `All`. The caret goes to the draft's end.
    public static func removing(_ chip: Chip, from text: String, chips: [Chip], committed: Int) -> Edit {
        guard let i = chips.firstIndex(of: chip) else { return Edit(text: text, committed: committed, caret: local(text.utf16.count, text, committed)) }
        let range = i + 1 < chips.count ? chip.range.lowerBound..<chips[i + 1].range.lowerBound
            : chip.joiner != nil ? chip.range.lowerBound..<max(chip.range.upperBound, committed)
            : i > 0 ? chips[i - 1].range.upperBound..<chip.range.upperBound : chip.range
        let kept = PcbQuery.parse(text).replacing(range, with: ""), rest = String(kept.drop(while: \.isWhitespace))
        if rest.allSatisfy(\.isWhitespace) { return Edit(text: "All", committed: 3, caret: 0) }
        let end = max(0, committed - range.count - (kept.utf16.count - rest.utf16.count))
        return Edit(text: rest, committed: end, caret: rest.utf16.count - end)
    }

    /// A keyword's tooltip: its meaning, and whether match counts using it may be incomplete.
    public static func help(_ k: PcbQuery.Keyword) -> String { k.meaning + (countNote(k).map { " " + $0 } ?? "") }

    /// The catalogue keyword under UTF-16 `offset` of a typed draft (a call's name too), with its range and the help a chip of it
    /// shows on hover (signature, meaning, count note); nil between words, on an unknown word or a literal.
    public static func hoverWord(in draft: String, at offset: Int) -> (range: Range<Int>, help: String)? {
        guard let token = PcbQuery.parse(draft).tokens.first(where: { $0.range.contains(offset) }), token.kind == .identifier,
              let keyword = PcbQuery.keyword(named: token.text) else { return nil }
        return (token.range, signature(keyword) + "\n" + help(keyword))
    }

    /// `InNet(NetName1, NetName2, NetNamen) → Boolean`.
    public static func signature(_ k: PcbQuery.Keyword) -> String {
        k.name + (k.arguments.isEmpty ? "" : "(" + k.arguments.map(\.name).joined(separator: ", ") + ")") + " → " + k.returns
    }

    /// Why match counts using a keyword may be incomplete, by the catalogue's evaluability; nil when the model
    /// has its data. Counts are the query's matches, not DRC results.
    public static func countNote(_ k: PcbQuery.Keyword) -> String? {
        switch k.evaluable {
        case .yes: nil
        case .partial: "Match count may be incomplete: Swiftium evaluates \(k.name) only in part (\(k.evaluableNote))."
        case .no: "Match count may be incomplete: Swiftium cannot evaluate \(k.name) yet (\(k.evaluableNote))."
        }
    }

    /// A tag's problem when the board checks its term alone: incomplete (a value with no comparison, a call missing its
    /// arguments) or invalid; nil when it is a condition.
    public static func issue(_ chip: Chip, _ status: PcbQueryMatch.Status?) -> String? {
        if chip.tone == .error { return "Invalid: " + (PcbQuery.parse(chip.source).diagnostics.first?.message ?? "the term does not parse") }
        guard case .invalid(let message)? = status else { return nil }
        if let k = chip.keyword.flatMap(PcbQuery.keyword(named:)), let root = PcbQuery.parse(chip.source).root {
            let value = k.returns.caseInsensitiveCompare("Boolean") != .orderedSame
            switch root.kind {
            case .call(_, let arguments) where arguments.isEmpty && !k.arguments.isEmpty:
                return "Incomplete: \(k.name) needs its arguments, \(signature(k))."
            case .identifier where value, .call where value:
                return "Incomplete: \(k.name) returns \(k.returns), not a condition; compare it with a value."
            default: break
            }
        }
        return "Invalid: " + message
    }

    /// What an operator row does.
    public static let operatorHelp = [
        "and": "Both conditions must hold", "or": "Either condition may hold", "xor": "Exactly one of the two conditions holds",
        "and not": "The first condition holds and the second does not", "=": "Equal to", "<>": "Not equal to", "<": "Less than",
        ">": "Greater than", "<=": "Less than or equal to", ">=": "Greater than or equal to",
        "like": "Matches a text pattern (* any run, ? one character)", "between": "Within a low and a high bound, both included",
    ]

    /// What the caret is completing: a membership keyword's name argument (after `InNet(`, inside `InNet('VB` or unquoted
    /// `InNet(VB`), or a keyword.
    public enum Completion: Equatable {
        /// `range` is replaced by the quoted name, with `)` when `close`.
        case names(PcbQuery.Keyword, prefix: String, range: Range<Int>, close: Bool)
        case keyword(prefix: String, range: Range<Int>)
    }

    private static func isWord(_ c: UInt16) -> Bool { (65...90).contains(c) || (97...122).contains(c) || (48...57).contains(c) || c == 95 }

    public static func completion(_ text: String, caret: Int, minimum: Int = 2) -> Completion? {
        let u = Array(text.utf16), caret = min(caret, u.count)
        let quote: UInt16 = 39, open: UInt16 = 40, close: UInt16 = 41, comma: UInt16 = 44
        let quotes = u[..<caret].filter { $0 == quote }.count
        var w = caret
        while w > 0, isWord(u[w - 1]) { w -= 1 }
        // The argument's start: its opening quote, else the unquoted word being typed.
        let start = quotes % 2 == 1 ? u[..<caret].lastIndex(of: quote)! : w
        // The argument list's opening: `(` or `,` before it, spaces skipped.
        var j = start - 1
        while j >= 0, u[j] == 32 { j -= 1 }
        if j >= 0, u[j] == open || u[j] == comma {
            var k = j, depth = 0
            while k >= 0 {
                if u[k] == close { depth += 1 } else if u[k] == open { if depth == 0 { break }; depth -= 1 }
                k -= 1
            }
            var n = k - 1
            while n >= 0, isWord(u[n]) { n -= 1 }
            let name = k > 0 ? String(decoding: u[(n + 1)..<k], as: UTF16.self) : ""
            if let keyword = PcbQuery.keyword(named: name), RuleQueryNames.domain(keyword.name) != nil {
                // The whole argument is replaced: a quoted name through its closing quote, an unquoted word to its end
                // (`InNet('VB|US')` gives `InNet('VBUS')`); an unclosed quote ends at the caret.
                var end = caret
                if quotes % 2 == 1 {
                    var e = caret
                    while e < u.count, u[e] != quote, u[e] != close, u[e] != comma { e += 1 }
                    if e < u.count, u[e] == quote { end = e + 1 }
                } else {
                    while end < u.count, isWord(u[end]) { end += 1 }
                }
                var next = end
                while next < u.count, u[next] == 32 { next += 1 }
                let prefix = String(decoding: u[(quotes % 2 == 1 ? start + 1 : start)..<caret], as: UTF16.self)
                return .names(keyword, prefix: prefix, range: start..<end, close: next >= u.count || (u[next] != close && u[next] != comma))
            }
        }
        guard quotes % 2 == 0, caret - w >= minimum, w == caret || !(48...57).contains(u[w]) else { return nil }
        // The whole word is replaced, also its part after the caret (`Is|Track`).
        var end = caret
        while end < u.count, isWord(u[end]) { end += 1 }
        return .keyword(prefix: String(decoding: u[w..<caret], as: UTF16.self), range: w..<end)
    }

    /// One row of the completion list: what it shows, what replaces the typed range, and its badge.
    public struct Suggestion: Equatable, Sendable {
        public enum Kind: Equatable, Sendable { case keyword(PcbQuery.Keyword.Group), name(String), op, value }
        public var label: String, insert: String, kind: Kind
        public var detail = ""
        /// The catalogue keyword, for the list's signature and meaning footer.
        public var keyword: String?
        /// The row's tooltip: a keyword's meaning, a name's detail, what an operator does.
        public var help: String {
            switch kind {
            case .keyword: keyword.flatMap(PcbQuery.keyword(named:)).map(RuleQueryText.help) ?? label
            case .name: detail.isEmpty ? label : detail
            case .op: RuleQueryText.operatorHelp[label.lowercased()] ?? detail
            case .value: "A documented value of \(detail)"
            }
        }
        /// Accepting it finishes a term: a name or a value, or a Boolean keyword without arguments.
        public var closesTerm: Bool {
            switch kind {
            case .name, .value: true
            case .keyword: keyword.flatMap(PcbQuery.keyword(named:)).map { $0.arguments.isEmpty && $0.returns.caseInsensitiveCompare("Boolean") == .orderedSame } ?? false
            case .op: false
            }
        }
        public var badge: String {
            switch kind {
            case .keyword(let group): group == .netClass ? "Class" : group.rawValue
            case .name(let what): what
            case .op: "Operator"
            case .value: "Value"
            }
        }
    }
    public struct Suggestions: Equatable, Sendable { public var range: Range<Int>; public var items: [Suggestion] }

    /// The keywords the editor offers first: the board's common membership, object and layer predicates.
    public static let preferred = ["InNet", "InNetClass", "InDifferentialPair", "InComponent", "InComponentClass", "OnLayer", "IsTrack", "IsArc",
                            "IsVia", "IsPad", "IsSMTPin", "IsThruPin", "IsPolygon", "IsFill", "IsRegion", "IsText", "InPolygon",
                            "HasFootprint", "Width", "HoleSize", "Name", "All"]

    /// Keywords for a typed word, as a code editor ranks them: names (or aliases) starting with it, then names containing it
    /// at a word start, then anywhere; within each, the common predicates, what the model evaluates, then shorter names.
    /// An alias shows its canonical name. ponytail: no corpus frequency in the ranking; the common list stands for it.
    public static func keywords(matching prefix: String, limit: Int = 8) -> [PcbQuery.Keyword] {
        let p = prefix.lowercased()
        // A common keyword matching at a word start ranks with the prefix matches (`net` offers InNet first).
        func rank(_ s: Spelling) -> Int? {
            if p.isEmpty || s.lower.hasPrefix(p) { return 0 }
            if s.words.contains(where: { $0.hasPrefix(p) }) { return s.preferred ? 0 : 1 }
            return s.lower.contains(p) ? 2 : nil
        }
        var best: [String: (Int, PcbQuery.Keyword)] = [:]
        for (canonical, spellings) in spellings {
            // A complete keyword without arguments needs nothing more; one with arguments still offers its `(`.
            guard let r = spellings.compactMap(rank).min(), canonical.name.lowercased() != p || !canonical.arguments.isEmpty else { continue }
            if (best[canonical.name]?.0 ?? .max) > r { best[canonical.name] = (r, canonical) }
        }
        func order(_ k: PcbQuery.Keyword) -> Int { preferred.firstIndex(of: k.name) ?? (preferred.count + (k.evaluable == .yes ? 0 : k.evaluable == .partial ? 1 : 2)) }
        return best.values.sorted { ($0.0, order($0.1), $0.1.name.count, $0.1.name) < ($1.0, order($1.1), $1.1.name.count, $1.1.name) }.prefix(limit).map(\.1)
    }

    /// A catalogue name or alias, lowercased whole and by word, built once (ranking 609 rows used to re-title each per call).
    private struct Spelling: Sendable { var lower: String, words: [String], preferred: Bool }
    private static let spellings: [(PcbQuery.Keyword, [Spelling])] = PcbQuery.keywords.compactMap { k in
        PcbQuery.keyword(named: k.name).map { canonical in
            (canonical, ([k.name] + k.aliases).map { name in
                Spelling(lower: name.lowercased(), words: ConstraintFacts.kindTitle(name).lowercased().split(separator: " ").map(String.init), preferred: preferred.contains(name))
            })
        }
    }

    /// `*` any run, `?` one character, ignoring case: greedy with one backtrack point, O(pattern × name).
    public static func wildcard(_ pattern: String, _ name: String) -> Bool {
        let p = Array(pattern.lowercased()), n = Array(name.lowercased())
        var i = 0, j = 0, star = -1, resume = 0
        while j < n.count {
            if i < p.count, p[i] == "?" || p[i] == n[j] { i += 1; j += 1 }
            else if i < p.count, p[i] == "*" { star = i; resume = j; i += 1 }
            else if star >= 0 { i = star + 1; resume += 1; j = resume }
            else { return false }
        }
        while i < p.count, p[i] == "*" { i += 1 }
        return i == p.count
    }

    /// The completion list at the caret: names for a keyword's argument (prefix, then contains; a wildcard pattern where the
    /// keyword takes one), operators after a complete term (comparisons after a value), a Text property's documented values
    /// after its comparison, keywords for a word being typed. Nothing at an empty caret unless `invoked` (Ctrl-Space).
    public static func suggestions(_ text: String, caret: Int, names: RuleQueryNames, invoked: Bool = false) -> Suggestions? {
        let u = Array(text.utf16), caret = min(caret, u.count)
        switch completion(text, caret: caret, minimum: 0) {
        case .names(let keyword, let prefix, let range, let close)?:
            let p = prefix.lowercased(), all = names.items(for: keyword.name)
            let ranked = all.filter { $0.name.lowercased().hasPrefix(p) } + all.filter { !$0.name.lowercased().hasPrefix(p) && $0.name.lowercased().contains(p) }
            var items = ranked.prefix(8).compactMap { item -> Suggestion? in
                PcbQuery.literal(item.name).map { Suggestion(label: item.name, insert: $0 + (close ? ")" : ""), kind: .name(Self.noun(keyword.name)), detail: item.detail) }
            }
            if keyword.wildcards, !prefix.isEmpty, let literal = PcbQuery.literal(prefix.uppercased() + "*") {
                let n = all.count { Self.wildcard(prefix + "*", $0.name) }
                items.append(Suggestion(label: prefix.uppercased() + "*", insert: literal + (close ? ")" : ""), kind: .name("Pattern"), detail: "\(n) matching"))
            }
            return items.isEmpty ? nil : Suggestions(range: range, items: items)
        case .keyword(let prefix, let range)?:
            let p = prefix.lowercased()
            let ops = operators(before: range.lowerBound, in: u).filter { $0.label.lowercased().hasPrefix(p) }
            if p.isEmpty, !ops.isEmpty { return Suggestions(range: range, items: Array(ops.prefix(8))) }
            guard !p.isEmpty || invoked else { return nil }
            let words = keywords(matching: prefix).map { k in
                Suggestion(label: k.name, insert: k.name + (k.arguments.isEmpty ? "" : "("), kind: .keyword(k.editorGroup),
                           detail: k.name.lowercased().hasPrefix(p) ? "" : k.aliases.first { $0.lowercased().hasPrefix(p) }.map { "alias \($0)" } ?? "",
                           keyword: k.name)
            }
            let items = Array((ops + words).prefix(8))
            return items.isEmpty ? nil : Suggestions(range: range, items: items)
        case nil:
            return nil
        }
    }

    private static func noun(_ keyword: String) -> String {
        switch RuleQueryNames.domain(keyword) {
        case .nets: "Net"; case .netClasses: "Class"; case .pairs: "Pair"; case .pairClasses: "Pair class"; case .components: "Component"
        case .componentClasses: "Component class"; case .footprints: "Footprint"; case .layers: "Layer"; case nil: "Name"
        }
    }

    /// Operators for the word at `start`: after a complete term and a space, the logical ones (comparisons first after a value
    /// keyword); after a comparison operator on a property with documented values, those values.
    private static func operators(before start: Int, in u: [UInt16]) -> [Suggestion] {
        var j = start - 1
        guard j >= 0, u[j] == 32 else { return [] }
        while j >= 0, u[j] == 32 { j -= 1 }
        guard j >= 0 else { return [] }
        let head = String(decoding: u[...j], as: UTF16.self)
        // After `Property =`: the property's documented values.
        if let op = ["<=", ">=", "<>", "=", "<", ">"].first(where: head.hasSuffix) ?? (head.lowercased().hasSuffix(" like") ? "like" : nil) {
            let before = head.dropLast(op.count).trimmingCharacters(in: .whitespaces)
            let name = String(before.reversed().prefix { $0.isLetter || $0.isNumber || $0 == "_" }.reversed())
            guard let k = PcbQuery.keyword(named: name), !k.domain.isEmpty else { return [] }
            return k.domain.compactMap { v in PcbQuery.literal(v).map { Suggestion(label: v, insert: $0, kind: .value, detail: k.name) } }
        }
        let c = u[j], quotes = u[...j].filter { $0 == 39 }.count
        guard isWord(c) || c == 41 || (c == 39 && quotes % 2 == 0) else { return [] }
        // The last word ends a term unless it is itself an operator (`and`, `not`, `like`, …).
        var w = j
        while w >= 0, isWord(u[w]) { w -= 1 }
        let word = isWord(c) ? String(decoding: u[(w + 1)...j], as: UTF16.self) : ""
        guard !["and", "or", "xor", "not", "like", "between", "div", "mod"].contains(word.lowercased()) else { return [] }
        let logical = [("and", "Both conditions"), ("or", "Either condition"), ("xor", "Exactly one condition"), ("and not", "The first, not the second")]
            .map { Suggestion(label: $0.0, insert: $0.0 + " ", kind: .op, detail: $0.1) }
        guard let k = PcbQuery.keyword(named: word), k.returns.caseInsensitiveCompare("Boolean") != .orderedSame else { return logical }
        let comparisons = ["=", "<>", "<", ">", "<=", ">=", "Like", "Between"]
            .map { Suggestion(label: $0, insert: $0 == "Between" ? "Between  And " : $0 + " ", kind: .op, detail: "\(k.name) returns \(k.returns)") }
        return comparisons + logical
    }

    /// Whether the query's first diagnostic belongs to the token being typed (a code editor's grace): the completion list is
    /// showing, or the caret is within or at the end of the diagnostic's range. The pane then keeps its last valid chips and
    /// says "Typing…" until the caret leaves, the field loses focus or the text rests.
    public static func typing(_ text: String, caret: Int?, listShowing: Bool) -> Bool {
        typing(PcbQuery.parse(text).diagnostics.first, caret: caret, listShowing: listShowing)
    }
    public static func typing(_ diagnostic: PcbQuery.Diagnostic?, caret: Int?, listShowing: Bool) -> Bool {
        guard let diagnostic else { return false }
        if listShowing { return true }
        guard let caret else { return false }
        return diagnostic.range.lowerBound <= caret && caret <= diagnostic.range.upperBound
    }

    /// Where a key in a query goes: Return to an open finder's Insert (on any pane, before the list or the draft), else to the
    /// completion list shown, else to the query (`returnKey`).
    public enum KeyTarget: Equatable { case finder, list, query, other }
    public static func returnTarget(_ isReturn: Bool, finderOpen: Bool, listShown: Bool) -> KeyTarget {
        guard isReturn else { return .other }
        return finderOpen ? .finder : listShown ? .list : .query
    }

    /// What Return or Tab accepts: the row highlighted in the list shown, as the current list offers it with its range; nil when
    /// the current text and caret no longer offer it (the shown list is stale), so an unseen row is never accepted.
    public static func highlightedRow(_ shown: Suggestions, _ highlighted: Int, current: Suggestions?) -> (Suggestion, Range<Int>)? {
        guard let current, !shown.items.isEmpty, let item = reoffered(shown.items[min(max(highlighted, 0), shown.items.count - 1)], in: current) else { return nil }
        return (item, current.range)
    }

    /// Return without a completion list: end the term being typed (its length suffixes rewritten, the text then badged to
    /// `end`); a draft whose query does not parse (`InNet(`) or names an unknown keyword is badged whole, a rest that does not
    /// parse as an error chip; with the term entry complete (nothing left in the draft) submit, the editor's OK; a bare value
    /// keyword (`Width`) nothing.
    public enum ReturnKey: Equatable { case endTerm(String, Int), submit, none }
    /// `edited`: the draft was typed in; an unedited (loaded) draft is never rewritten.
    public static func returnKey(_ text: String, committed: Int, edited: Bool = true) -> ReturnKey {
        let blank = draft(text, committed: committed).allSatisfy(\.isWhitespace), text = edited ? ended(text, committed: committed) : text
        if !blank, !PcbQuery.parse(text).diagnostics.isEmpty { return .endTerm(text, text.utf16.count) }
        let end = committing(text, from: committed, all: true)
        if end > committed { return .endTerm(text, end) }
        return blank ? .submit : .none
    }

    /// A row of a list shown earlier, as the current list offers it; nil when it no longer does (its answer was stale).
    public static func reoffered(_ item: Suggestion, in list: Suggestions?) -> Suggestion? {
        list?.items.first { $0.label == item.label && $0.insert == item.insert && $0.kind == item.kind }
    }

    /// The text with a suggestion accepted: `range` replaced, the caret after it (inside `Between … And`).
    /// A keyword before an existing `(` reuses it; a logical operator after a comparison (Like, Between) parenthesizes that term
    /// first, as generated text must (`IsPad = True and X` would parse as `IsPad = (True and X)`).
    public static func accepting(_ suggestion: Suggestion, in text: String, range: Range<Int>) -> (text: String, caret: Int) {
        var text = text, range = range, insert = suggestion.insert
        let u = Array(text.utf16)
        if insert.hasSuffix("("), range.upperBound < u.count, u[range.upperBound] == 40 { insert.removeLast(); range = range.lowerBound..<range.upperBound + 1; insert += "(" }
        if case .op = suggestion.kind, let op = ["and not": PcbQuery.Operator.and, "and": .and, "or": .or, "xor": .xor][suggestion.label] {
            let head = String(decoding: u[..<range.lowerBound], as: UTF16.self)
            let trimmed = String(head.reversed().drop(while: \.isWhitespace).reversed()), query = PcbQuery.parse(trimmed)
            if let last = query.terms().last, needsParentheses(query.text(in: last.range), as: op),
               PcbQuery.parse(query.text(in: last.range)).root.map({ if case .comparison = $0.kind { true } else if case .between = $0.kind { true } else { false } }) == true {
                let wrapped = query.replacing(last.range, with: "(" + query.text(in: last.range) + ")") + String(head.dropFirst(trimmed.count))
                text = wrapped + String(decoding: u[range.lowerBound...], as: UTF16.self)
                range = range.lowerBound + 2..<range.upperBound + 2
            }
        }
        let replaced = PcbQuery.parse(text).replacing(range, with: insert)
        let caret = range.lowerBound + (suggestion.label == "Between" ? "Between ".utf16.count : insert.utf16.count)
        return (replaced, caret)
    }

    /// The match line of a pane: counts, the reason it cannot be evaluated, or (some candidates unknown) the counts found so
    /// far with "Match count may be incomplete" and a note naming what Swiftium cannot evaluate (never a zero for unknown).
    public static func summary(_ match: PcbQueryMatch) -> (text: String, ok: Bool?, note: String?) {
        func n(_ count: Int, _ noun: String) -> String? { count == 0 ? nil : "\(count) \(noun)\(count == 1 ? "" : "s")" }
        let counts = [n(match.netNames.count, "net"), n(match.componentCount, "component"), n(match.primitiveCount, "primitive")].compactMap { $0 }
        switch match.status {
        case .invalid(let message): return (message, false, nil)
        case .exact: return (counts.isEmpty ? "No matches" : counts.joined(separator: " · "), true, nil)
        case .partial(let unsupported):
            let what = unsupported.isEmpty ? "part of this query" : unsupported.joined(separator: ", ")
            let note = "Swiftium cannot fully evaluate \(what) on this board, so \(match.unknownCount.formatted()) object\(match.unknownCount == 1 ? "" : "s") may match but \(match.unknownCount == 1 ? "is" : "are") not counted. These are query matches, not DRC results."
            return ((counts + ["Match count may be incomplete"]).joined(separator: " · "), nil, note)
        }
    }
}

extension RuleQueryText {
    /// The Function menu's spatial predicates (polygons, rooms, regions, grid): Geometry, and listed first.
    public static let spatial = ["InPolygon", "InPoly", "InNamedPolygon", "IsNamedPolygon", "WithinRoom", "TouchesRoom", "InRegion",
                                 "InRegionAbsolute", "InRegionRelative", "InLayerStackRegion", "OnGrid"]
    /// The menu's columns: membership by the catalogue's net/class/pair/component/layer groups, object types, properties, and
    /// Geometry for spatial predicates and then the catalogue's geometry and other functions.
    public static func menuColumn(_ k: PcbQuery.Keyword) -> String {
        if spatial.contains(k.name) { return "Geometry" }
        switch k.editorGroup {
        case .net, .netClass, .pair, .component, .layer: return "Membership"
        case .objectType: return "Object type"
        case .region where k.name.hasPrefix("Is"): return "Object type"
        case .property: return "Properties"
        case .geometry, .region, .other: return "Geometry"
        }
    }
    /// A selection a focus change makes, not the user: the whole draft selected (a Mac field becoming first responder).
    /// ponytail: a user's Select All within the retry's 80 ms counts as focus too.
    public static func coversDraft(_ range: Range<String.Index>, in draft: String) -> Bool {
        !range.isEmpty && range.lowerBound == draft.startIndex && range.upperBound == draft.endIndex
    }
    /// A whole predicate (`IsTrack`, `InNet('GND')` with a chosen name) or an unfinished one, with how far before its end the
    /// caret goes: a call with one empty slot per catalogue argument (one for a variadic keyword), the caret in the first
    /// (`InNet(|)`, `StrToNumber(|, )`); a value is a parenthesized comparison awaiting its operand (`(Width = |)`,
    /// `(StrToNumber(|) =)`): a Length, Number or Text never becomes a Boolean condition by itself.
    /// The slots carry no invented argument semantics; the details give the signature.
    public static func snippet(_ k: PcbQuery.Keyword, argument: String) throws(PcbConstraintsModel.Refusal) -> (text: String, back: Int) {
        let value = k.returns.caseInsensitiveCompare("Boolean") != .orderedSame
        if k.arguments.isEmpty { return value ? ("(\(k.name) = )", 1) : (k.name, 0) }
        if !argument.isEmpty, !value { return (try RuleQueryText.call(k.name, [argument]), 0) }
        let slots = Array(repeating: "", count: k.variadic ? 1 : k.arguments.count).joined(separator: ", ")
        let call = "\(k.name)(\(slots))", back = slots.utf16.count + 1
        return value ? ("(\(call) = )", back + 4) : (call, back)
    }
}
