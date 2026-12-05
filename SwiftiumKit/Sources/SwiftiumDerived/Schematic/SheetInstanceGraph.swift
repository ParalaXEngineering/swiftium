import Foundation
import SwiftiumModel

/// A project's sheet hierarchy, elaborated once from its sheets' symbols (wiki Editor-roadmap 1): every sheet instance
/// a sheet symbol places, with its parent, unique-ID path and channel copy number, the symbols that place each child and
/// the references to files the project lacks; a symbol named `Repeat(M,1,3)` places one copy per index (M1, M2, M3).
/// Navigation (`SchematicSheetNode.hierarchy`), variant targeting (`ProjectSession.schematicContext`) and compilation
/// (`CompiledProject`) read this one value.
public struct SheetInstanceGraph: Sendable {
    public struct Instance: Codable, Sendable {
        /// The sheet's file name, as the input named it.
        public var sheet: String
        public var parent: Int?
        /// The sheet symbol that placed it (name and unique ID); nil at the top.
        public var symbol, symbolUniqueID: String?
        public var symbolID: SchematicNodeID?
        /// Unique-ID path of the symbols above and including this one: every sheet symbol in a hierarchical design
        /// (Urukul), only channel symbols otherwise (OpenRex, flat: empty); the prefix of every component path below it.
        public var path: String
        /// 0-based copy number when the sheet is placed more than once.
        public var channel: Int?
        /// The copy number net names use, when it differs from `channel`.
        public var netChannel: Int?
        public var depth: Int
        /// The index of a `Repeat(name, first, last)` symbol's copy (its `$ChannelIndex`); nil for other symbols.
        public var repeatIndex: Int?
    }

    public private(set) var instances: [Instance] = []
    /// Each instance's sheet: an index into the input sheets.
    public private(set) var sheetOf: [Int] = []
    /// Per instance, each of its sheet's symbols to the instances it places (one, or a Repeat symbol's copies in order).
    private var placed: [Int: [SchematicNodeID: [Int]]] = [:]
    /// Instances whose symbols were not followed: a cycle back to an ancestor.
    public private(set) var cut = Set<Int>()
    /// Per input sheet, the file names its symbols give that no input sheet has (as written).
    public private(set) var missing: [[String]]
    /// Input sheets some other sheet's symbol places.
    public private(set) var referenced = Set<Int>()
    /// Component paths hold every sheet symbol (hierarchical net scope), else only channel symbols.
    public let hierarchical: Bool
    /// PrjPcb `ChannelDesignatorFormatString`.
    public let channelDesignatorFormat: String
    public private(set) var issues: [String] = []

