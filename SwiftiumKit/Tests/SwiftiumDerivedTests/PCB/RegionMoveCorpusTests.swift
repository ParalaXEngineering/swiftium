import AltiumContainer
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing

@testable import AltiumFormats
@testable import SwiftiumDerived

/// DF-1561: `pcb move` of a free region with holes or arc edges (`BoardDelta.moved`, applied: rings and shape twin carried exactly).
@Suite struct RegionMoveCorpusTests {
    /// Every free region of every corpus PcbDoc (no PXB board) with holes or a twin arc, moved by (10, -5) mil alone, saves through
    /// the preserving writer, passes `verifySaved` and reopens with every ring point and twin vertex shifted, those whose two saved
    /// outlines disagree (Urukul's, PROC181E1's) included. The record-level refusals stay: a union member
    /// (it moves with its union) and a region with a mask record. 2026-11-24: 17 save; 9 union members (Fastino 217, the only fractional ring, among them) and 11 mask records refused.
    @Test func corpusMovedHoledAndArcRegionsSave() async throws {
        guard ProcessInfo.processInfo.environment["SWIFTIUM_CORPUS"] != nil else { try Test.cancel("SWIFTIUM_CORPUS is not set") }
        let boards = Corpus.files().filter { $0.pathExtension.lowercased() == "pcbdoc" && !$0.path.contains("PXB") }.sorted { $0.path < $1.path }
        let (dx, dy): (Int64, Int64) = (100_000, -50_000)
        func shifted(_ ring: [ContourPoint]) -> [ContourPoint] { ring.map { p in var p = p; p.x.fixed += Int128(dx) << 64; p.y.fixed += Int128(dy) << 64; return p } }
        var saved: [String] = [], refused: [String: Int] = [:]
        for url in boards {
            guard let data = try? Data(contentsOf: url), (try? CompoundFile(data: data)) != nil, let opened = try? await PcbDocument(data: data) else { continue }
            let o = opened.board, name = url.lastPathComponent
            for id in o.regions.ids {
                let r = o.regions[id]!, twin = o.shapeTwin(of: id.slot)
                guard r.header.polygon == nil, r.header.component == nil, !r.contours.isEmpty,
                      r.contours.count > 1 || twin.map({ o.shapeOutlines[$0.outline].contains(where: \.isArc) }) == true else { continue }
                let what = "\(name) Region(\(id.slot))"
                if let reason = opened.regionRecordRefusal(id.slot, outlines: false) {
                    refused[reason, default: 0] += 1
                    print("DF-1561 refused \(what): \(reason)")
                    continue
                }
                let ref = PrimitiveRef(.regions, id.slot)
                var d = opened
                d.board = try BoardDelta(changed: [ref: BoardDelta.moved(try #require(BoardDelta.row(ref, in: o)), by: dx, dy)]).applied(to: o).board
                let out: Data
                do { out = try d.verifiedPreservingData(); try await d.verifySaved(out) } catch { Issue.record("\(what): \(error)"); continue }
                let b = try await PcbDocument(data: out, document: o.document).board
                #expect(b.regions[id]!.contours.map { Array(b.contours[$0]) } == r.contours.map { shifted(Array(o.contours[$0])) }, "\(what) rings")
                if let twin {
                    let moved = try #require(b.shapeTwin(of: id.slot))
                    #expect(Array(b.shapeOutlines[moved.outline]) == BoardDelta.translated(Array(o.shapeOutlines[twin.outline]), by: dx, dy), "\(what) twin")
                    #expect(moved.holes.map { Array(b.contours[$0]) } == twin.holes.map { shifted(Array(o.contours[$0])) }, "\(what) twin holes")
                }
                saved.append(what)
            }
        }
        print("DF-1561 saved \(saved.count): \(saved.joined(separator: ", ")); refused \(refused.sorted { $0.key < $1.key })")
        #expect(!saved.isEmpty)
        #expect(Set(refused.keys).isSubset(of: ["Part of a union, kept as stored", "It has a mask record, kept as stored"]), "\(refused)")
    }
}
