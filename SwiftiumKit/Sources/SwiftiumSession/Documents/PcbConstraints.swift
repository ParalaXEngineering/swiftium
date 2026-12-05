import Foundation
import SwiftiumModel
import AltiumFormats

/// Read-only direct-scope lookup. This is a saved-values view, not Altium's query evaluator or a DRC calculation.
public struct PcbConstraintView: Sendable, Codable, Equatable {
    public enum Domain: String, Sendable, Codable, CaseIterable {
        case physical = "Physique", electrical = "Électrique", highSpeed = "Haute vitesse", manufacturing = "Fabrication"
    }
    public struct Column: Sendable, Codable, Equatable, Identifiable {
        public var domain: Domain
        public var kind: String
        public var labels: [String]
        public var id: String { domain.rawValue + ":" + kind }
    }
    public enum RowKind: String, Sendable, Codable { case `default`, netClass, differentialPair, net }
    public struct RowReference: Sendable, Codable, Equatable {
        public var id: String, name: String
        public var kind: RowKind
    }
    public enum Source: Sendable, Codable, Equatable {
        case definedHere
        case inherited(from: RowReference)
        case overrides
    }
    public struct Cell: Sendable, Codable, Equatable {
        public var ruleIndex: Int, ruleName: String
        /// Only decoded values; missing labels are absent and display as an em dash.
        public var values: [PcbRules.Property]
        public var source: Source
        /// On a class row: how many different values its member nets have, when more than one (the cell then shows the most
        /// common, so a USB class shows its pairs' width, not the Default its ID net keeps).
        public var mixed: Int? = nil
        public func value(_ label: String) -> String { values.first { $0.key == label }?.value ?? "—" }
    }
    public struct Row: Sendable, Codable, Equatable, Identifiable {
        public var id: String, name: String
        public var kind: RowKind
        public var alsoIn: [String]
        public var cells: [String: Cell]
        /// A class row's display where its member nets differ from it or among themselves: the most common member cell, with
        /// `mixed` set when they have several values (a USB class shows its pairs' width, not the Default its ID net keeps).
        /// `cells` keeps the rule that applies to the class itself.
        public var members: [String: Cell]? = nil
        public var children: [Row]
        public var reference: RowReference { .init(id: id, name: name, kind: kind) }
    }
    public struct Scope: Sendable, Codable, Equatable {
        public enum Kind: String, Sendable, Codable {
            case all = "All", net = "Net", netClass = "Net class", differentialPair = "Differential pair"
            case differentialPairClass = "Differential pair class", other = "Other scope"
        }
        public var kind: Kind
        public var name: String?
        public var text: String

        public init(_ text: String) {
            self.text = text; kind = .other
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased() == "all" { kind = .all; return }
            for (function, scope) in [("InNet", Kind.net), ("InNetClass", .netClass),
                                      ("InDifferentialPair", .differentialPair), ("InDifferentialPairClass", .differentialPairClass)] {
                guard trimmed.lowercased().hasPrefix(function.lowercased() + "("), trimmed.hasSuffix(")") else { continue }
                let argument = trimmed.dropFirst(function.count + 1).dropLast()
                guard let quote = argument.first, quote == "'" || quote == "\"", argument.count >= 2,
                      argument.last == quote else { return }
                let name = String(argument.dropFirst().dropLast())
                guard !name.isEmpty, !name.contains(quote) else { return }
                self.kind = scope; self.name = name; return
            }
        }
    }
    public struct RuleEntry: Sendable, Codable, Equatable, Identifiable {
        public var rule: PcbRules.Rule
        public var appliesTo: [Scope]
        public var definedIn: String
        public var maskedFor: [RowReference]
        public var objectCount: Int?
        public var id: Int { rule.index }
    }
    public struct RuleGroup: Sendable, Codable, Equatable {
        public var category: PcbRules.Category
        public var kind: String
        public var domains: [Domain]
        public var rules: [RuleEntry]
    }
    public struct Coverage: Sendable, Codable, Equatable {
        public enum Value: Sendable, Codable, Equatable { case rule(String), inheritedDefault }
        public var row: RowReference
        public var kind: String
        public var ruleName: String?
        public var value: Value?
    }
    public struct Clearance: Sendable, Codable, Equatable {
        public var classA: RowReference, classB: RowReference
        public var gap: String?
        public var ruleName: String?
        public var inherited: Bool
    }

