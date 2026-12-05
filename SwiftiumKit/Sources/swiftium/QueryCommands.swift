import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession

/// `rules query parse EXPR [--json]`: tokens, tree, diagnostics and top-level terms of a rule-scope query;
/// `rules query keywords [--group G] [--json]`: keyword catalogue, optionally one Editor group;
/// `rules query eval FILE EXPR|--rule NAME [--json]`: match status and counts on a PcbDoc (a rule: both scopes).
func ruleQuery(_ arguments: ArraySlice<String>) async throws {
    let usage = "Use rules query parse EXPR [--json] | rules query keywords [--group G] [--json] | rules query eval FILE EXPR|--rule NAME [--json]"
    var rest = Array(arguments.dropFirst()), positional: [String] = [], json = false, group: String?, rule: String?
    while !rest.isEmpty {
        let argument = rest.removeFirst()
        if argument == "--json" { json = true } else if argument == "--group", group == nil, !rest.isEmpty { group = rest.removeFirst() }
        else if argument == "--rule", rule == nil, !rest.isEmpty { rule = rest.removeFirst() } else { positional.append(argument) }
    }
    guard rule == nil || arguments.first == "eval" else { throw CommandError.invalidArgument(usage) }
    switch arguments.first {
    case "eval" where group == nil && positional.count == (rule == nil ? 2 : 1):
        return try await ruleQueryEval(file: URL(filePath: positional[0]), expression: rule == nil ? positional[1] : nil, rule: rule, json: json)
    case "parse" where positional.count == 1 && group == nil:
        let query = PcbQuery.parse(positional[0]), terms = query.terms()
        if json {
            struct Output: Encodable {
                var text: String, tokens: [PcbQuery.Token], tree: String?, root: PcbQuery.Node?
                var diagnostics: [PcbQuery.Diagnostic], terms: [PcbQuery.Term]
            }
            return print(try jsonLine(Output(text: query.text, tokens: query.tokens, tree: query.root?.description, root: query.root,
                                             diagnostics: query.diagnostics, terms: terms)))
        }
        print("tokens: " + query.tokens.map { "\($0.kind.rawValue):\($0.text)" }.joined(separator: " "))
        print("tree: " + (query.root?.description ?? "(none)"))
        print("terms: " + terms.map { "[\(query.text(in: $0.range))]" + ($0.joiner.map { " \($0.rawValue) " } ?? "") }.joined())
        for d in query.diagnostics { print([d.kind.rawValue, "\(d.range.lowerBound)..<\(d.range.upperBound)", d.message].joined(separator: "\t")) }
    case "keywords" where positional.isEmpty:
        var rows = PcbQuery.keywords
        if let group {
            guard let selected = PcbQuery.Keyword.Group.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(group) == .orderedSame }) else {
                throw CommandError.invalidArgument("Unknown group \(group); use one of " + PcbQuery.Keyword.Group.allCases.map(\.rawValue).joined(separator: ", "))
            }
            rows = rows.filter { $0.editorGroup == selected }
        }
        if json { return print(try jsonLine(rows)) }
        print("\(rows.count) keywords")
        for k in rows {
            print([k.name, k.editorGroup.rawValue, k.category, k.returns, k.evaluable.rawValue, k.aliases.joined(separator: ","), k.meaning].joined(separator: "\t"))
        }
    default: throw CommandError.invalidArgument(usage)
    }
}

/// One scope's evaluation as `rules query eval` prints it; `objects` lists the first 20 highlight ids.
private struct QueryEvaluation: Encodable {
    var scope: String, text: String, status: String
    var unsupported: [String]?, message: String?
    var nets: Int, primitives: Int, components: Int, highlighted: Int, unknown: Int
    var netNames: [String], objects: [String]

    init(scope: String, text: String, _ m: PcbQueryMatch) {
        self.scope = scope; self.text = text
        switch m.status {
        case .exact: status = "exact"
        case .partial(let names): status = "partial"; unsupported = names
        case .invalid(let reason): status = "invalid"; message = reason
        }
        nets = m.netNames.count; primitives = m.primitiveCount; components = m.componentCount; highlighted = m.objects.count; unknown = m.unknownCount
        netNames = Array(m.netNames.sorted().prefix(20))
        objects = Array(m.objects.map(\.description).sorted { $0.localizedStandardCompare($1) == .orderedAscending }.prefix(20))
    }
}

private func ruleQueryEval(file: URL, expression: String?, rule name: String?, json: Bool) async throws {
    let (session, _) = try await load(file)
    var scopes: [(String, String)] = expression.map { [("expression", $0)] } ?? []
    if let name {
        let rules = await session.current.document.board.rules.rules
        guard let rule = rules.first(where: { $0.name == name }) ?? rules.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw CommandError.invalidArgument("No rule named \(name)")
        }
        scopes = [("scope1", rule.scope1), ("scope2", rule.scope2)]
    }
    var rows: [QueryEvaluation] = []
    for (scope, text) in scopes { rows.append(QueryEvaluation(scope: scope, text: text, await session.queryMatches(text))) }
    if json { return print(try jsonLine(rows)) }
    for r in rows {
        let status = r.status + (r.unsupported.map { " (unknown: \($0.joined(separator: ", ")))" } ?? "") + (r.message.map { ": \($0)" } ?? "")
        let counts = r.status == "invalid" ? "" : "\t\(r.nets) nets · \(r.primitives) primitives · \(r.components) components · \(r.highlighted) highlighted · \(r.unknown) unknown"
        print([r.scope, r.text, status].joined(separator: "\t") + counts)
        if !r.objects.isEmpty { print("  " + r.objects.joined(separator: " ")) }
    }
}
