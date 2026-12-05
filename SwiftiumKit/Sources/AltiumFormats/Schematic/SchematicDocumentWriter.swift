import Foundation
import Synchronization
import AltiumContainer
import SwiftiumModel

/// `SchematicDocument.writerFacts`: what `encodedStreams` reads of `original` alone, which never changes, built once instead
/// of on every check (a row read per record per check is most of a large sheet's edit check in Debug).
final class SchematicWriterFacts: Sendable {
    struct Facts: Sendable {
        /// By slot: the lowercased path of the stream `original`'s record came from (nil: none in `original`).
        var list: [String?] = []
        /// By slot: `original`'s record, its owner fields as stored.
        var stored: [Stored?] = []
        /// `original`'s records by stream, in stream order, and those of the two lists out of place (`misplaced`).
        var before: [String:[SchematicNodeID]] = [:], misplaced: [String:[SchematicNodeID:Bool]] = [:]
    }
    struct Stored: Sendable {
        var parent: SchematicNodeID?, kind: Int
        /// `OWNERINDEXADDITIONALLIST` set; `OWNERINDEX` as an integer (0 when absent, nil when unreadable); its digits (nil when absent).
        var additional: Bool, index: Int?, digits: Int?
    }
    let state = Mutex<Facts?>(nil)
}

extension SchematicDocument {
    /// Records Altium keeps in `Additional`; 129 lives in `ObjectDefinitions`, which keeps its local indices verbatim.
    public static let additionalKinds: Set<Int> = [138,215,216,217,218,220,221,222,223,225]

    /// Preserving binary save (E2.5). Untouched records, `Storage`, `ObjectDefinitions` and unknown streams keep their bytes;
    /// edited records are patched through the SchLib encoder; appended, removed and reordered records renumber `OWNERINDEX`
    /// (both lists) and the header `WEIGHT`. The saved bytes are reopened and checked before they are returned.
    public func preservingData(_ sheet: Schematic) throws -> Data {
        if try isUnchanged(sheet) { return originalData }
        let (changes,lists) = try encodedStreams(sheet)
        WorkCount.record(.encode, sheet.document)
        if changes.isEmpty { return originalData }
        let data = try CompoundFile(data:originalData).rebuilt(changing:changes)
        WorkCount.record(.verify, sheet.document)
        try verifySaved(data,sheet:sheet,changes:changes,lists:lists)
        return data
    }

    /// Refuses a sheet `preservingData(_:)` would refuse, without building or reopening the file (an edit's capability check).
    public func checkWritable(_ sheet: Schematic) throws { if try !isUnchanged(sheet) { _ = try encodedStreams(sheet) } }