    public var columns: [Column]
    public var rows: [Row]
    public var byRule: [RuleGroup]
    public var coverage: [Coverage]
    /// Both orientations are present; the default-kind row represents All nets.
    public var clearanceMatrix: [Clearance]
    public var otherScopes: [RuleEntry]
    public var issues: [String]

    public init(rules: PcbRules, classes: PcbClasses, stack: PcbLayerStack, nets: [String]) {
        columns = Self.columns
        let userClasses = classes.netClasses.filter { !$0.builtIn }
        let sortedRules = rules.rules.sorted { Self.rank($0) < Self.rank($1) }
        let scopes = sortedRules.map { (Scope($0.scope1), Scope($0.scope2)) }
        func same(_ a: String, _ b: String) -> Bool { a.lowercased() == b.lowercased() }
        func contains(_ names: [String], _ name: String) -> Bool { names.contains { same($0, name) } }
        func unique(_ names: [String]) -> [String] {
            var seen: Set<String> = []
            return names.filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        }
        let allNets = unique(nets + classes.netClasses.flatMap(\.members)
            + classes.differentialPairs.flatMap { [$0.positiveNet, $0.negativeNet] })
        let canonicalNames = Dictionary(uniqueKeysWithValues: allNets.map { ($0.lowercased(), $0) })
        var membershipsByNet: [String: [String]] = [:]
        let classMemberSets = userClasses.map { Set($0.members.map { $0.lowercased() }) }
        for (index, c) in userClasses.enumerated() {
            for member in classMemberSets[index] { membershipsByNet[member, default: []].append(c.name) }
        }
        let classNames = Set(userClasses.map { $0.name.lowercased() })
        let pairHolderNames = classes.differentialPairs.map { pair in
            Set(userClasses.indices.filter { classMemberSets[$0].contains(pair.positiveNet.lowercased()) && classMemberSets[$0].contains(pair.negativeNet.lowercased()) }
                .map { userClasses[$0].name.lowercased() })
        }
        var firstClassMembers: [String: [String]] = [:]
        for c in classes.netClasses where firstClassMembers[c.name.lowercased()] == nil { firstClassMembers[c.name.lowercased()] = c.members }
        var firstUserClassMembers: [String: [String]] = [:]
        for c in userClasses where firstUserClassMembers[c.name.lowercased()] == nil { firstUserClassMembers[c.name.lowercased()] = c.members }
        func canonical(_ name: String) -> String { canonicalNames[name.lowercased()] ?? name }
        func memberships(_ name: String) -> [String] { membershipsByNet[name.lowercased()] ?? [] }
        func netRow(_ name: String, id: String, inClass: String?) -> Row {
            .init(id: id, name: canonical(name), kind: .net, alsoIn: memberships(name).filter { !same($0, inClass ?? "") }, cells: [:], children: [])
        }
        func pairRows(inClass: PcbClasses.Class?, parent: String) -> [Row] {
            classes.differentialPairs.enumerated().compactMap { index, pair in
                let holders = pairHolderNames[index]
                guard inClass.map({ holders.contains($0.name.lowercased()) }) ?? holders.isEmpty else { return nil }
                let id = parent + "/pair:\(index)"
                return Row(id: id, name: pair.name, kind: .differentialPair, alsoIn: [], cells: [:], children: [
                    netRow(pair.positiveNet, id: id + "/positive", inClass: inClass?.name),
                    netRow(pair.negativeNet, id: id + "/negative", inClass: inClass?.name)])
            }
        }
        var root = Row(id: "default", name: "Default", kind: .default, alsoIn: [], cells: [:], children: [])
        for (index, c) in userClasses.enumerated() {
            let id = "class:\(index)", pairs = pairRows(inClass: c, parent: id)
            let paired = Set(pairs.flatMap { $0.children.map { $0.name.lowercased() } })
            let members = unique(c.members).filter { !paired.contains($0.lowercased()) }
            root.children.append(Row(id: id, name: c.name, kind: .netClass, alsoIn: [], cells: [:], children: pairs
                + members.enumerated().map { netRow($0.element, id: id + "/net:\($0.offset)", inClass: c.name) }))
        }
        let defaultPairs = pairRows(inClass: nil, parent: root.id)
        root.children += defaultPairs
        let paired = Set(defaultPairs.flatMap { $0.children.map { $0.name.lowercased() } })
        let displayedKinds = Set(Self.columns.map(\.kind)).subtracting(["Clearance"])
        let namedNetRules = Set(sortedRules.indices.compactMap { i -> String? in
            sortedRules[i].enabled && displayedKinds.contains(sortedRules[i].kind) && scopes[i].0.kind == .net && scopes[i].1.kind == .all
                ? scopes[i].0.name?.lowercased() : nil
        })
        for (index, name) in allNets.enumerated() where memberships(name).isEmpty && !paired.contains(name.lowercased()) {
            // Only nets with their own displayed rule need a row outside a saved class/pair.
            if namedNetRules.contains(name.lowercased()) { root.children.append(netRow(name, id: "default/net:\(index)", inClass: nil)) }
        }
        func matches(_ scope: Scope, _ row: Row) -> Bool {
            switch scope.kind {
            case .all: row.kind == .default
            case .net: row.kind == .net && same(scope.name ?? "", row.name)
            case .netClass: row.kind == .netClass && same(scope.name ?? "", row.name)
            case .differentialPair: row.kind == .differentialPair && same(scope.name ?? "", row.name)
            case .differentialPairClass:
                row.kind == .differentialPair && classes.differentialPairClasses.contains {
                    same($0.name, scope.name ?? "") && contains($0.members, row.name)
                }
            case .other: false
            }
        }
        // Clearance's two scopes describe a matrix cell, never a unary scope or a query-language expression.
        func matrixScope(_ scope: Scope) -> Bool {
            scope.kind == .all || (scope.kind == .netClass && classNames.contains((scope.name ?? "").lowercased()))
        }
        func attached(_ i: Int, _ row: Row) -> Bool {
            let (a, b) = scopes[i]
            if sortedRules[i].kind == "Clearance" {
                guard matrixScope(a), matrixScope(b) else { return false }
                if a.kind == .all && b.kind == .all { return row.kind == .default }
                if b.kind == .all { return matches(a, row) }
                if a.kind == .all { return matches(b, row) }
                return false
            }
            return b.kind == .all && matches(a, row)
        }
        func values(_ rule: PcbRules.Rule, _ column: Column) -> [PcbRules.Property] {
            if column.kind == "ImpedanceProfile" {
                guard let name = Self.profileName(rule, stack: stack) else { return [] }
                return [.init(key: "Name", value: name)]
            }
            if column.kind == "RoutingLayers" {
                // Keep saved routing-layer text verbatim; no layer eligibility or boolean evaluation.
                let keys = ["TOP LAYER", "BOTTOM LAYER"] + (1...30).map { "MID LAYER \($0)" }
                let raw = rule.raw.filter { keys.contains($0.key.uppercased()) || keys.map { $0 + "_V5" }.contains($0.key.uppercased()) }
                return rule.constraints + (raw.isEmpty ? [] : [.init(key: "Layers", value: raw.map { "\($0.key)=\($0.value)" }.joined(separator: ", "))])
            }
            return rule.constraints.filter { column.labels.contains($0.key) }
        }
        func candidate(_ i: Int, _ column: Column) -> Bool {
            let rule = sortedRules[i]
            return rule.enabled && (column.kind == rule.kind || (column.kind == "ImpedanceProfile"
                && rule.kind == (column.domain == .physical ? "Width" : "DiffPairsRouting")))
        }
        var directWinners: [String: [String: Int]] = [:]
        func indexWinners(_ row: Row) {
            var winners: [String: Int] = [:]
            for i in sortedRules.indices where sortedRules[i].enabled && winners[sortedRules[i].kind] == nil && attached(i, row) { winners[sortedRules[i].kind] = i }
            directWinners[row.id] = winners
            row.children.forEach(indexWinners)
        }
        indexWinners(root)
        var valuesByRule: [Int: [String: [PcbRules.Property]]] = [:]
        for i in sortedRules.indices {
            for column in Self.columns where candidate(i, column) { valuesByRule[i, default: [:]][column.id] = values(sortedRules[i], column) }
        }
        func populate(_ row: Row, parent: Row?) -> Row {
            var row = row
            for column in Self.columns {
                let kind = column.kind == "ImpedanceProfile" ? (column.domain == .physical ? "Width" : "DiffPairsRouting") : column.kind
                let own = column.kind == "ImpedanceProfile"
                    ? [directWinners[row.id]?[kind], directWinners[row.id]?[column.kind]].compactMap { $0 }.min()
                    : directWinners[row.id]?[kind]
                if let i = own {
                    let rule = sortedRules[i]
                    if column.kind == "ImpedanceProfile",
                       rule.impedanceProfileDriven != true || rule.impedanceProfileID?.isEmpty != false { continue }
                    row.cells[column.id] = Cell(ruleIndex: rule.index, ruleName: rule.name, values: valuesByRule[i]?[column.id] ?? [],
                                               source: parent?.cells[column.id] == nil ? .definedHere : .overrides)
                } else if var cell = parent?.cells[column.id], let parent {
                    cell.source = .inherited(from: parent.reference); row.cells[column.id] = cell
                }
            }
            row.children = row.children.map { populate($0, parent: row) }
            return row
        }
        root = populate(root, parent: nil)
        func leaves(_ row: Row) -> [Row] { row.children.isEmpty ? [row] : row.children.flatMap(leaves) }
        for (i, row) in root.children.enumerated() where row.kind == .netClass && !row.children.isEmpty {
            let nets = leaves(row)
            for column in Self.columns {
                // Members without a value count as one more value; a tie keeps the class's own.
                func key(_ cell: Cell?) -> String { cell.map { "\($0.ruleIndex)|" + $0.values.map { $0.key + "=" + $0.value }.joined(separator: "|") } ?? "" }
                var counts: [String: Int] = [:]
                for net in nets { counts[key(net.cells[column.id]), default: 0] += 1 }
                let own = row.cells[column.id], ownKey = key(own)
                guard let best = counts.values.max() else { continue }
                let top = counts[ownKey] == best ? ownKey : counts.filter { $0.value == best }.keys.sorted()[0]
                if counts.count == 1 && top == ownKey { continue }
                var shown = top == ownKey ? own : nets.lazy.compactMap { $0.cells[column.id] }.first { key($0) == top }
                if top != ownKey { shown?.source = .overrides }
                shown?.mixed = counts.count > 1 ? counts.count : nil
                if let shown { root.children[i].members = (root.children[i].members ?? [:]).merging([column.id: shown]) { $1 } }
            }
        }
        rows = [root]
        func flatten(_ row: Row) -> [Row] { [row] + row.children.flatMap(flatten) }
        let flat = flatten(root)
        let matrixRows = flat.filter { $0.kind == .default || $0.kind == .netClass }.map(\.reference)
        func matchesClass(_ scope: Scope, _ row: RowReference) -> Bool {
            scope.kind == .all || (scope.kind == .netClass && row.kind == .netClass && same(scope.name ?? "", row.name))
        }
        func matrixMatches(_ i: Int, _ a: RowReference, _ b: RowReference) -> Bool {
            let (first, second) = scopes[i]
            return sortedRules[i].enabled && sortedRules[i].kind == "Clearance" && matrixScope(first) && matrixScope(second)
                && ((matchesClass(first, a) && matchesClass(second, b)) || (matchesClass(first, b) && matchesClass(second, a)))
        }
        let defaultClearance = sortedRules.indices.first { sortedRules[$0].enabled && sortedRules[$0].kind == "Clearance" && scopes[$0].0.kind == .all && scopes[$0].1.kind == .all }
        let matrixCandidates = sortedRules.indices.filter {
            sortedRules[$0].enabled && sortedRules[$0].kind == "Clearance" && matrixScope(scopes[$0].0) && matrixScope(scopes[$0].1)
                && !(scopes[$0].0.kind == .all && scopes[$0].1.kind == .all)
        }
        func matrixWinner(_ a: RowReference, _ b: RowReference) -> Int? { matrixCandidates.first { matrixMatches($0, a, b) } ?? defaultClearance }
        let matrixCells = matrixRows.flatMap { a in matrixRows.map { b in (a: a, b: b, winner: matrixWinner(a, b)) } }
        clearanceMatrix = matrixCells.map { cell in
            let rule = cell.winner.map { sortedRules[$0] }
            return Clearance(classA: cell.a, classB: cell.b, gap: rule?.constraints.first { $0.key == "Gap" }?.value,
                             ruleName: rule?.name, inherited: cell.winner == defaultClearance)
        }
        func members(_ scope: Scope) -> [String]? {
            switch scope.kind {
            case .net: return canonicalNames[(scope.name ?? "").lowercased()].map { [$0] } ?? []
            case .netClass: return firstClassMembers[(scope.name ?? "").lowercased()].map(unique)
            case .differentialPair: return classes.differentialPairs.first { same($0.name, scope.name ?? "") }.map { unique([$0.positiveNet, $0.negativeNet]) }
            case .differentialPairClass:
                guard let c = classes.differentialPairClasses.first(where: { same($0.name, scope.name ?? "") }) else { return nil }
                return unique(classes.differentialPairs.filter { contains(c.members, $0.name) }.flatMap { [$0.positiveNet, $0.negativeNet] })
            default: return nil
            }
        }
        var entries: [RuleEntry] = [], other: [RuleEntry] = []
        for i in sortedRules.indices {
            let rule = sortedRules[i], (a, b) = scopes[i]
            let binary = rule.kind == "Clearance"
            let attachedRows = flat.filter { attached(i, $0) }
            let inMatrix = binary && matrixScope(a) && matrixScope(b)
            let isOther = attachedRows.isEmpty && !inMatrix
            let namedMembers = members(binary && a.kind == .all ? b : a)
            let namedMemberSet = Set((namedMembers ?? []).map { $0.lowercased() })
            let maskedMatrixRows = inMatrix && rule.enabled ? Set(matrixCells.filter { cell in
                guard matrixMatches(i, cell.a, cell.b), let own = cell.winner else { return false }
                return (sortedRules[own].priority ?? Int.max) < (rule.priority ?? Int.max)
            }.flatMap { [$0.a.id, $0.b.id] }) : []
            let masked = rule.enabled && !isOther ? flat.filter { row in
                if binary { return maskedMatrixRows.contains(row.id) }
                guard let own = directWinners[row.id]?[rule.kind],
                      (sortedRules[own].priority ?? Int.max) < (rule.priority ?? Int.max) else { return false }
                if a.kind == .all { return true }
                if attached(i, row) { return true }
                if namedMembers != nil {
                    let rowMembers: [String]
                    switch row.kind {
                    case .net: rowMembers = [row.name]
                    case .differentialPair: rowMembers = row.children.map(\.name)
                    case .netClass: rowMembers = firstUserClassMembers[row.name.lowercased()] ?? []
                    case .default: return false
                    }
                    return !rowMembers.isEmpty && rowMembers.allSatisfy { namedMemberSet.contains($0.lowercased()) }
                }
                return false
            }.map(\.reference) : []
            let directive = rule.raw.contains { $0.key.uppercased() == "DEFINEDBYLOGICALDOCUMENT" && $0.value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == "TRUE" }
            let definedIn = rule.impedanceProfileDriven == true ? "Impedance profile \(Self.profileName(rule, stack: stack) ?? "—")"
                : directive ? "Schematic directive" : "Rule"
            let appliesTo = binary ? (inMatrix ? [a, b] : [Scope(rule.scope1 + " / " + rule.scope2)])
                : b.kind == .all ? [a] : [Scope(rule.scope1 + " / " + rule.scope2)]
            let entry = RuleEntry(rule: rule, appliesTo: appliesTo, definedIn: definedIn,
                                  maskedFor: masked, objectCount: appliesTo.contains { $0.kind == .other } ? nil : namedMembers?.count)
            entries.append(entry)
            if isOther { other.append(entry) }
        }
        byRule = PcbRules.Category.allCases.flatMap { category in
            unique(entries.filter { $0.rule.category == category }.map { $0.rule.kind }).sorted().map { kind in
                RuleGroup(category: category, kind: kind, domains: Domain.allCases.filter { domain in
                    Self.columns.contains { $0.domain == domain && $0.kind == kind }
                }, rules: entries.filter { $0.rule.kind == kind && $0.rule.category == category })
            }
        }
        let kinds = unique(Self.columns.map(\.kind).filter { $0 != "ImpedanceProfile" } + sortedRules.map(\.kind))
        var firstColumns: [String: Column] = [:]
        for column in Self.columns where firstColumns[column.kind] == nil { firstColumns[column.kind] = column }
        var defaultIndices: [String: Int] = [:]
        for kind in kinds {
            defaultIndices[kind] = firstColumns[kind].flatMap { root.cells[$0.id]?.ruleIndex }
                ?? (directWinners[root.id]?[kind]).map { sortedRules[$0].index }
        }
        func rowCoverage(_ row: Row, inherited: [String: PcbRules.Rule]) -> [Coverage] {
            guard row.kind != .net else { return [] }
            var winners = inherited
            for kind in kinds {
                if let own = directWinners[row.id]?[kind] {
                    winners[kind] = sortedRules[own]
                }
            }
            let own = kinds.map { kind in
                let cell = firstColumns[kind].flatMap { row.cells[$0.id] }
                let ruleName = cell?.ruleName ?? winners[kind]?.name
                let ruleIndex = cell?.ruleIndex ?? winners[kind]?.index
                let defaultIndex = defaultIndices[kind]
                let inheritedDefault = row.kind != .default && ruleIndex != nil && ruleIndex == defaultIndex
                return Coverage(row: row.reference, kind: kind, ruleName: ruleName,
                                value: inheritedDefault ? .inheritedDefault : ruleName.map { .rule($0) })
            }
            return own + row.children.flatMap { rowCoverage($0, inherited: winners) }
        }
        coverage = rowCoverage(root, inherited: [:])
        otherScopes = other
        issues = rules.issues + classes.issues + stack.issues
    }

