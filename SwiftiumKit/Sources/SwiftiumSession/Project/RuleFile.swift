import AltiumContainer
import AltiumFormats
import Foundation
import SwiftiumFileIO
import SwiftiumModel

/// An Export Rules / Import Rules `.RUL` file (plan start-page S5, decision D4: plain rules, no Design Rule Sets): read (bytes
/// kept, so an unmodified file writes back identical), exported from a board, or merged from several (`RuleMerge`).
public struct RuleFile: Sendable {
    let file: PcbRuleFile
    /// The file the rules were read from and its bytes; nil for exported and merged files.
    public let source: URL?
    let readBytes: Data?

    public var rules: PcbRules { file.rules }
    /// One record text per rule, as `PcbConstraintEdit.ruleImport` takes them.
    public var records: [Data] { file.records }
    public var data: Data { file.data }

    public init(data: Data) throws { self.init(try PcbRuleFile(data: data)) }

    init(_ file: PcbRuleFile, source: URL? = nil, readBytes: Data? = nil) { self.file = file; self.source = source; self.readBytes = readBytes }

    public static func read(_ url: URL) throws -> RuleFile {
        let bytes = try InterruptedSave.read(url, backups: SafeWrite.backupDirectory)
        return RuleFile(try PcbRuleFile(data: bytes), source: url, readBytes: bytes)
    }

    /// Every Rules6 record of a binary PcbDoc, rooms included; an ASCII PcbDoc or a board without Rules6 is refused.
    public static func export(fromPcbDoc url: URL) async throws -> RuleFile {
        let name = url.lastPathComponent, document: PcbDocument
        do { document = try await PcbDocument(contentsOf: url) } catch CFBError.notCFB {
            throw CommandError.refused(reason: "\(name) is not a binary PcbDoc (an ASCII PcbDoc); only binary boards' rules are exported")
        }
        guard document.source.stream("Rules6/Data") != nil else { throw CommandError.refused(reason: "\(name) has no binary Rules6 rules") }
        return RuleFile(try PcbRuleFile(document: document))
    }

    /// Writes `file` to `url` through a staged write. An existing file is replaced only when it is the one `file` was read from
    /// and still holds the bytes read; otherwise the destination must not exist.
    public static func write(_ file: RuleFile, to url: URL) async throws {
        guard url.pathExtension.lowercased() == "rul" else { throw CommandError.invalidArgument("Rule filename must end in .RUL") }
        let bytes = file.data
        let replacing = file.source.map { $0.standardizedFileURL.resolvingSymlinksInPath() == url.standardizedFileURL.resolvingSymlinksInPath() } ?? false
        let check: @Sendable () throws -> Void = {
            if replacing {
                guard try Data(contentsOf: url) == file.readBytes else { throw CommandError.refused(reason: "\(url.lastPathComponent) changed on disk; read it again") }
            } else if FileManager.default.fileExists(atPath: url.path) {
                throw CommandError.refused(reason: "\(url.lastPathComponent) already exists")
            }
        }
        try check()
        try await InterruptedSave.mapping {
            try await saveStaged(bytes, to: url, replacing: replacing, publication: { publish in try check(); try publish() }) { staged in
                guard try PcbRuleFile(data: staged).data == bytes else { throw CommandError.refused(reason: "Rule file verification failed") }
                try check()
            }
        }
    }
}

/// Rule files merged in list order, as the Rules page shows them: a row per rule of every source with its status, the merged
/// file of the used rules, and the classes their scopes name.
public struct RuleMerge: Sendable {
    public struct Source: Sendable {
        public var name: String, file: RuleFile, enabled: Bool
        public init(name: String, file: RuleFile, enabled: Bool = true) { self.name = name; self.file = file; self.enabled = enabled }
    }

    public enum Status: Sendable, Equatable, CustomStringConvertible {
        /// In the merged file with this priority among its kind.
        case used(priority: Int)
        /// An earlier rule of an enabled source (first wins by list order, then file order) has the same name, ignoring case.
        case overridden(source: String, rule: String)
        /// RoomDefinition rules are not merged.
        case skippedRoom
        case sourceDisabled

        public var description: String {
            switch self {
            case .used(let priority): "used, priority \(priority)"
            case .overridden(let source, let rule): "overridden by \(rule) (\(source))"
            case .skippedRoom: "skipped: rooms are board geometry"
            case .sourceDisabled: "source disabled"
            }
        }
    }

    public struct Row: Sendable {
        public var source: String, rule: PcbRules.Rule, status: Status
    }

    public struct ClassName: Sendable, Hashable, Codable {
        public enum Kind: String, Sendable, Codable { case net, differentialPair, component }
        public var kind: Kind, name: String
        public init(kind: Kind, name: String) { self.kind = kind; self.name = name }
    }

    public let rows: [Row]
    /// The used rules ordered by source, then each source's own priority, then file order; `PRIORITY` dense 1..n per kind in that order.
    public let merged: RuleFile
    /// The net, differential pair and component classes the used rules' scopes name, in first-use order, once ignoring case.
    public let requiredClasses: [ClassName]