    /// `checkWritable(sheet)` for an edit of `previous`, a version of this sheet that passed it (each published version of a
    /// sheet session did). An edit keeping every existing record's liveness, owner and kind, the drawing order (records it
    /// adds inserted anywhere in it), the images and the copied records leaves the refusals of the records it did not touch as
    /// `previous` met them: only the records it changed or added are encoded, and the order checks run only when it added
    /// some. Any other edit, or a sheet with a damaged or trailing-byte stream, gets the whole check.
    public func checkWritable(_ sheet: Schematic, editing previous: Schematic) throws {
        guard try !isUnchanged(sheet) else { return }
        let old = previous.nodes.slotCount, grown = sheet.drawingOrder.count != previous.drawingOrder.count
        guard previous.document == sheet.document, previous.nodes.isVersion(of: sheet.nodes),
              grown ? sheet.drawingOrder.filter({ Int($0.slot) < old }) == previous.drawingOrder : sheet.drawingOrder == previous.drawingOrder,
              previous.copiedRecords == sheet.copiedRecords,
              previous.copiedImageBlocks == sheet.copiedImageBlocks, previous.imageAssets == sheet.imageAssets,
              !problems.contains(where: { $0.message.hasPrefix("Damaged") }),
              // A written stream with no complete record is refused by the full check once a record is added to it.
              streams.allSatisfy({ stream in stream.records.last.map { $0.upperBound == stream.data.count } ?? !["fileheader","additional"].contains(stream.path.lowercased()) }),
              let slots = sheet.nodes.slotsThatMayDiffer(from: previous.nodes, growing: true) else { return try checkWritable(sheet) }
        var changed: Set<SchematicNodeID> = []
        for slot in slots {
            guard let id = SchematicNodeID(sheet.document, UInt32(slot)) else { return try checkWritable(sheet) }
            let a = previous.nodes[id], b = sheet.nodes[id]
            guard b?.recordKind != 30, slot >= old || (a == nil) == (b == nil) && a?.parent == b?.parent && a?.recordKind == b?.recordKind else { return try checkWritable(sheet) }
            if b != nil && a != b { changed.insert(id) }
        }
        // Existing owners form no cycle (`previous`) and keep their owners: a cycle would run through added records only.
        for id in changed where Int(id.slot) >= old {
            var seen: Set<SchematicNodeID> = [], next: SchematicNodeID? = id
            while let at = next, Int(at.slot) >= old {
                guard seen.insert(at).inserted else { throw LibraryError.unsupported("Record owners form a cycle") }
                next = sheet.nodes[at]?.parent
            }
        }
        _ = try encodedStreams(sheet, only: changed, reordered: grown || sheet.nodes.slotCount != old)
    }

    private func isUnchanged(_ sheet: Schematic) throws -> Bool {
        guard !isASCII else { throw LibraryError.unsupported("ASCII SchDoc is read only; save it as a binary SchDoc to edit it") }
        guard sheet.document == original.document, sheet.nodes.isVersion(of:original.nodes) else { throw LibraryError.unsupported("Schematic identity changed") }
        return sheet.nodes.sharesContent(with:original.nodes) && sheet.drawingOrder == original.drawingOrder && sheet.embeddedImages == original.embeddedImages
    }

    /// Lowercased path of the stream a source record came from, nil for a new record.
    private func list(of id: SchematicNodeID) -> String? { original.nodes.source(of:id).map { streams[Int($0.stream)].path.lowercased() } }

    /// `writerFacts`, built on the first call (a sheet session builds them at open, `prepareWriterChecks`).
    func writerChecks() -> SchematicWriterFacts.Facts {
        writerFacts.state.withLock { cached in
            if let cached { return cached }
            let paths = streams.map { $0.path.lowercased() }
            var facts = SchematicWriterFacts.Facts()
            facts.list = Array(repeating: nil, count: original.nodes.slotCount); facts.stored = Array(repeating: nil, count: original.nodes.slotCount)
            for id in original.nodes.ids {
                let slot = Int(id.slot), node = original.nodes[id]!, list = original.nodes.source(of:id).map { paths[Int($0.stream)] }
                facts.list[slot] = list; facts.before[list!, default: []].append(id)
                let index = node.properties["OWNERINDEX"]
                facts.stored[slot] = .init(parent: node.parent, kind: node.recordKind,
                                           additional: ["T","TRUE"].contains(node.properties["OWNERINDEXADDITIONALLIST"]?.uppercased() ?? ""),
                                           index: Int(index?.trimmingCharacters(in:.whitespaces) ?? "0"), digits: index.map { $0.trimmingCharacters(in:.whitespaces).count })
            }
            let stored = facts.stored
            for name in ["fileheader","additional"] {
                facts.misplaced[name] = misplaced(facts.before[name] ?? [], in: original) { stored[Int($0.slot)]?.parent }
            }
            cached = facts
            return facts
        }
    }
    /// Builds what every edit check of this sheet reads of its source (`writerChecks`), ahead of the first edit.
    public func prepareWriterChecks() { if !isASCII { _ = writerChecks() } }

