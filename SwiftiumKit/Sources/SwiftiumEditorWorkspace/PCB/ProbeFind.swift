import CoreGraphics
import Foundation
import Observation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession

/// The Find column's query and its matches per tile (Q9), restricted to the chosen sheet and PCB kinds.
@MainActor @Observable public final class ProbeFind {
    public static let sheetChoices: [(String, ProbeSearch.Kind)] = [("Text", .text), ("Designator", .designator), ("Comment", .comment), ("Parameter", .parameter),
                                                             ("Net Label", .netLabel), ("Port", .port), ("Power Port", .powerPort)]
    public static let pcbChoices: [(String, ProbeSearch.Kind)] = [("Designator", .designator), ("Pad", .pad), ("Net", .net)]
    public var text = ""
    public var sheetKinds = Set(sheetChoices.map { $0.1 })
    public var pcbKinds = Set(pcbChoices.map { $0.1 })
    public var matchCase = false
    public var wholeWord = false
    /// nil while there is no query (tiles undimmed); else each tile's matches.
    public private(set) var tiles: [String: [ProbeSearch.Match]]?
    /// Distinct matched objects (an object on several layer tiles counts once; a channel copy's object once per copy).
    public private(set) var total = 0
    /// Matches on no tile, per sheet instance or PCB layer (Return selects them too).
    public struct Other {
        public let name: String; public let instance: Int?; public let matches: [ProbeSearch.Match]
        public init(name: String, instance: Int?, matches: [ProbeSearch.Match]) { self.name = name; self.instance = instance; self.matches = matches }
    }
    public private(set) var others: [Other] = []
    /// What the shown matches answer: the query, both kind sets and the compile.
    public struct Key: Equatable { public let query: ProbeSearch.Query; public let sheetKinds, pcbKinds: Set<ProbeSearch.Kind>; public let compile: CompiledSnapshot.ID? }
    public private(set) var shown: Key?
    public func key(_ compile: CompiledSnapshot.ID?) -> Key { .init(query: query, sheetKinds: sheetKinds, pcbKinds: pcbKinds, compile: compile) }
    /// Elsewhere rows: channel copies share their sheet's name, one row per name.
    public var elsewhere: [(name: String, count: Int)] {
        others.reduce(into: []) { rows, other in
            if let i = rows.firstIndex(where: { $0.name == other.name }) { rows[i].count += other.matches.count } else { rows.append((other.name, other.matches.count)) }
        }
    }
    public var message: String?

    public var query: ProbeSearch.Query {
        .init(text: text, kinds: sheetKinds.union(pcbKinds), matchCase: matchCase, wholeWord: wholeWord)
    }

    /// The chosen kinds of a match's side: sheet matches keep the sheet kinds, PCB matches the PCB kinds (both have `designator`).
    private func chosen(_ match: ProbeSearch.Match) -> [ProbeSearch.Kind] {
        let kinds = match.object.schematic != nil ? sheetKinds : pcbKinds
        return match.kinds.filter(kinds.contains)
    }

    public func showWorkspaceTiles(_ tiles: [String: [ProbeSearch.Match]]) { self.tiles = tiles }

    public func show(_ result: ProbeSearch.Result?, tiles shown: [NetProbe.Tile], key: Key?) {
        message = nil
        self.shown = key
        guard let result else { tiles = nil; total = 0; others = []; return }
        struct Placed: Hashable { let place: String; let object: SceneIdentity }
        var placed = Set<Placed>(), found: [String: [ProbeSearch.Match]] = [:]
        for tile in result.tiles {
            let matches = tile.matches.filter { !chosen($0).isEmpty }
            found[tile.id] = matches
            let place = shown.first { $0.id == tile.id }?.kind == .sheet ? tile.id : ""
            for match in matches { placed.insert(.init(place: place, object: match.object)) }
        }
        others = result.elsewhere.compactMap { group in
            let matches = group.matches.filter { !chosen($0).isEmpty }
            for match in matches { placed.insert(.init(place: group.instance.map { "sheet:\($0)" } ?? "", object: match.object)) }
            return matches.isEmpty ? nil : Other(name: group.name, instance: group.instance, matches: matches)
        }
        tiles = found
        total = placed.count
    }

    /// "2 Designators · 1 Net Label": the tile's matches by chosen kind.
    public func summary(_ matches: [ProbeSearch.Match]) -> String {
        var counts: [ProbeSearch.Kind: Int] = [:]
        for match in matches { for kind in chosen(match) { counts[kind, default: 0] += 1 } }
        return ProbeSearch.Kind.allCases.compactMap { kind in
            counts[kind].map { Self.count($0, (Self.sheetChoices + Self.pcbChoices).first { $0.1 == kind }?.0 ?? kind.rawValue) }
        }.joined(separator: " · ")
    }
    /// "1 pin", "37 Nets": every noun here takes an s.
    public static func count(_ n: Int, _ noun: String) -> String { "\(n) \(noun)\(n == 1 ? "" : "s")" }
    public init() {}
}