    /// Roots are sheets no other sheet's symbol places, in input order; each symbol whose file name names an input sheet
    /// (by its last path component, case-insensitively) places one instance. Sheets only reachable through a cycle become
    /// extra roots; a cycle back to an ancestor is cut. Automatic scope is hierarchical when any symbol has entries.
    public init(sheets: [(name: String, symbols: [SchematicSheetSymbol])], options: CompiledProject.Options) {
        hierarchical = switch options.scope {
        case .hierarchical, .strictHierarchical: true
        case .automatic: sheets.contains { $0.symbols.contains { !$0.entries.isEmpty } }
        case .flat, .global: false
        }
        channelDesignatorFormat = options.channelDesignatorFormat
        var index: [String: Int] = [:]
        for (i, s) in sheets.enumerated() where index[Self.key(s.name)] == nil { index[Self.key(s.name)] = i }
        var children = Array(repeating: [(symbol: SchematicSheetSymbol, sheet: Int)](), count: sheets.count)
        missing = Array(repeating: [], count: sheets.count)
        for (i, s) in sheets.enumerated() {
            for symbol in s.symbols {
                guard let file = symbol.fileName, !file.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
                for file in file.split(separator: ";").map({ $0.trimmingCharacters(in: .whitespaces) }) where !file.isEmpty {
                    guard let child = index[Self.key(file)] else {
                        issues.append("\(s.name): sheet symbol \(symbol.name ?? "?") names missing \(file)")
                        missing[i].append(file.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last.map(String.init) ?? file)
                        continue
                    }
                    children[i].append((symbol, child))
                    if child != i { referenced.insert(child) }
                }
            }
        }
        var visited = Set<Int>()
        func place(_ sheet: Int, parent: Int?, symbol: SchematicSheetSymbol?, repeated: (name: String, index: Int)? = nil, ancestors: Set<Int>) {
            let i = instances.count
            visited.insert(sheet)
            instances.append(.init(sheet: sheets[sheet].name, parent: parent, symbol: repeated?.name ?? symbol?.name, symbolUniqueID: symbol?.uniqueID, symbolID: symbol?.id,
                                   path: "", channel: nil, depth: parent.map { instances[$0].depth + 1 } ?? 0, repeatIndex: repeated?.index))
            sheetOf.append(sheet)
            if let parent, let symbol { placed[parent, default: [:]][symbol.id, default: []].append(i) }
            guard !ancestors.contains(sheet) else { issues.append("\(sheets[sheet].name): hierarchy cycle cut"); cut.insert(i); return }
            for (s, child) in children[sheet] {
                if let r = s.name.flatMap(Self.repeated) {
                    for index in r.first...r.last { place(child, parent: i, symbol: s, repeated: (r.prefix + String(index), index), ancestors: ancestors.union([sheet])) }
                } else {
                    if let name = s.name, Self.repeatedEntry(name) != nil { issues.append("\(sheets[sheet].name): unsupported Repeat range: \(name) (maximum 1000 copies)") }
                    place(child, parent: i, symbol: s, ancestors: ancestors.union([sheet]))
                }
            }
        }
        for i in sheets.indices where !referenced.contains(i) { place(i, parent: nil, symbol: nil, ancestors: []) }
        for i in sheets.indices where !visited.contains(i) { place(i, parent: nil, symbol: nil, ancestors: []) }
        // Copies of a sheet placed more than once are channels, numbered in placement order.
        var copies: [Int: Int] = [:], seen: [Int: Int] = [:]
        for s in sheetOf { copies[s, default: 0] += 1 }
        for i in instances.indices {
            guard let parent = instances[i].parent else { continue }
            let s = sheetOf[i]
            if copies[s]! > 1 { instances[i].channel = seen[s, default: 0]; seen[s, default: 0] += 1 }
            // A Repeat copy's symbol ID carries its index (PCB `\CCIDCPXA\1TYYDXUQX\PART`, ODrive Inverter).
            instances[i].path = instances[parent].path
                + (hierarchical || copies[s]! > 1 ? "\\" + (instances[i].repeatIndex.map(String.init) ?? "") + (instances[i].symbolUniqueID ?? "").uppercased() : "")
        }
        // Net names letter the copies of a sheet (numbered across all parents, as above) in the natural order of their symbol
        // names from the root down; designators keep placement order. Repeat copies keep their index order. Assumed from one
        // board's PCB nets (copies placed out of name order).
        func chain(_ i: Int) -> [String] { (instances[i].parent.map(chain) ?? []) + [instances[i].symbol ?? ""] }
        func before(_ a: [String], _ b: [String]) -> Bool {
            for (x, y) in zip(a, b) where x != y { return CompiledProject.natural(x, y) || (!CompiledProject.natural(y, x) && x < y) }
            return a.count < b.count
        }
        for group in Dictionary(grouping: instances.indices.filter { instances[$0].channel != nil }, by: { sheetOf[$0] }).values {
            let peers = group.filter { instances[$0].repeatIndex == nil }
            let chains = Dictionary(uniqueKeysWithValues: peers.map { ($0, chain($0)) })
            let named = peers.sorted { a, b in before(chains[a]!, chains[b]!) || (!before(chains[b]!, chains[a]!) && a < b) }
            for (slot, i) in zip(peers, named) where slot != i { instances[i].netChannel = instances[slot].channel }
        }
    }

    /// The instance a sheet symbol of an instance places (a Repeat symbol: its first copy); nil when its file is missing or
    /// the instance was cut.
    public func child(of instance: Int, symbol: SchematicNodeID) -> Int? { placed[instance]?[symbol]?.first }

    /// Every instance a sheet symbol of an instance places: one, or a Repeat symbol's copies in index order.
    public func copies(of instance: Int, symbol: SchematicNodeID) -> [Int] { placed[instance]?[symbol] ?? [] }

    /// The instances placed by an instance's symbols, in placement order.
    public func children(of instance: Int) -> [Int] { (placed[instance] ?? [:]).values.flatMap { $0 }.sorted() }

    /// The nearest instance at or above `instance` that is a channel copy.
    public func channelCopy(around instance: Int) -> Int? {
        var i: Int? = instance
        while let j = i, instances[j].channel == nil { i = instances[j].parent }
        return i
    }

    /// A part's physical designator on an instance: its sheet designator, or on a channel copy the channel designator format.
    public func designator(_ reference: String, on instance: Int) -> String {
        guard let channel = instances[instance].channel else { return reference }
        return Self.channelDesignator(reference, format: channelDesignatorFormat, channel: channel, index: instances[instance].repeatIndex,
                                      room: instances[instance].symbol ?? "")
    }