    /// Rewritten `FileHeader`/`Additional` streams (only those whose bytes change) and the record order of both lists.
    /// `only` (`checkWritable(_:editing:)`): the checks of these records alone (the order checks too when `reordered`) and no
    /// streams built; the other records and their owners are those of a checked version, the cycle check is the caller's.
    func encodedStreams(_ sheet: Schematic, only: Set<SchematicNodeID>? = nil, reordered: Bool = true) throws -> (changes: [String:Data?],lists: [String:[SchematicNodeID]]) {
        let names = ["fileheader","additional"], ownerKeys = ["OWNERINDEX","OWNERINDEXADDITIONALLIST"]
        let facts = writerChecks(), before = facts.before
        func list(of id: SchematicNodeID) -> String? { Int(id.slot) < facts.list.count ? facts.list[Int(id.slot)] : nil }
        func stored(_ id: SchematicNodeID) -> SchematicWriterFacts.Stored? { Int(id.slot) < facts.stored.count ? facts.stored[Int(id.slot)] : nil }
        // Owners must be live records of this sheet (the cycle walk indexes their slots); the sheet record is never owned (its
        // ownership is not written, so a parent would be dropped on save).
        for id in only.map(Array.init) ?? Array(sheet.nodes.ids) {
            let node = sheet.nodes[id]!
            guard node.parent.map(sheet.nodes.contains) ?? true else { throw LibraryError.unsupported("A record's owner is not a record of this sheet") }
            guard node.parent == nil || node.recordKind != 31 else { throw LibraryError.unsupported("The sheet record cannot have an owner") }
            // A new or reparented record takes an owner of a kind Altium stores for it, never none (`OWNERINDEX=-1`
            // drops it from its part or the sheet); imported exceptions stay.
            if node.recordKind != 31, original.nodes[id].map({ $0.parent != node.parent }) ?? true {
                guard let record = node.record, let owner = node.parent.flatMap({ sheet.nodes[$0]?.record }), Schematic.owners(of:record).contains(owner) else { throw LibraryError.unsupported("A record cannot be owned by that record") }
            }
        }
        // The order checks below see one list at a time; a cycle spanning both would be cut on reopen (the read sheet has none).
        var probe = sheet
        guard try only != nil || Self.removeOwnerCycles(from:&probe).isEmpty else { throw LibraryError.unsupported("Record owners form a cycle") }
        var lists: [String:[SchematicNodeID]] = ["fileheader":[],"additional":[]]
        for id in sheet.drawingOrder {
            // A source record `only` leaves out is as the checked version has it: its kind and fonts passed there.
            if let only, !only.contains(id), let name = list(of:id) {
                guard sheet.nodes.contains(id) else { throw LibraryError.unsupported("Drawing order names a removed record") }
                if names.contains(name) { lists[name]!.append(id) }
                continue
            }
            guard let node = sheet.nodes[id] else { throw LibraryError.unsupported("Drawing order names a removed record") }
            if let old = original.nodes[id] {
                guard old.recordKind == node.recordKind else { throw LibraryError.unsupported("A record's kind cannot change") }
                // Placed parts and templates append fonts; existing font indices stay valid while sheet dimensions may change.
                if case let .sheet(_,_,fonts) = old.content, old.content != node.content {
                    guard case let .sheet(w,h,more) = node.content, w > 0, h > 0, more.starts(with:fonts) else { throw LibraryError.unsupported("Existing sheet fonts cannot be removed or changed") }
                }
                guard let name = list(of:id), names.contains(name) else { continue }   // undecodable ObjectDefinitions records, checked below
                lists[name]!.append(id)
            } else {
                guard ![31,129].contains(node.recordKind) else { throw LibraryError.unsupported("A sheet or object definition cannot be added") }
                lists[Self.additionalKinds.contains(node.recordKind) ? "additional" : "fileheader"]!.append(id)
            }
        }
        // By slot: the list a placed record is in (0 FileHeader, 1 Additional, -1 none) and its position there.
        var placedIn = [Int8](repeating: -1, count: sheet.nodes.slotCount), at = [Int](repeating: 0, count: sheet.nodes.slotCount), repeated = false
        for (k, name) in names.enumerated() {
            for (i, id) in lists[name]!.enumerated() { let s = Int(id.slot); repeated = repeated || placedIn[s] != -1; placedIn[s] = Int8(k); at[s] = i }
        }
        func position(_ name: String,_ id: SchematicNodeID) -> Int? {
            let s = Int(id.slot)
            return s < placedIn.count && placedIn[s] == (name == "additional" ? 1 : 0) ? at[s] : nil
        }
        if let only, !reordered {
            for id in only where list(of:id) == "objectdefinitions" && sheet.nodes[id] != original.nodes[id] { throw LibraryError.unsupported("ObjectDefinitions records are read only") }
        } else {
        guard !repeated else { throw LibraryError.unsupported("Drawing order repeats a record") }
        // Reopened, FileHeader records are drawn before Additional ones; an edit interleaving them would change on save (I4).
        guard sheet.drawingOrder.filter({ placedIn[Int($0.slot)] != -1 }) == lists["fileheader"]! + lists["additional"]! else { throw LibraryError.unsupported("Drawing order puts a FileHeader record after an Additional one") }
        for id in sheet.nodes.ids where placedIn[Int(id.slot)] == -1 {
            guard list(of:id) == "objectdefinitions" else { throw LibraryError.unsupported("A record is missing from the drawing order") }
        }
        for id in before["objectdefinitions"] ?? [] where sheet.nodes[id] != original.nodes[id] { throw LibraryError.unsupported("ObjectDefinitions records are read only") }
        guard lists["fileheader"]!.first == before["fileheader"]?.first else { throw LibraryError.unsupported("The sheet record must stay first") }
        }
        // Altium stores each owner followed by its whole subtree; an edit may not misplace a record that was in place,
        // nor move one that was only split from its subtree ahead of its owner.
        // By slot: each record's owner, read once (`UInt32.max`: none).
        var parents = [UInt32?](repeating: nil, count: sheet.nodes.slotCount)
        func parent(_ id: SchematicNodeID) -> SchematicNodeID? {
            if let p = parents[Int(id.slot)] { return SchematicNodeID(sheet.document, p) }
            let p = sheet.nodes[id]?.parent; parents[Int(id.slot)] = p?.slot ?? .max; return p
        }
        for name in names where only == nil || reordered {
            let old = facts.misplaced[name] ?? [:]
            for (id,early) in misplaced(lists[name]!,in:sheet,parent:parent) where old[id].map({ $0 || !early }) != true {
                throw LibraryError.unsupported(early ? "Drawing order puts a record before its owner" : "Drawing order splits an owner's subtree")
            }
        }
        let targets = (fileheader: before["fileheader"] ?? [], additional: before["additional"] ?? [])

        /// `parent`: the record's owner in `sheet`; `old`: the record in `original`.
        func ownership(_ parent: SchematicNodeID?,_ old: SchematicWriterFacts.Stored?) throws -> [String:String?] {
            if let old, old.parent == parent {
                // The stored index names a record of its list; move it with that record (also an index the reader could not resolve).
                let name = old.additional ? "additional" : "fileheader", list = old.additional ? targets.additional : targets.fileheader
                guard let index = old.index,list.indices.contains(index) else { return [:] }
                guard let moved = position(name,list[index]) else { throw LibraryError.unsupported("A record's owner was removed") }
                return moved == index ? [:] : ["OWNERINDEX":String(moved)]
            }
            // A new or reparented record: no OWNERINDEX means 0 (the sheet, or the first Additional record when flagged).
            guard let parent else { return ["OWNERINDEX":"-1","OWNERINDEXADDITIONALLIST":nil] }
            if let i = position("fileheader",parent) { return ["OWNERINDEX":i == 0 ? nil : String(i),"OWNERINDEXADDITIONALLIST":nil] }
            if let i = position("additional",parent) { return ["OWNERINDEX":i == 0 ? nil : String(i),"OWNERINDEXADDITIONALLIST":"T"] }
            throw LibraryError.unsupported("A record's owner is not a FileHeader or Additional record")
        }
        func record(_ id: SchematicNodeID) throws -> Data {
            let node = sheet.nodes[id]!, old = original.nodes[id]
            var edits = node.recordKind == 31 ? [:] : try ownership(node.parent,stored(id))
            if let old {
                let source = original.nodes.source(of:id)!, raw = Data(streams[Int(source.stream)].data[source.range])
                if old != node {
                    var a = try symbolProperties(old), b = try symbolProperties(node)
                    for key in ownerKeys { a[key] = nil; b[key] = nil }
                    edits.merge(libraryDiff(a,b)) { owner,_ in owner }
                }
                let block = edits.isEmpty ? raw : try libraryEditedBlock(raw,edits)
                return old == node ? block : try stored(block,node)
            }
            var p = try symbolProperties(node)
            for key in ownerKeys { p[key] = edits[key] ?? nil }
            if let raw = sheet.copiedRecords[id] {
                let decoded = try Self.decode(kind: node.recordKind, p: Self.properties(Data(raw.dropFirst(4))))
                var a = try symbolProperties(decoded), b = p
                for key in ownerKeys { a[key] = nil; b[key] = nil }
                var diff = libraryDiff(a,b)
                diff.merge(edits) { _, owner in owner }
                return try stored(libraryEditedBlock(raw, diff), node)
            }
            return try stored(node.record == .image ? schematicImageRecord(p, keeping: node.properties) : (5...14).contains(node.recordKind) ? schematicGraphicsRecord(p, keeping: node.properties) : libraryPropertiesBlock(p),node)
        }
        /// `block` if it reads back as `node` (owners aside): the encoder drops what a record cannot store (a closed wire, a
        /// negative sheet symbol size), which would otherwise be lost silently on save, even with the bytes unchanged.
        func stored(_ block: Data,_ node: SchematicNode) throws -> Data {
            let back = try? Self.decode(kind:node.recordKind,p:Self.properties(Data(block.dropFirst(4))))
            var a = try symbolProperties(node), b = try back.map(symbolProperties)
            for key in ownerKeys { a[key] = nil; b?[key] = nil }
            guard back?.content == node.content, a == b else { throw LibraryError.unsupported("The record cannot store this edit") }
            return block
        }

        var changes: [String:Data?] = [:]
        for name in names {
            let ids = lists[name]!, stream = streams.first { $0.path.lowercased() == name }
            guard stream != nil || !ids.isEmpty else { continue }
            var header: Data
            if let stream, let range = stream.records.first { header = Data(stream.data[range]) }
            else {
                // A first Additional record: the stream starts with the FileHeader's header text.
                let main = streams.first { $0.path.lowercased() == "fileheader" }!
                var cursor = LibraryCursor(Data(main.data[main.records[0]]))
                header = try libraryPropertiesBlock(["HEADER":Self.properties(cursor.propblock().payload)["HEADER"] ?? ""])
            }
            // WEIGHT counts the stream's records; an empty Additional stream has none.
            if ids.count != (before[name] ?? []).count || stream?.records.isEmpty != false {
                header = try libraryEditedBlock(header,["WEIGHT":name == "fileheader" || !ids.isEmpty ? String(ids.count) : nil])
            }
            var data = header
            if let only {
                // Records kept as they are whose stored owner index gets longer (it crosses a digit boundary) are encoded too.
                for id in ids {
                    if !only.contains(id) {
                        // Not in `only`: the checked version's record, of the kind it has in `original`.
                        guard reordered, let old = stored(id), old.kind != 31,
                              let moved = try ownership(parent(id),old)["OWNERINDEX"] ?? nil,
                              old.digits.map({ moved.count > $0 }) ?? true else { continue }
                    }
                    _ = try record(id)
                }
                continue
            }
            for id in ids { data += try record(id) }
            guard data != stream?.data else { continue }
            if let stream {
                guard stream.records.last?.upperBound == stream.data.count, !problems.contains(where: { $0.stream == stream.path && $0.message.hasPrefix("Damaged") }) else { throw LibraryError.unsupported("Damaged \(stream.path) stream cannot be rewritten") }
            }
            changes[stream?.path ?? "Additional"] = data
        }
        // Images unchanged since the checked version (`checkWritable(_:editing:)`) pass as they did.
        if only != nil { return ([:], lists) }
        let embedded = sheet.drawingOrder.compactMap { id -> String? in
            guard let n = sheet.nodes[id], n.record == .image, ["T","TRUE"].contains(n.properties["EMBEDIMAGE"]?.uppercased() ?? "") else { return nil }
            return n.properties["FILENAME"]
        }
        let originalAssets = original.embeddedImages
        let added = Set(embedded).filter { sheet.imageAssets[$0] != nil && sheet.imageAssets[$0] != originalAssets[$0] }
        if !added.isEmpty {
            let storage = streams.first { $0.path.lowercased() == "storage" }
            var blocks: [Data] = []
            if let storage {
                var c = LibraryCursor(storage.data); _ = try c.propblock()
                while c.offset < c.data.count {
                    let block = try c.propblock(); var entry = LibraryCursor(block.payload)
                    guard block.flag == 1, try entry.u8() == 0xD0 else { throw LibraryError.malformed("Invalid image storage") }
                    let name = try entry.pstring()
                    if !added.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { blocks.append(Data(c.data[block.range])) }
                }
            }
            for name in added.sorted() { blocks.append(try sheet.copiedImageBlocks[name] ?? schematicImageBlock(name: name, bytes: sheet.imageAssets[name]!)) }
            var bytes = try libraryCreationProperties([("HEADER","Icon storage"),("Weight",String(blocks.count))])
            for block in blocks { bytes += block }
            changes[storage?.path ?? "Storage"] = bytes
        }
        return (changes,lists)
    }