    /// Matching descendants retain their ancestors; a matching class/pair retains its whole subtree.
    public func rows(matching text: String, overriddenOnly: Bool = false) -> [Row] {
        guard !text.isEmpty || overriddenOnly else { return rows }
        func filter(_ row: Row, nameMatched: Bool) -> Row? {
            let nameMatched = nameMatched || text.isEmpty || row.name.localizedCaseInsensitiveContains(text)
            var copy = row
            copy.children = row.children.compactMap { filter($0, nameMatched: nameMatched) }
            let ownMatch = nameMatched && (!overriddenOnly || row.cells.values.contains { $0.source == .overrides })
            return ownMatch || !copy.children.isEmpty ? copy : nil
        }
        return rows.compactMap { filter($0, nameMatched: false) }
    }
    public var overriddenOnly: [Row] { rows(matching: "", overriddenOnly: true) }

    private static func rank(_ rule: PcbRules.Rule) -> (Int, Int) { (rule.priority ?? Int.max, rule.index) }
    private static func profileName(_ rule: PcbRules.Rule, stack: PcbLayerStack) -> String? {
        guard rule.impedanceProfileDriven == true else { return nil }
        func id(_ s: String) -> String { s.trimmingCharacters(in: CharacterSet(charactersIn: "{} ")).lowercased() }
        let profile = stack.impedanceProfiles.first { p in p.id.flatMap { a in rule.impedanceProfileID.map { id(a) == id($0) } } == true }
        return [profile?.name, profile?.displayName, rule.impedanceProfileDisplayName].compactMap { $0 }.first { !$0.isEmpty }
    }
    private static let columns: [Column] = [
        .init(domain: .physical, kind: "Width", labels: ["Min", "Preferred", "Max"]),
        .init(domain: .physical, kind: "Clearance", labels: ["Gap"]),
        .init(domain: .physical, kind: "ImpedanceProfile", labels: ["Name"]),
        .init(domain: .physical, kind: "RoutingVias", labels: ["Min diameter", "Diameter", "Max diameter", "Min hole", "Hole", "Max hole"]),
        .init(domain: .physical, kind: "RoutingLayers", labels: ["Layers"]),
        .init(domain: .electrical, kind: "Clearance", labels: ["Gap"]),
        .init(domain: .electrical, kind: "ShortCircuit", labels: ["Allowed"]),
        .init(domain: .electrical, kind: "UnRoutedNet", labels: ["Check bad connections"]),
        .init(domain: .highSpeed, kind: "Length", labels: ["Min", "Max"]),
        .init(domain: .highSpeed, kind: "MatchedLengths", labels: ["Tolerance"]),
        .init(domain: .highSpeed, kind: "ImpedanceProfile", labels: ["Name"]),
        .init(domain: .highSpeed, kind: "DiffPairsRouting", labels: ["Min gap", "Preferred gap", "Max gap", "Max uncoupled"]),
        .init(domain: .manufacturing, kind: "HoleSize", labels: ["Absolute", "Min", "Max", "Min %", "Max %"]),
        .init(domain: .manufacturing, kind: "MinimumAnnularRing", labels: ["Minimum ring"]),
        .init(domain: .manufacturing, kind: "SolderMaskExpansion", labels: ["Expansion"]),
        .init(domain: .manufacturing, kind: "PasteMaskExpansion", labels: ["Expansion"]),
        .init(domain: .manufacturing, kind: "SilkscreenOverComponentPads", labels: ["Gap", "To exposed copper"]),
        .init(domain: .manufacturing, kind: "SilkToSolderMaskClearance", labels: ["Gap", "To exposed copper"]),
        .init(domain: .manufacturing, kind: "SilkToSilkClearance", labels: ["Gap"]),
    ]
}

extension DocumentSession where Document == PcbDocument {
    public func constraints() async throws -> PcbConstraintView {
        let board = current.document.board
        return try await cancellableDetached {
            PcbConstraintView(rules: board.rules, classes: board.classes, stack: board.layerStack, nets: board.nets.ids.compactMap { board.nets[$0]?.name })
        }
    }
}

extension ProjectSession {
    public func constraints(at pcbPath: String) async throws -> PcbConstraintView { try await pcb(at: pcbPath).constraints() }
}