    /// A net name given inside a channel copy (at or below it) with the channel designator suffix, before a `_N`/`_P`
    /// differential tail (Urukul: label DDS_CLK_N in channel B names DDS_CLKB_N); nil outside channels.
    /// ponytail: the designator format is reused for net names; only `$Component$ChannelAlpha` is checked (Urukul).
    public func channelName(_ name: String, on instance: Int) -> String? {
        guard let j = channelCopy(around: instance), let channel = instances[j].channel else { return nil }
        let tail = ["_N", "_P"].contains(name.suffix(2).uppercased()) ? String(name.suffix(2)) : ""
        return Self.channelDesignator(String(name.dropLast(tail.count)), format: channelDesignatorFormat, channel: instances[j].netChannel ?? channel,
                                      index: instances[j].repeatIndex, room: instances[j].symbol ?? "") + tail
    }

    /// A part's designator as automatic net names write it: `designator(_:on:)` with the net-name copy number; nil when equal.
    func netDesignator(_ reference: String, on instance: Int) -> String? {
        guard let channel = instances[instance].netChannel else { return nil }
        return Self.channelDesignator(reference, format: channelDesignatorFormat, channel: channel, index: instances[instance].repeatIndex,
                                      room: instances[instance].symbol ?? "")
    }

    /// The sheet file names (lower-cased) of the instances whose unique-ID path is `path` (`\SYMBOL\SYMBOL`), as variant
    /// paths name a component's instance (`path` + `\PART`).
    public func sheets(atPath path: String) -> Set<String> {
        Set(instances.filter { $0.path.caseInsensitiveCompare(path) == .orderedSame }.map { $0.sheet.lowercased() })
    }

    /// A sheet symbol's file name as an input sheet's key: its last path component, trimmed, lower-cased.
    static func key(_ name: String) -> String {
        (name.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last.map(String.init) ?? name).trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// A channel's physical name from PrjPcb `ChannelDesignatorFormatString`: `$Component`, `$ComponentPrefix` and
    /// `$ComponentIndex` (R12: R, 12), `$ChannelAlpha`, `$ChannelIndex` (the Repeat index, else the 1-based copy number),
    /// `$ChannelPrefix` (a Repeat symbol's name, else the symbol name), `$RoomName` (the sheet symbol name); other tokens
    /// stay literal (gui-handoff lists them). ODrive Inverter `$ChannelIndex$Component`: C4 in Repeat copy 2 is 2C4.
    static func channelDesignator(_ component: String, format: String, channel: Int, index: Int? = nil, room: String) -> String {
        let digits = component.reversed().prefix { $0.isASCII && $0.isNumber }.count
        let prefix = index.map { String(room.dropLast(String($0).count)) } ?? room
        return format.replacingOccurrences(of: "$ComponentPrefix", with: String(component.dropLast(digits)))
            .replacingOccurrences(of: "$ComponentIndex", with: String(component.suffix(digits)))
            .replacingOccurrences(of: "$Component", with: component).replacingOccurrences(of: "$ChannelAlpha", with: CompiledProject.alpha(channel))
            .replacingOccurrences(of: "$ChannelIndex", with: String(index ?? channel + 1)).replacingOccurrences(of: "$ChannelPrefix", with: prefix)
            .replacingOccurrences(of: "$RoomName", with: room)
    }

    /// `Repeat(name, first, last)` (a sheet symbol placing one copy per index, Altium multi-channel): name and range; nil
    /// otherwise or for a range over 1000 copies.
    static func repeated(_ text: String) -> (prefix: String, first: Int, last: Int)? {
        guard let inner = repeatedEntry(text) else { return nil }
        let parts = inner.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 3, !parts[0].isEmpty, let a = Int(parts[1]), let b = Int(parts[2]), a <= b else { return nil }
        let (distance, overflow) = b.subtractingReportingOverflow(a)
        guard !overflow, distance < 1000 else { return nil }
        return (parts[0], a, b)
    }

    /// `Repeat(X)` (a sheet entry of a Repeat symbol whose copies each join their own bus member): its argument, trimmed.
    static func repeatedEntry(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard t.count > 8, t.prefix(7).caseInsensitiveCompare("Repeat(") == .orderedSame, t.last == ")" else { return nil }
        let inner = t.dropFirst(7).dropLast().trimmingCharacters(in: .whitespaces)
        return inner.isEmpty ? nil : inner
    }
}