    public init(_ sources: [Source]) throws {
        var rows: [Row] = [], winners: [String: (source: String, rule: String)] = [:]
        var used: [(row: Int, source: Int, rule: PcbRules.Rule, text: Data)] = []
        for (s, source) in sources.enumerated() {
            for rule in source.file.rules.rules {
                let status: Status
                if !source.enabled { status = .sourceDisabled }
                else if rule.kind.caseInsensitiveCompare("RoomDefinition") == .orderedSame { status = .skippedRoom }
                else if let winner = winners[rule.name.lowercased()] { status = .overridden(source: winner.source, rule: winner.rule) }
                else {
                    winners[rule.name.lowercased()] = (source.name, rule.name)
                    used.append((rows.count, s, rule, source.file.records[rule.index]))
                    status = .used(priority: 0)
                }
                rows.append(Row(source: source.name, rule: rule, status: status))
            }
        }
        // Records in (source, the source's priority (unreadable last), file order): a kind's records then run in merged priority.
        let order = used.indices.sorted { a, b in
            (used[a].source, used[a].rule.priority ?? .max, used[a].rule.index) < (used[b].source, used[b].rule.priority ?? .max, used[b].rule.index)
        }
        var priorities = [Int](repeating: 0, count: used.count), counts: [String: Int] = [:]
        for (slot, i) in order.enumerated() {
            let p = counts[used[i].rule.kind.lowercased(), default: 0] + 1
            counts[used[i].rule.kind.lowercased()] = p
            priorities[slot] = p; rows[used[i].row].status = .used(priority: p)
        }
        self.rows = rows
        merged = RuleFile(try PcbRuleFile(records: order.map { used[$0].text }).settingPriorities(priorities))
        requiredClasses = Self.classes(named: used.flatMap { [$0.rule.scope1, $0.rule.scope2] })
    }

    /// The classes `InNetClass`, `InDifferentialPairClass` and `InComponentClass` (and their aliases) name in `scopes`.
    static func classes(named scopes: [String]) -> [ClassName] {
        var found: [ClassName] = []
        func walk(_ node: PcbQuery.Node) {
            switch node.kind {
            case .call(let name, let arguments):
                let kind: ClassName.Kind? = switch PcbQuery.keyword(named: name)?.name.lowercased() {
                case "innetclass": .net
                case "indifferentialpairclass": .differentialPair
                case "incomponentclass": .component
                default: nil
                }
                for argument in arguments {
                    if let kind, case .string(let value) = argument.kind,
                       !found.contains(where: { $0.kind == kind && $0.name.caseInsensitiveCompare(value) == .orderedSame }) {
                        found.append(.init(kind: kind, name: value))
                    }
                    walk(argument)
                }
            case .unary(_, let operand), .group(let operand): walk(operand)
            case .binary(_, let lhs, let rhs), .comparison(_, let lhs, let rhs): walk(lhs); walk(rhs)
            case .between(let value, let low, let high): [value, low, high].forEach(walk)
            case .number, .string, .boolean, .identifier: break
            }
        }
        for scope in scopes { PcbQuery.parse(scope).root.map(walk) }
        return found
    }

    /// The required classes `board` has no class of, by name ignoring case.
    /// ponytail: a wildcard name (`*`, `?`) never counts as missing; match it like the query evaluator if that misleads.
    public func missingClasses(on board: Board) -> [ClassName] {
        let classes = board.classes
        return requiredClasses.filter { required in
            guard !required.name.contains(where: { $0 == "*" || $0 == "?" }) else { return false }
            let rows = switch required.kind {
            case .net: classes.netClasses
            case .differentialPair: classes.differentialPairClasses
            case .component: classes.componentClasses
            }
            return !rows.contains { $0.name.caseInsensitiveCompare(required.name) == .orderedSame }
        }
    }

    /// The one edit that imports the merged rules into `board`. Merge mode: the board's rules named like an imported one
    /// (ignoring case) are replaced, the others stay. `replace`: every board rule but its rooms is removed first.
    public func importEdit(onto board: Board, replace: Bool) -> PcbConstraintEdit {
        let names = Set(merged.rules.rules.map { $0.name.lowercased() })
        let removing = board.rules.rules.filter { rule in
            rule.kind.caseInsensitiveCompare("RoomDefinition") != .orderedSame && (replace || names.contains(rule.name.lowercased()))
        }
        return .ruleImport(records: merged.records, removing: removing.map(PcbConstraintEdit.RuleRef.init))
    }
}

extension EditingSession where Archive == PcbConstraintArchive {
    /// Imports `merge` into the current board as one transaction (`RuleMerge.importEdit`), undone as one step.
    public func importRules(_ merge: RuleMerge, replace: Bool) async throws {
        let current = await current
        _ = try await apply([PcbEdit.constraints([merge.importEdit(onto: current.document.board, replace: replace)])],
                            base: current.token, label: "Import Rules")
    }
}