    /// Records that do not follow their owner's subtree in `ids`, true when the owner comes later; an owner in the other list
    /// starts a new root (the sheet stays open).
    /// `parent`: a record's owner in `sheet`.
    private func misplaced(_ ids: [SchematicNodeID],in sheet: Schematic,parent: (SchematicNodeID) -> SchematicNodeID?) -> [SchematicNodeID:Bool] {
        let base = ids.first.map { sheet.nodes[$0]?.recordKind == 31 } == true ? 1 : 0
        // By slot: 1 a member of `ids`, 2 one the scan passed.
        var state = [UInt8](repeating: 0, count: sheet.nodes.slotCount)
        for id in ids { state[Int(id.slot)] = 1 }
        var open: [SchematicNodeID] = [], result: [SchematicNodeID:Bool] = [:]
        for id in ids {
            if let owner = parent(id), Int(owner.slot) < state.count, state[Int(owner.slot)] != 0 {
                if let i = open.lastIndex(of:owner) { open.removeSubrange((i+1)...) } else { result[id] = state[Int(owner.slot)] != 2 }
            } else { open.removeSubrange(min(base,open.count)...) }
            open.append(id); state[Int(id.slot)] = 2
        }
        return result
    }

    /// Reopens the saved bytes: other streams byte-identical, both lists in the edited order with the edited owners and fields,
    /// and every kept record (and stream header) token for token as stored except its edited keys.
    private func verifySaved(_ data: Data,sheet: Schematic,changes: [String:Data?],lists: [String:[SchematicNodeID]]) throws {
        let saved = try SchematicDocument(data:data)
        guard saved.schematic.embeddedImages == sheet.embeddedImages else { throw LibraryError.malformed("Saved embedded image payload differs") }
        let expected = Dictionary(streams.map { ($0.path,$0.data) }) { first,_ in first }.merging(changes.compactMapValues { $0 }) { $1 }
        guard saved.streams.count == expected.count, saved.streams.allSatisfy({ expected[$0.path] == $0.data }) else { throw LibraryError.malformed("Saved SchDoc streams differ") }
        guard !saved.problems.contains(where: { changes.keys.contains($0.stream) && $0.message.hasPrefix("Header weight") }) else { throw LibraryError.malformed("Saved SchDoc WEIGHT differs") }
        func raw(_ document: SchematicDocument,_ id: SchematicNodeID) -> Data {
            let source = document.original.nodes.source(of:id)!; return Data(document.streams[Int(source.stream)].data[source.range])
        }
        for stream in streams where changes.keys.contains(stream.path) && !stream.records.isEmpty {
            let after = saved.streams.first { $0.path == stream.path }!
            guard preservedPropertyRecord(Data(stream.data[stream.records[0]]),Data(after.data[after.records[0]]),excluding:["WEIGHT"]) else { throw LibraryError.malformed("Saved \(stream.path) header differs") }
        }
        var savedLists: [String:[SchematicNodeID]] = [:]
        for id in saved.original.nodes.ids { savedLists[saved.list(of:id)!,default:[]].append(id) }
        var map: [SchematicNodeID:SchematicNodeID] = [:]
        for (name,ids) in lists {
            guard (savedLists[name] ?? []).count == ids.count else { throw LibraryError.malformed("Saved \(name) record count differs") }
            for (a,b) in zip(ids,savedLists[name] ?? []) { map[a] = b }
        }
        for (id,savedID) in map {
            let left = sheet.nodes[id]!, right = saved.original.nodes[savedID]!
            guard left.parent.flatMap({ map[$0] }) == right.parent, left.parent == nil || right.parent != nil else { throw LibraryError.malformed("Saved owner differs at \(id.slot)") }
            var a = try symbolProperties(left), b = try symbolProperties(right)
            for key in ["OWNERINDEX","OWNERINDEXADDITIONALLIST"] { a[key] = nil; b[key] = nil }
            guard left.content == right.content, a == b else { throw LibraryError.malformed("Saved record fields differ at \(id.slot)") }
            guard let old = original.nodes[id] else { continue }
            let edited: Set<String> = old == left ? [] : Set(try libraryDiff(symbolProperties(old),a).keys)
            guard preservedPropertyRecord(raw(self,id),raw(saved,savedID),excluding:edited.union(["OWNERINDEX","OWNERINDEXADDITIONALLIST"])) else { throw LibraryError.malformed("Saved record kept fields differ at \(id.slot)") }
        }
    }
}

extension Schematic {
    /// The owners a record may have (observed pairs; any other record: the sheet).
    public static func owners(of record: SchematicRecord) -> Set<SchematicRecord> {
        switch record {
        case .sheetEntry, .sheetName, .sheetFileName: [.sheetSymbol]
        case .harnessEntry, .harnessType: [.harnessConnector]
        case .parameter: [.sheet, .component, .pin, .sheetSymbol, .port, .parameterSet, .implementationParameters]
        case .pin, .designator, .implementationList: [.component]
        case .implementation: [.implementationList]
        case .mapDefinerList, .implementationParameters: [.implementation]
        case .mapDefiner: [.mapDefinerList]
        case .label, .polyline, .line, .textFrame, .image: [.sheet, .component, .template]
        case .ieeeSymbol, .bezier, .polygon, .ellipse, .pie, .roundRectangle, .ellipticalArc, .arc, .rectangle, .note: [.sheet, .component, .template]
        default: [.sheet]
        }
    }
}
