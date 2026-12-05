import Foundation
import Testing
import AltiumFormats
import AltiumContainer
import SwiftiumModel
import SwiftiumDerived
import SwiftiumTestSupport
@testable import SwiftiumSession

private func editingLibraryURL(_ bytes: Data = LibraryFixture.pcb(),ext: String = "PcbLib") throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    let url = directory.appendingPathComponent("Fixture."+ext); try bytes.write(to:url); return url
}
@Test func libraryCornerChamferSavesNativeTrackSchemaAndUndoRestoresBothArms() async throws {
    let archive = try await EditableLibraryArchive(data: LibraryFixture.pcb(), kind: .pcb)
    let item = archive.original.order[0], originalBoard = archive.original.items[item]!.board!, firstID = Array(originalBoard.tracks.ids)[0]
    var first = originalBoard.tracks[firstID]!
    (first.startX, first.startY, first.endX, first.endY) = (-1_000_000, 0, 0, 0)
    var second = first; (second.startX, second.startY, second.endX, second.endY) = (0, 0, 0, 1_000_000)
    let fixture = try LibraryEdit.insertObject(item, .track(second)).apply(to: LibraryEdit.replaceObject(item, .track(firstID), .track(first)).apply(to: archive.original))
    let bytes = try archive.preservingData(fixture), url = try editingLibraryURL(bytes)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let store = DocumentStore(), owner = DocumentStore.Owner.make(), session = try await store.library(at: url, for: owner)
    let before = await session.current, id = before.document.order[0], board = before.document.items[id]!.board!, drag = TrackDrag.footprint(board)
    let grab = try #require(drag.drag.grab(end: true, of: 0)), result = drag.drag.drag(grab, by: .init(x: -200_000, y: 300_000))
    func track(_ index: Int, _ segment: TrackDrag.Segment) -> LibraryPrimitive {
        var t = board.tracks[drag.tracks[index]]!
        (t.startX, t.startY, t.endX, t.endY) = (segment.start.x, segment.start.y, segment.end.x, segment.end.y)
        return .track(t)
    }
    let edits = result.changed.sorted { $0.key < $1.key }.map { LibraryEdit.replaceObject(id, .track(drag.tracks[$0.key]), track($0.key, $0.value)) }
        + result.added.map { LibraryEdit.insertObject(id, track($0.like, $0.segment), like: drag.tracks[$0.like]) }
    #expect(result.removed.isEmpty && edits.count == 3)
    // An unmasked source registers no template: the connecting track saves Altium's new-track layout (below).
    _ = try await session.apply(edits, base: before.token, label: "Chamfer corner")
    #expect(await session.state().undoCount == 1)
    try await session.save()
    let reopened = try await PcbLibrary(contentsOf: url).footprint(named: "Footprint"), saved = reopened.board
    let tracks = saved.tracks.ids.compactMap { saved.tracks[$0] }
    #expect(tracks.count == 3)
    #expect(tracks[0].startX == -1_000_000 && tracks[0].endX == -500_000 && tracks[0].endY == 0)
    #expect(tracks[1].startY == 500_000 && tracks[1].endY == 1_000_000 && tracks[1].startX == 0)
    #expect(tracks[2].startX == -500_000 && tracks[2].startY == 0 && tracks[2].endX == 0 && tracks[2].endY == 500_000 && tracks[2].width == first.width)
    let source = try #require(saved.tracks.source(of: Array(saved.tracks.ids)[2]))
    let record = Data(reopened.source.streams[Int(source.stream)].bytes[source.range])
    func value(_ data: Data, _ offset: Int) -> Int32 { data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: Int32.self).littleEndian } }
    #expect(record.count == 50 && record[0] == 4 && value(record, 1) == 45)
    #expect([18, 22, 26, 30, 34].map { value(record, $0) } == [-500_000, 0, 0, 500_000, Int32(first.width)])
    _ = try await session.undo()
    #expect(await session.current.document.hasSameContent(as: before.document))
    try await session.save()
    #expect(try Data(contentsOf: url) == bytes)
    await store.releaseLibraryOwner(owner)
    // Compare the generated framing and sentinel fields with an observed native Altium track, without copying corpus bytes.
    // Kept PcbLibs (murata-filter, 3Delight, LimeMicro, bunny_brain) store this track framing differently.
    let nativeURL = try Corpus.removed("kicad_kicad/qa/data/pcbnew/plugins/altium/pcblib/Tracks.v6.PcbLib")
    let native = try PcbLibrary(contentsOf: nativeURL), footprint = try await native.footprint(named: "WIDTHS")
    let nativeID = try #require(footprint.board.tracks.ids.first { footprint.board.tracks.source(of: $0).map { $0.range.count == record.count } == true })
    let nativeSource = try #require(footprint.board.tracks.source(of: nativeID))
    let observed = Data(footprint.source.streams[Int(nativeSource.stream)].bytes[nativeSource.range])
    #expect(record.prefix(5) == observed.prefix(5))
    #expect(record[8..<18] == observed[8..<18])
    #expect(record[5] == 1 && observed[5] == 1)
    #expect(value(record, 46) == 0 || value(record, 46) == Int32(bitPattern: first.header.layer.rawValue))
    #expect(value(observed, 46) == 0 || value(observed, 46) == Int32(bitPattern: footprint.board.tracks[nativeID]!.header.layer.rawValue))
}
/// The footprint's ExtendedPrimitiveInformation entries as the reader sees them, in stream order.
private func maskEntries(_ data: Data) async throws -> [[String: String]] {
    let footprint = try await PcbLibrary(data: data).footprint(named: "Footprint")
    let stream = try #require(footprint.source.streams.first { $0.path.contains("ExtendedPrimitiveInformation") })
    return stream.records.map { range in
        let text = String(decoding: stream.bytes[range].dropFirst(4), as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
        return Dictionary(text.split(separator: "|").map { pair in
            let kv = pair.split(separator: "=", maxSplits: 1); return (String(kv[0]), kv.count > 1 ? String(kv[1]) : "")
        }, uniquingKeysWith: { a, _ in a })
    }
}
/// DF-75: a corner drag of a masked footprint track through the real edit path (`LibraryInteraction.drag`, attached) adds a
/// connecting track derived from an arm: it saves with a clone of that arm's mask entry at its own index, the arms and the text
/// keep theirs, and undo returns the file's bytes. A source whose entry is custom mask geometry refuses.
@Test func libraryMaskedCornerDragClonesTheMaskEntryToTheConnectingTrack() async throws {
    let archive = try await EditableLibraryArchive(data: LibraryFixture.pcb(maskedTrack: true), kind: .pcb), model = archive.original
    let item = model.order[0], firstID = Array(model.items[item]!.board!.tracks.ids)[0]
    var copy = model.items[item]!
    copy.copiedPrimitives[.track(firstID)] = try #require(archive.selectionSource(item: item, in: model, objects: [.track(firstID)]).copiedPrimitives[.track(firstID)])
    var first = copy.board!.tracks[firstID]!
    (first.startX, first.startY, first.endX, first.endY) = (-1_000_000, 0, 0, 0)
    var second = first; (second.startX, second.startY, second.endX, second.endY) = (0, 0, 0, 1_000_000)
    // Both arms masked: the second, derived from the first, saves with its clone.
    var fixture = model
    for edit in [LibraryEdit.replace(item, copy), .replaceObject(item, .track(firstID), .track(first)), .insertObject(item, .track(second), like: firstID)] { fixture = try edit.apply(to: fixture) }
    let bytes = try archive.preservingData(fixture), url = try editingLibraryURL(bytes)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let before = try await maskEntries(bytes)
    #expect(before.map { $0["PRIMITIVEINDEX"] } == ["0", "1", "2"] && before.map { $0["PRIMITIVEOBJECTID"] } == ["Track", "Text", "Track"])
    let store = DocumentStore(), owner = DocumentStore.Owner.make(), session = try await store.library(at: url, for: owner)
    let clean = await session.current, id = clean.document.order[0], board = clean.document.items[id]!.board!
    let ids = Array(board.tracks.ids), arm = board.tracks[ids[0]]!
    let edits = try LibraryInteraction.drag(id, objects: [.track(ids[0])], from: .init(x: 0, y: 0), to: .init(x: -200_000, y: 300_000),
                                            handle: (1, .track(arm)), board: board, detached: false)
    #expect(edits.contains { if case let .insertObject(_, _, _, like?) = $0 { ids.contains(like) } else { false } })
    #expect(await session.capability(edits, base: clean.token) == nil)
    _ = try await session.apply(edits, base: clean.token, label: "Drag corner")
    try await session.save()
    let savedBytes = try Data(contentsOf: url), after = try await maskEntries(savedBytes)
    #expect(try await PcbLibrary(data: savedBytes).footprint(named: "Footprint").board.tracks.count == 3)
    #expect(after.map { $0["PRIMITIVEINDEX"] } == ["0", "1", "2", "3"])
    #expect(Array(after.prefix(3)) == before)
    var clone = after[3]; clone["PRIMITIVEINDEX"] = "0"
    #expect(clone == before[0] && clone["SOLDERMASKEXPANSION_MANUAL"] == "4mil")
    _ = try await session.undo()
    #expect(await session.current.document.hasSameContent(as: clean.document))
    try await session.save()
    #expect(try Data(contentsOf: url) == bytes)
    await store.releaseLibraryOwner(owner)
    // The source's entry is custom mask geometry (CustomMaskShapes): a derived track would carry the old shape, so it refuses.
    func le(_ value: Int) -> Data { withUnsafeBytes(of: UInt32(value).littleEndian) { Data($0) } }
    let shaped = [0, 2].map { Data("|PRIMITIVEINDEX=\($0)|PRIMITIVEOBJECTID=Track".utf8) + [0] }
    let custom = try CompoundFile(data: bytes).rebuilt(changing: ["Footprint/CustomMaskShapes/Header": le(2),
                                                                    "Footprint/CustomMaskShapes/Data": shaped.map { le($0.count) + $0 }.reduce(Data(), +)])
    let customURL = try editingLibraryURL(custom)
    defer { try? FileManager.default.removeItem(at: customURL.deletingLastPathComponent()) }
    let customOwner = DocumentStore.Owner.make(), customSession = try await store.library(at: customURL, for: customOwner)
    let start = await customSession.current, customID = start.document.order[0], customBoard = start.document.items[customID]!.board!
    let customArm = Array(customBoard.tracks.ids)[0]
    let refused = try LibraryInteraction.drag(customID, objects: [.track(customArm)], from: .init(x: 0, y: 0), to: .init(x: -200_000, y: 300_000),
                                              handle: (1, .track(customBoard.tracks[customArm]!)), board: customBoard, detached: false)
    #expect(await customSession.capability(refused, base: start.token)?.contains("custom mask") == true)
    await store.releaseLibraryOwner(customOwner)
}
/// A footprint track owning only a SharedUnion entry still saves when a drag adds a connecting track (no mask entry to clone).
@Test func librarySharedUnionOnlyTrackReshapeSaves() async throws {
    func le(_ value: Int) -> Data { withUnsafeBytes(of: UInt32(value).littleEndian) { Data($0) } }
    let entry = Data("|PRIMITIVEINDEX=0|PRIMITIVEOBJECTID=Track".utf8) + [0]
    let bytes = try CompoundFile(data: LibraryFixture.pcb()).rebuilt(changing: ["Footprint/SharedUnion/Header": le(1),
                                                                                  "Footprint/SharedUnion/Data": le(entry.count) + entry])
    let archive = try await EditableLibraryArchive(data: bytes, kind: .pcb)
    let item = archive.original.order[0], firstID = Array(archive.original.items[item]!.board!.tracks.ids)[0]
    var first = archive.original.items[item]!.board!.tracks[firstID]!
    (first.startX, first.startY, first.endX, first.endY) = (-1_000_000, 0, 0, 0)
    var second = first; (second.startX, second.startY, second.endX, second.endY) = (0, 0, 0, 1_000_000)
    let fixture = try LibraryEdit.insertObject(item, .track(second)).apply(to: LibraryEdit.replaceObject(item, .track(firstID), .track(first)).apply(to: archive.original))
    let url = try editingLibraryURL(archive.preservingData(fixture))
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let store = DocumentStore(), owner = DocumentStore.Owner.make(), session = try await store.library(at: url, for: owner)
    let clean = await session.current, id = clean.document.order[0], board = clean.document.items[id]!.board!
    let arm = Array(board.tracks.ids)[0]
    let edits = try LibraryInteraction.drag(id, objects: [.track(arm)], from: .init(x: 0, y: 0), to: .init(x: -200_000, y: 300_000),
                                            handle: (1, .track(board.tracks[arm]!)), board: board, detached: false)
    #expect(edits.contains { if case .insertObject = $0 { true } else { false } })
    #expect(await session.capability(edits, base: clean.token) == nil)
    _ = try await session.apply(edits, base: clean.token, label: "Drag corner")
    try await session.save()
    #expect(try await PcbLibrary(data: Data(contentsOf: url)).footprint(named: "Footprint").board.tracks.count == board.tracks.count + 1)
    await store.releaseLibraryOwner(owner)
}
@Test(.disabled("Removed from the reduced corpus (2026-10-28): no kept PcbLib saves a manual track mask expansion"), arguments: ["SOLDER", "PASTE"])
func libraryCornerChamferKeepsNativeMaskOverride(_ mask: String) async throws {
    // No kept PcbLib saves a manual track mask expansion.
    let nativeURL = try Corpus.removed("kicad_kicad/qa/data/pcbnew/plugins/altium/pcblib/Tracks.v6.PcbLib")
    let bytes = try Data(contentsOf:nativeURL), archive = try await EditableLibraryArchive(data:bytes,kind:.pcb)
    let native = try PcbLibrary(data:bytes)
    var selected: (EditableLibraryItemID, TrackID, TrackID)?
    for itemID in archive.original.order {
        let item = archive.original.items[itemID]!, footprint = try await native.footprint(named:item.name)
        let ranges = footprint.source.streams.filter { $0.path == item.storage+"/Data" }.flatMap(\.records).sorted { $0.lowerBound < $1.lowerBound }
        for stream in footprint.source.streams where stream.path.contains("ExtendedPrimitiveInformation") {
            for range in stream.records {
                let text = String(decoding:stream.bytes[range].dropFirst(4),as:UTF8.self)
                guard text.contains("PRIMITIVEOBJECTID=Track"),text.contains(mask+"MASKEXPANSIONMODE=Manual"),
                      text.contains(mask+"MASKEXPANSION_MANUAL=") else { continue }
                let index = text.components(separatedBy:"|").first { $0.hasPrefix("PRIMITIVEINDEX=") }.flatMap { Int($0.dropFirst("PRIMITIVEINDEX=".count)) }
                guard let index,ranges.indices.contains(index),let board = item.board,
                      let first = board.tracks.ids.first(where: { board.tracks.source(of:$0)?.range == ranges[index] }),
                      let second = board.tracks.ids.first(where: { $0 != first }) else { continue }
                selected = (itemID,first,second); break
            }
            if selected != nil { break }
        }
        if selected != nil { break }
    }
    let (itemID,firstID,secondID) = try #require(selected)
    var first = archive.original.items[itemID]!.board!.tracks[firstID]!, second = first
    (first.startX,first.startY,first.endX,first.endY) = (-1_000_000,0,0,0)
    (second.startX,second.startY,second.endX,second.endY) = (0,0,0,1_000_000)
    var fixture = try LibraryEdit.replaceObject(itemID,.track(firstID),.track(first)).apply(to:archive.original)
    fixture = try LibraryEdit.replaceObject(itemID,.track(secondID),.track(second)).apply(to:fixture)
    let cornerBytes = try archive.preservingData(fixture), url = try editingLibraryURL(cornerBytes)
    defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let store = DocumentStore(),owner = DocumentStore.Owner.make(),session = try await store.library(at:url,for:owner)
    let clean = await session.current,id = try #require(clean.document.order.first { clean.document.items[$0]!.name == fixture.items[itemID]!.name })
    let board = clean.document.items[id]!.board!, drag = TrackDrag.footprint(board)
    let sourceIndex = try #require(drag.tracks.firstIndex { board.tracks[$0] == first })
    let result = drag.drag.drag(.corner(.init(x:0,y:0),layer:first.header.layer.rawValue),by:.init(x:-200_000,y:300_000))
    #expect(result.added.count == 1 && result.added[0].like == sourceIndex)
    func track(_ index: Int,_ segment: TrackDrag.Segment) -> LibraryPrimitive {
        var row = board.tracks[drag.tracks[index]]!
        (row.startX,row.startY,row.endX,row.endY) = (segment.start.x,segment.start.y,segment.end.x,segment.end.y)
        return .track(row)
    }
    let edits = result.changed.sorted { $0.key < $1.key }.map { LibraryEdit.replaceObject(id,.track(drag.tracks[$0.key]),track($0.key,$0.value)) }
        + result.added.map { LibraryEdit.insertObject(id,track($0.like,$0.segment),like:drag.tracks[$0.like]) }
    #expect(await session.capability([edits[0]],base:clean.token) == nil)
    #expect(await session.capability([edits.last!],base:clean.token) == nil)
    // DF-75: the connecting track takes a clone of its source's mask entry, so the whole drag saves too.
    #expect(await session.capability(edits,base:clean.token) == nil)
    #expect(await session.current.token == clean.token)
    #expect(await session.current.document.hasSameContent(as:clean.document))
    #expect(!(await session.state().dirty))
    #expect(await session.state().undoCount == 0)
    // A supported arm reshape still saves the exact native mask records and undoes to the original corner.
    _ = try await session.apply([edits[0]],base:clean.token)
    try await session.save()
    let saved = try CompoundFile(contentsOf:url),original = try CompoundFile(data:cornerBytes)
    for stream in original.streams where stream.path.contains("ExtendedPrimitiveInformation") {
        let reopened = try #require(saved.stream(stream.path))
        #expect(saved.bytes(of:reopened) == original.bytes(of:stream))
    }
    let reopened = try await PcbLibrary(contentsOf:url).footprint(named:clean.document.items[id]!.name)
    #expect(reopened.board.tracks.count == board.tracks.count)
    let expected = (await session.current).document.items[id]!.board!
    #expect(reopened.board.tracks.ids.compactMap { reopened.board.tracks[$0] } == expected.tracks.ids.compactMap { expected.tracks[$0] })
    _ = try await session.undo()
    #expect(await session.current.document.hasSameContent(as:clean.document))
    try await session.save()
    #expect(try Data(contentsOf:url) == cornerBytes)
    #expect(try Data(contentsOf:nativeURL) == bytes)
    await store.releaseLibraryOwner(owner)
}
@Test func libraryEditingSessionsShareCurrentHandlesAndUndoToSavedContent() async throws {
    let url = try editingLibraryURL(); defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let store = DocumentStore(), ownerA = DocumentStore.Owner.make(),ownerB = DocumentStore.Owner.make()
    let a = try await store.library(at:url,for:ownerA), b = try await store.library(at:url,for:ownerB)
    #expect(a === b)
    let initial = await a.current, id = initial.document.order[0], trackID = Array(initial.document.items[id]!.board!.tracks.ids)[0]
    let edit = LibraryEdit.move(id,[.track(trackID)],dx:10,dy:20)
    let lease = try await a.acquireControl(client:"fixture")
    await #expect(throws:CommandError.self) { try await a.apply([edit],base:initial.token) }
    let result = try await a.apply([edit],base:initial.token,as:lease)
    #expect(result.changes.changed.contains { $0.kind == "track" && $0.slot == trackID.slot })
    #expect(await b.state().dirty)
    await #expect(throws:CommandError.self) { try await a.apply([edit],base:initial.token,as:lease) }
    try await a.save(as:lease)
    #expect(!(await b.state().dirty))
    _ = try await a.undo(as:lease); #expect(await b.state().dirty)
    _ = try await b.redo(as:lease); #expect(!(await a.state().dirty))
    _ = try await a.apply([edit],base:await a.current.token,as:lease)
    _ = try await b.undo(as:lease); #expect(!(await a.state().dirty))
    try await a.releaseControl(lease)
    let reopened = try await PcbLibrary(contentsOf:url).footprint(named:"Footprint")
    #expect(reopened.board.tracks[Array(reopened.board.tracks.ids)[0]]!.startX == 20)
    await store.releaseLibraryOwner(ownerA); await store.releaseLibraryOwner(ownerB)
}
@Test func libraryEditingCapabilityAndAtomicTransactionRefusalKeepCurrentVersion() async throws {
    let url = try editingLibraryURL(LibraryFixture.pcb(opaqueDependency:true)); defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let store = DocumentStore(), owner = DocumentStore.Owner.make(), session = try await store.library(at:url,for:owner), initial = await session.current
    let id = initial.document.order[0], trackID = Array(initial.document.items[id]!.board!.tracks.ids)[0]
    let remove = LibraryEdit.delete(id,[.track(trackID)])
    #expect(await session.capability([remove],base:initial.token) != nil)
    await #expect(throws:CommandError.self) { try await session.apply([.move(id,[.track(trackID)],dx:10,dy:20),remove],base:initial.token) }
    #expect(await session.current.token == initial.token); #expect(!(await session.state().dirty)); #expect(await session.state().undoCount == 0)
    await store.releaseLibraryOwner(owner)
}
@Test func libraryEditingSaveConflictAndDeniedExportRemainRecoverable() async throws {
    let url = try editingLibraryURL(); defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let store = DocumentStore(),owner = DocumentStore.Owner.make(),session = try await store.library(at:url,for:owner), current = await session.current
    let id = current.document.order[0],trackID = Array(current.document.items[id]!.board!.tracks.ids)[0]
    _ = try await session.apply([.move(id,[.track(trackID)],dx:2,dy:3)],base:current.token)
    let changed = Data("external change".utf8); try changed.write(to:url)
    await #expect(throws:CommandError.self) { try await session.save() }
    #expect(try Data(contentsOf:url) == changed); #expect(await session.state().dirty); #expect(!(await session.state().saving))
    let denied = url.deletingLastPathComponent().appending(path:"missing/subdirectory/copy.PcbLib")
    await #expect(throws:(any Error).self) { try await session.save(to:denied) }
    #expect(await session.state().dirty)
    let copy = url.deletingLastPathComponent().appending(path:"copy.PcbLib")
    try await session.save(to:copy); #expect(await session.state().dirty)
    #expect(try await PcbLibrary(contentsOf:copy).footprint(named:"Footprint").board.tracks.count == 1)
    await store.releaseLibraryOwner(owner)
}
@Test func libraryEditingReservationsExcludeCommandsAndKeepTheirTokenThroughSave() async throws {
    let url = try editingLibraryURL(); defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let store = DocumentStore(),owner = DocumentStore.Owner.make(),session = try await store.library(at:url,for:owner),current = await session.current
    let id = current.document.order[0],trackID = Array(current.document.items[id]!.board!.tracks.ids)[0]
    let edit = LibraryEdit.move(id,[.track(trackID)],dx:2,dy:3)
    _ = try await session.apply([edit],base:current.token)
    let first = Task { try await session.reserveClose() },second = Task { try await session.reserveClose() }
    let outcomes = await [first.result,second.result]
    let tokens = outcomes.compactMap { try? $0.get() }; #expect(tokens.count == 1)
    let token = try #require(tokens.first)
    await #expect(throws:CommandError.self) { try await session.apply([edit],base:await session.current.token) }
    try await session.saveClose(token); #expect(!(await session.state().dirty))
    try await session.completeClose(token)
    await #expect(throws:CommandError.self) { try await session.apply([edit],base:await session.current.token) }
    await store.releaseLibraryOwner(owner)
}
@Test func libraryEditingStateSubscribersSeeSaveAndCloseMetadataAtSameVersion() async throws {
    let url = try editingLibraryURL(); defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let store = DocumentStore(),owner = DocumentStore.Owner.make(),session = try await store.library(at:url,for:owner)
    let streamA = await session.publications(),streamB = await session.publications()
    var a = streamA.makeAsyncIterator(),b = streamB.makeAsyncIterator()
    let current = await session.current,id = current.document.order[0],trackID = Array(current.document.items[id]!.board!.tracks.ids)[0]
    _ = try await session.apply([.move(id,[.track(trackID)],dx:2,dy:3)],base:current.token)
    let editedA = try #require(await a.next()),editedB = try #require(await b.next()); #expect(editedA.dirty && editedB.dirty)
    try await session.save()
    let savedA = try #require(await a.next()),savedB = try #require(await b.next())
    #expect(!savedA.dirty && !savedB.dirty && !savedA.saving); #expect(savedA.version == editedA.version); #expect(savedA.sequence > editedA.sequence)
    let token = try await session.reserveClose()
    #expect(try #require(await a.next()).closing); #expect(try #require(await b.next()).closing)
    await session.cancelClose(token)
    let cancelledA = try #require(await a.next()),cancelledB = try #require(await b.next()); #expect(!cancelledA.closing && !cancelledB.closing); #expect(cancelledA.version == savedA.version)
    let bytes = try Data(contentsOf:url); try Data([0]).write(to:url)
    await #expect(throws:CommandError.self) { try await session.save() }
    let failedA = try #require(await a.next()),failedB = try #require(await b.next()); #expect(!failedA.saving && !failedB.saving); #expect(failedA.sequence > cancelledA.sequence)
    try bytes.write(to:url); await store.releaseLibraryOwner(owner)
}
@Test func libraryEditingViewPartModeDoesNotDirtyOrChangeStoredRoot() async throws {
    let url = try editingLibraryURL(LibraryFixture.schematic(),ext:"SchLib"); defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let store = DocumentStore(),project = try await ProjectSession.open(document:url,store:store),session = try await project.library(at:url.path),before = await session.current
    _ = try await project.libraryScene(at:url.path,item:"Symbol",part:1,displayMode:0)
    _ = try await project.libraryScene(at:url.path,item:"Symbol",part:2,displayMode:1)
    #expect(await session.current.token == before.token); #expect(!(await session.state().dirty)); #expect(await session.current.document.hasSameContent(as:before.document))
    await project.close()
}
@Test func libraryEditingHistoryCountsLargeSingleItemPagesAndKeepsUndo() async throws {
    var model = EditableLibrary(kind:.schematic),sheet = Schematic()
    var root = SchematicNode(recordKind:SchematicRecord.component.rawValue,content:.component(currentPart:1,displayMode:0,reference:"Large")); root.part = -1
    sheet.drawingOrder = [sheet.nodes.append(root)]
    for i in 0..<5000 { var node = SchematicNode(recordKind:SchematicRecord.parameter.rawValue,content:.text(String(repeating:"x",count:256)),properties:["NAME":"P\(i)"]); node.parent = sheet.drawingOrder[0]; sheet.drawingOrder.append(sheet.nodes.append(node)) }
    let id = model.items.append(.init(name:"Large",storage:"Large",schematic:sheet)); model.order = [id]
    let handle = sheet.drawingOrder[1],moved = try LibraryEdit.move(id,[.node(handle)],dx:1,dy:1).apply(to:model)
    #expect(model.historyCost(comparedTo:moved) > 1_000_000)
    let session = DocumentSession(model,historyLimit:100,historyCost:{ $0.historyCost(comparedTo:$1) },changes:{ $0.changes(to:$1) },equal:{ $0.hasSameContent(as:$1) })
    _ = try await session.apply(.init("first",base:await session.current.token,commands:[LibraryEdit.move(id,[.node(handle)],dx:1,dy:1)]))
    _ = try await session.apply(.init("second",base:await session.current.token,commands:[LibraryEdit.move(id,[.node(handle)],dx:1,dy:1)]))
    #expect(await session.undoHistory.count == 2); #expect(await session.trimmedHistory == 0)  // no byte cap
}

@Test func libraryEditingPickedSymlinkSavesCanonicalTargetAndPreservesAliases() async throws {
    let url = try editingLibraryURL(),directory = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at:directory) }
    let alias = directory.appending(path:"Picked.PcbLib"),second = directory.appending(path:"Second.PcbLib")
    try FileManager.default.createSymbolicLink(at:alias,withDestinationURL:url)
    try FileManager.default.createSymbolicLink(at:second,withDestinationURL:url)
    let store = DocumentStore(),ownerA = DocumentStore.Owner.make(),ownerB = DocumentStore.Owner.make()
    let session = try await store.library(at:alias,for:ownerA),same = try await store.library(at:second,for:ownerB)
    #expect(session === same); #expect(await session.url == alias); #expect(await session.backingURL == url.resolvingSymlinksInPath())
    let current = await session.current,id = current.document.order[0],trackID = Array(current.document.items[id]!.board!.tracks.ids)[0]
    _ = try await session.apply([.move(id,[.track(trackID)],dx:7,dy:11)],base:current.token)
    try await session.save()
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath:alias.path) == url.path)
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath:second.path) == url.path)
    #expect(!(await same.state().dirty))
    let reopened = try await PcbLibrary(contentsOf:url).footprint(named:"Footprint")
    #expect(reopened.board.tracks[Array(reopened.board.tracks.ids)[0]]!.startX == 17)
    await store.releaseLibraryOwner(ownerA); await store.releaseLibraryOwner(ownerB)
    let freshOwner = DocumentStore.Owner.make(),fresh = try await store.library(at:second,for:freshOwner)
    let reopenedModel = await fresh.current.document
    #expect(reopenedModel.items[reopenedModel.order[0]]!.board!.tracks.count == 1)
    await store.releaseLibraryOwner(freshOwner)
}
@Test func libraryEditingRetargetedPickedSymlinkRefusesSaveAndStreamsEndOnRetirement() async throws {
    let url = try editingLibraryURL(),directory = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at:directory) }
    let other = directory.appending(path:"Other.PcbLib"),alias = directory.appending(path:"Picked.PcbLib")
    let original = try Data(contentsOf:url); try original.write(to:other)
    try FileManager.default.createSymbolicLink(at:alias,withDestinationURL:url)
    let store = DocumentStore(),owner = DocumentStore.Owner.make(),session = try await store.library(at:alias,for:owner),current = await session.current
    let stream = await session.publications(); var iterator = stream.makeAsyncIterator()
    let id = current.document.order[0],trackID = Array(current.document.items[id]!.board!.tracks.ids)[0]
    _ = try await session.apply([.move(id,[.track(trackID)],dx:3,dy:5)],base:current.token)
    _ = await iterator.next()
    try FileManager.default.removeItem(at:alias); try FileManager.default.createSymbolicLink(at:alias,withDestinationURL:other)
    await #expect(throws:CommandError.self) { try await session.save() }
    #expect(await session.state().dirty); #expect(try Data(contentsOf:url) == original); #expect(try Data(contentsOf:other) == original)
    _ = try await session.discard(); _ = await iterator.next()
    await store.releaseLibraryOwner(owner)
    #expect(await iterator.next() == nil)
}

@Test func libraryEditingGeneratedPadIdentitiesFollowFreshSlotsAndRepeatDeterministically() async throws {
    let url = try editingLibraryURL(),directory = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at:directory) }
    let store = DocumentStore(),owner = DocumentStore.Owner.make(),session = try await store.library(at:url,for:owner),initial = await session.current
    let id = initial.document.order[0],shape = PadShape(shape:2,sizeX:1000,sizeY:2000)
    let pad = Pad(header:.init(layer:PcbLayer(0x01000001)),designator:"1",x:100,y:200,top:shape,middle:shape,bottom:shape,holeSize:0,rotation:0,plated:true,stackMode:0)
    let edit = LibraryEdit.insertObject(id,.pad(pad))
    _ = try await session.apply([edit],base:initial.token)
    let firstModel = await session.current.document,firstSlot = try #require(firstModel.items[id]!.board!.pads.ids.first(where: { _ in true })).slot
    let first = directory.appending(path:"First.PcbLib"); try await session.save(to:first)
    _ = try await session.undo()
    _ = try await session.apply([edit],base:await session.current.token)
    let secondModel = await session.current.document,secondSlot = try #require(secondModel.items[id]!.board!.pads.ids.first(where: { _ in true })).slot
    #expect(secondSlot > firstSlot)
    let second = directory.appending(path:"Second.PcbLib"); try await session.save(to:second)
    let a = try CompoundFile(data:Data(contentsOf:first)),b = try CompoundFile(data:Data(contentsOf:second))
    for path in ["Footprint/PrimitiveGuids/Data","Footprint/UniqueIDPrimitiveInformation/Data"] {
        let x = try #require(a.stream(path)),y = try #require(b.stream(path)); #expect(Data(a.bytes(of:x)) != Data(b.bytes(of:y)))
    }
    let stable = await session.current,padID = try #require(stable.document.items[id]!.board!.pads.ids.first(where: { _ in true }))
    let noOp = LibraryEdit.move(id,[.pad(padID)],dx:0,dy:0)
    #expect(await session.capability([noOp],base:stable.token) == nil)
    try await session.save(); let before = try Data(contentsOf:url)
    #expect(await session.capability([noOp],base:stable.token) == nil)
    #expect(await session.capability([noOp],base:stable.token) == nil)
    try await session.save(); #expect(try Data(contentsOf:url) == before)
    await store.releaseLibraryOwner(owner)
}

private struct LibraryLegacyTouch: Command {
    func apply(to document: Board) -> Board { document }
}
@Test func libraryEditingDoesNotChangeLegacyGeometrySessionPublicationDefaults() async throws {
    let session = DocumentSession(Board()),initial = await session.current
    let result = try await session.apply(.init("Touch",base:initial.token,commands:[LibraryLegacyTouch()]))
    #expect(result.version != initial.token); #expect(result.changes == ChangeSet()); #expect(await session.isDirty)
}
@Test func libraryEditingViewersRetainStorageAndDiagnosticInformation() async throws {
    let original = try CompoundFile(data:LibraryFixture.schematic()),stream = try #require(original.stream("Symbol/Data"))
    var bytes = Data(original.bytes(of:stream))
    let length = bytes.withUnsafeBytes { Int($0.loadUnaligned(as:UInt32.self).littleEndian & 0xFFFFFF) }
    let body = Data("|RECORD=1|LIBREFERENCE=Symbol|PARTCOUNT=invalid\0".utf8)
    var size = UInt32(body.count).littleEndian
    let prefix = withUnsafeBytes(of:&size) { Data($0) }
    bytes.replaceSubrange(0..<length+4,with:prefix+body)
    let damagedURL = try editingLibraryURL(original.rebuilt(changing:["Symbol/Data":bytes]),ext:"SchLib")
    defer { try? FileManager.default.removeItem(at:damagedURL.deletingLastPathComponent()) }
    let damaged = try await ProjectSession.open(document:damagedURL,store:DocumentStore())
    let items = try await damaged.libraryItems(at:damagedURL.path)
    #expect(items[0].storage == "Symbol"); #expect(items[0].issue != nil)
    await damaged.close()
    // PinPackageLength is read (editor-ux F6); PinMiscData is still only retained, and reported.
    let url = try editingLibraryURL(original.rebuilt(changing:["Symbol/PinMiscData":Data([1,2,3])]),ext:"SchLib")
    defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let project = try await ProjectSession.open(document:url,store:DocumentStore())
    let scene = try await project.libraryScene(at:url.path,item:"Symbol")
    #expect(scene.problems.contains { $0.lowercased().contains("pinmiscdata") })
    #expect(!scene.problems.contains { $0.lowercased().contains("pinpackagelength") || $0.lowercased().contains("pintextdata") })
    await project.close()
}

@Test func libraryEditingOwnedLargeBaselineRejectsExternalRewriteAndShrinkButExportsCorrectRecovery() async throws {
    let opaque = Data(repeating:0xAB,count:2*1024*1024)
    let original = try CompoundFile(data:LibraryFixture.pcb()).rebuilt(changing:["LargeUnknown":opaque]),url = try editingLibraryURL(original),directory = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at:directory) }
    let inode = try FileManager.default.attributesOfItem(atPath:url.path)[.systemFileNumber] as? NSNumber
    let store = DocumentStore(),owner = DocumentStore.Owner.make(),session = try await store.library(at:url,for:owner),before = await session.current
    let id = before.document.order[0],track = Array(before.document.items[id]!.board!.tracks.ids)[0]
    _ = try await session.apply([.move(id,[.track(track)],dx:9,dy:13)],base:before.token)
    let edited = await session.current
    let writer = try FileHandle(forWritingTo:url); defer { try? writer.close() }
    for size in [original.count,512] {
        try writer.seek(toOffset:0); try writer.write(contentsOf:Data(repeating:0xCD,count:size)); try writer.truncate(atOffset:UInt64(size))
        #expect((try FileManager.default.attributesOfItem(atPath:url.path)[.systemFileNumber] as? NSNumber) == inode)
        await #expect(throws:CommandError.self) { try await session.save() }
        #expect(await session.current.token == edited.token); #expect(await session.state().dirty)
        let copy = directory.appending(path:"Recovery-\(size).PcbLib")
        try await session.save(to:copy)
        let file = try CompoundFile(contentsOf:copy),large = try #require(file.stream("LargeUnknown")),future = try #require(file.stream("FutureRoot"))
        #expect(Data(file.bytes(of:large)) == opaque); #expect(Data(file.bytes(of:future)) == Data([9,8,7,6]))
        let reopened = try await PcbLibrary(contentsOf:copy).footprint(named:"Footprint")
        #expect(reopened.board.tracks[Array(reopened.board.tracks.ids)[0]]!.startX == 19)
        #expect(reopened.board.tracks[Array(reopened.board.tracks.ids)[0]]!.startY == 33)
    }
    await store.releaseLibraryOwner(owner)
}
@Test func libraryEditingSavePreservesPosixModeAndReadOnlyWorkHasCopyRecovery() async throws {
    let url = try editingLibraryURL(),directory = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at:directory) }
    try FileManager.default.setAttributes([.posixPermissions:0o640],ofItemAtPath:url.path)
    let store = DocumentStore(),owner = DocumentStore.Owner.make(),session = try await store.library(at:url,for:owner),before = await session.current
    let id = before.document.order[0],track = Array(before.document.items[id]!.board!.tracks.ids)[0]
    let move = LibraryEdit.move(id,[.track(track)],dx:1,dy:2)
    _ = try await session.apply([move],base:before.token); try await session.save()
    #expect((try FileManager.default.attributesOfItem(atPath:url.path)[.posixPermissions] as? NSNumber)?.intValue == 0o640)
    _ = try await session.apply([move],base:await session.current.token)
    let original = try Data(contentsOf:url)
    try FileManager.default.setAttributes([.posixPermissions:0o444],ofItemAtPath:url.path)
    await #expect(throws:CommandError.self) { try await session.save() }
    #expect(try Data(contentsOf:url) == original); #expect(await session.state().dirty)
    let recovery = directory.appending(path:"WritableRecovery.PcbLib"); try await session.save(to:recovery)
    #expect(((try FileManager.default.attributesOfItem(atPath:recovery.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o200 != 0)
    await store.releaseLibraryOwner(owner)
}
@Test func libraryEditingCompletedCloseEvictsAndSameStoreReopensEditableSession() async throws {
    let url = try editingLibraryURL(); defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let store = DocumentStore(),firstOwner = DocumentStore.Owner.make(),first = try await store.library(at:url,for:firstOwner)
    let token = try await first.reserveClose(); try await first.completeClose(token)
    await store.releaseLibraryOwner(firstOwner)
    let nextOwner = DocumentStore.Owner.make(),next = try await store.library(at:url,for:nextOwner)
    #expect(first !== next)
    let current = await next.current,id = current.document.order[0],track = Array(current.document.items[id]!.board!.tracks.ids)[0]
    _ = try await next.apply([.move(id,[.track(track)],dx:1,dy:2)],base:current.token)
    #expect(await next.state().dirty)
    await store.releaseLibraryOwner(nextOwner)
}

private func libraryEditingDamagedNeighborFixture(trailingBytes: Bool) throws -> Data {
    func word(_ value: UInt32) -> Data { var value = value.littleEndian; return withUnsafeBytes(of:&value) { Data($0) } }
    func name(_ text: String) -> Data { let bytes = Data(text.utf8); return word(UInt32(bytes.count+1))+Data([UInt8(bytes.count)])+bytes }
    func properties(_ text: String) -> Data { let bytes = Data(text.utf8)+Data([0]); return word(UInt32(bytes.count))+bytes }
    let file = try CompoundFile(data:LibraryFixture.pcb()),directoryStream = try #require(file.stream("Library/Data")),directory = Data(file.bytes(of:directoryStream))
    let settingsEnd = directory.withUnsafeBytes { Int($0.loadUnaligned(as:UInt32.self).littleEndian & 0xFFFFFF)+4 }
    var changes: [String:Data?] = ["Library/Data":Data(directory.prefix(settingsEnd))+word(2)+name("Footprint")+name("Damaged")]
    for stream in file.streams where stream.path.hasPrefix("Footprint/") {
        let path = "Damaged/"+stream.path.dropFirst("Footprint/".count)
        changes[path] = Data(file.bytes(of:stream))
    }
    let source = try #require(file.stream("Footprint/Data")),data = Data(file.bytes(of:source))
    let nameEnd = data.withUnsafeBytes { Int($0.loadUnaligned(as:UInt32.self).littleEndian)+4 }
    changes["Damaged/Data"] = name("Damaged")+data.dropFirst(nameEnd)+(trailingBytes ? Data([0]) : Data())
    changes["Damaged/Header"] = word(trailingBytes ? 2 : 99)
    changes["Damaged/Parameters"] = properties("|PATTERN=Damaged|DESCRIPTION=fixture|HEIGHT=0mil|OPAQUE_PARAMETER=retained")
    changes["Damaged/NeighborOpaque"] = Data([0xAB,0xCD,0xEF,1,2,3])
    changes["Library/ComponentParamsTOC/Data"] = properties("Name=Footprint|Pad Count=0|Height=0|Description=fixture\r\nName=Damaged|Pad Count=0|Height=0|Description=fixture\r\n")
    return try file.rebuilt(changing:changes)
}
private func libraryEditingNeighborStreams(_ file: CompoundFile) -> [String:Data] {
    Dictionary(uniqueKeysWithValues:file.streams.filter { $0.path.hasPrefix("Damaged/") }.map { ($0.path,Data(file.bytes(of:$0))) })
}
@Test func libraryEditingHealthyChangesPersistWhileUntouchedMalformedNeighborStaysByteExact() async throws {
    for trailing in [false,true] {
        let data = try libraryEditingDamagedNeighborFixture(trailingBytes:trailing),original = try CompoundFile(data:data),unchanged = libraryEditingNeighborStreams(original)
        let url = try editingLibraryURL(data),directory = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at:directory) }
        let store = DocumentStore(),owner = DocumentStore.Owner.make(),session = try await store.library(at:url,for:owner),before = await session.current
        let healthy = try #require(before.document.order.first { before.document.items[$0]!.name == "Footprint" }),damaged = try #require(before.document.order.first { before.document.items[$0]!.name == "Damaged" })
        let track = Array(before.document.items[healthy]!.board!.tracks.ids)[0],badTrack = Array(before.document.items[damaged]!.board!.tracks.ids)[0]
        #expect(!before.document.items[damaged]!.problems.isEmpty)
        let move = LibraryEdit.move(healthy,[.track(track)],dx:7,dy:11)
        #expect(await session.capability([move],base:before.token) == nil)
        _ = try await session.apply([move],base:before.token)
        let edited = await session.current.token,badEdit = LibraryEdit.delete(damaged,[.track(badTrack)])
        #expect(await session.capability([badEdit],base:edited) != nil)
        await #expect(throws:CommandError.self) { try await session.apply([badEdit],base:edited) }
        #expect(await session.current.token == edited)
        let badMove = LibraryEdit.move(damaged,[.track(badTrack)],dx:1,dy:2)
        #expect(await session.capability([badMove],base:edited) != nil)
        await #expect(throws:CommandError.self) { try await session.apply([badMove],base:edited) }
        #expect(await session.current.token == edited)
        let copy = directory.appending(path:trailing ? "TrailingRecovery.PcbLib" : "StaleHeaderRecovery.PcbLib")
        try await session.save(to:copy)
        #expect(libraryEditingNeighborStreams(try CompoundFile(contentsOf:copy)) == unchanged)
        try await session.save(); #expect(!(await session.state().dirty))
        #expect(libraryEditingNeighborStreams(try CompoundFile(contentsOf:url)) == unchanged)
        let reopened = try await PcbLibrary(contentsOf:url).footprint(named:"Footprint")
        #expect(reopened.board.tracks[Array(reopened.board.tracks.ids)[0]]!.startX == 17)
        let bad = try await PcbLibrary(contentsOf:url).footprint(named:"Damaged")
        #expect(bad.board.tracks.count == 1); #expect(!bad.problems.isEmpty)
        await store.releaseLibraryOwner(owner)
        let nextOwner = DocumentStore.Owner.make(),fresh = try await store.library(at:url,for:nextOwner)
        #expect((await fresh.current.document).order.count == 2); #expect(!(await fresh.state().dirty))
        await store.releaseLibraryOwner(nextOwner)
        // The unchanged-item fast path proves all owned bytes; it cannot hide changed or extra opaque streams.
        let archive = try await EditableLibraryArchive(data:data,kind:.pcb),model = archive.original,id = model.order[0],sourceTrack = Array(model.items[id]!.board!.tracks.ids)[0]
        let changed = try LibraryEdit.move(id,[.track(sourceTrack)],dx:1,dy:2).apply(to:model),good = try CompoundFile(data:archive.preservingData(changed))
        try await archive.verify(good.data,against:changed)
        for edits: [String:Data?] in [["Damaged/NeighborOpaque":Data([9])],["Damaged/UnexpectedStream":Data([8])],["Damaged/NeighborOpaque":nil]] {
            let tampered = try good.rebuilt(changing:edits)
            await #expect(throws:LibraryError.self) { try await archive.verify(tampered,against:changed) }
        }
    }
}
@Test func libraryEditingViaInsertUndoRedoSaveAndDeleteRestoreTheFile() async throws {
    let original = LibraryFixture.pcb(), url = try editingLibraryURL(original); defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let store = DocumentStore(),owner = DocumentStore.Owner.make(),session = try await store.library(at:url,for:owner),current = await session.current
    let id = current.document.order[0], via = Via.altiumDefault(x:100_000,y:200_000)
    let added = try await session.apply([.insertObject(id,.via(via))],base:current.token)
    #expect(added.changes.added.contains { $0.kind == "via" })
    _ = try await session.undo(); #expect(!(await session.state().dirty))
    _ = try await session.redo(); #expect(await session.state().dirty)
    try await session.save()
    let saved = try await PcbLibrary(contentsOf:url).footprint(named:"Footprint").board
    #expect(saved.vias.ids.compactMap { saved.vias[$0] } == [via])
    let edited = await session.current, viaID = try #require(edited.document.items[id]?.board.flatMap { Array($0.vias.ids).first })
    _ = try await session.apply([.delete(id,[.via(viaID)])],base:edited.token)
    try await session.save()
    func streams(_ data: Data) throws -> [String:Data] { let file = try CompoundFile(data:data); return Dictionary(uniqueKeysWithValues:file.streams.map { ($0.path,file.bytes(of:$0)) }) }
    #expect(try streams(Data(contentsOf:url)) == streams(original))
    await store.releaseLibraryOwner(owner)
}
/// Editor-ux F13: a footprint's 3D input carries its body (the saved STEP metadata), the library's embedded model and a board
/// around the footprint, so the 3D loader shows the body (its envelope until the model is read) on a 1.6 mm board.
@Test func aFootprintsThreeDInputHasItsBodyModelAndBoard() async throws {
    let url = try editingLibraryURL(LibraryFixture.pcb(body:true)); defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let store = DocumentStore(),owner = DocumentStore.Owner.make(),session = try await store.library(at:url,for:owner),current = await session.current
    let id = current.document.order[0], board = try #require(current.document.items[id]?.board)
    #expect(board.bodies.count == 1)
    let input = await session.input3D(id,board:board)
    let body = try #require(input.parameters.bodies[0])
    #expect(body.modelType == 1 && body.modelID == "{F13}" && body.placement != nil && body.projection == 0)
    #expect(try input.stepPayload.get()("{F13}").starts(with:Data("ISO-10303-21;".utf8)))
    #expect(input.parameters.outline.count == 4 && input.parameters.stack.filter { $0.kind == .signal }.count == 2)
    let scene = PCB3DScene.bare(board:board,parameters:input.parameters)
    #expect(scene.bodyCount == 1 && abs(scene.thicknessMillimetres-1.6) < 0.001)
    #expect(!scene.issues.contains { $0.contains("outline unavailable") || $0.contains("stack unavailable") })
    await store.releaseLibraryOwner(owner)
}

@Test func compilerHeldLibraryCloseReservesLastEditorAndLastProject() async throws {
    let url = try editingLibraryURL()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let store = DocumentStore(), editor = DocumentStore.Owner.make()
    let project = try await ProjectSession.open(document: url, store: store)
    let session = try await project.library(at: url.path)
    #expect(try await store.library(at: url, for: editor) === session)
    let initial = await session.current, item = initial.document.order[0]
    let track = Array(initial.document.items[item]!.board!.tracks.ids)[0]
    let move = LibraryEdit.move(item, [.track(track)], dx: 100, dy: 200)
    _ = try await session.apply([move], base: initial.token)
    let canceled = try await store.prepareLibraryClose(owners: [editor])
    #expect(canceled.items.count == 1 && canceled.items.first?.state.dirty == true)
    await store.cancelLibraryClose(canceled)
    #expect(await session.state().dirty)
    let tab = try await store.prepareLibraryClose(owners: [editor])
    try await store.discardLibraryClose(tab, session: session)
    try await store.commitLibraryClose(tab)
    // A compiler keeps the canonical session usable after the last editor closes.
    _ = try await session.apply([move], base: await session.current.token)
    let window = try await store.prepareLibraryClose(owners: [], sheetOwners: [project.owner])
    #expect(window.items.count == 1 && window.items.first?.state.dirty == true)
    await store.cancelLibraryClose(window)
    #expect(await session.state().dirty)
    let quit = try await store.prepareLibraryClose(owners: [], sheetOwners: [project.owner])
    try await store.saveLibraryClose(quit, session: session)
    try await store.commitLibraryClose(quit)
    #expect(!(await session.state().dirty))
    let reopened = try await PcbLibrary(contentsOf: url).footprint(named: "Footprint").board
    let reopenedTrack = reopened.tracks[Array(reopened.tracks.ids)[0]]!
    let originalTrack = initial.document.items[item]!.board!.tracks[track]!
    #expect(reopenedTrack.startX == originalTrack.startX + 100 && reopenedTrack.startY == originalTrack.startY + 200)
    await project.close()
}

@Test func libraryPinParameterTransactionsSaveReopenAndUndoToOriginalBytes() async throws {
    let bytes = LibraryFixture.schematic(), url = try editingLibraryURL(bytes, ext: "SchLib")
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let store = DocumentStore(), owner = DocumentStore.Owner.make(), session = try await store.library(at: url, for: owner)
    let state = await session.state(), item = state.library.order[0], sheet = try #require(state.library.items[item]?.schematic)
    let parameterID = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .parameter })
    var retained = try #require(sheet.nodes[parameterID]); let pin = try #require(retained.parent)
    retained.content = .text("edited"); retained.properties["TEXT"] = "edited"
    var added = SchematicNode.altiumDefault(.parameter); added.parent = pin; added.properties["NAME"] = "Added"; added.properties["TEXT"] = "new"; added.content = .text("new")
    _ = try await session.apply([.replaceObject(item, .node(parameterID), .node(retained)), .insertObject(item, .node(added))], base: state.version, label: "Pin parameters")
    #expect(await session.state().undoCount == 1)
    try await session.save()
    let reopened = try SchematicLibrary(data: Data(contentsOf: url)).symbol(named: "Symbol", preservingRoot: true).schematic
    let parameters = reopened.drawingOrder.compactMap { reopened.nodes[$0] }.filter { $0.record == .parameter }
    #expect(parameters.map(\.content) == [.text("edited"), .text("new")])
    #expect(parameters.allSatisfy { $0.parent.flatMap { reopened.nodes[$0]?.record } == .pin })
    let edited = await session.state(), current = try #require(edited.library.items[item]?.schematic)
    let ids = current.drawingOrder.filter { current.nodes[$0]?.parent == pin && current.nodes[$0]?.record == .parameter }
    _ = try await session.apply(ids.map { .delete(item, [.node($0)]) }, base: edited.version, label: "Remove parameters")
    #expect(await session.state().undoCount == 2)
    try await session.save()
    #expect(try SchematicLibrary(data: Data(contentsOf: url)).symbol(named: "Symbol", preservingRoot: true).schematic.drawingOrder.count == sheet.drawingOrder.count)
    _ = try await session.undo(); _ = try await session.undo()
    #expect(await session.state().undoCount == 0)
    try await session.save()
    #expect(try Data(contentsOf: url) == bytes)
    await store.releaseLibraryOwner(owner)
}

/// A no-op edit of a never-loaded item (a rename to its own name) and a change followed by its undoing edit equal their base.
@Test func aLazyLibraryNoOpAndChangeBackEditsStayClean() async throws {
    let url = try editingLibraryURL()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let store = DocumentStore(), owner = DocumentStore.Owner.make(), session = try await store.library(at: url, for: owner, lazily: true)
    let start = await session.current, id = start.document.order[0], name = try #require(start.document.items[id]).name
    let same = try await session.apply([.rename(id, name)], base: start.token, label: "Rename")
    let afterSame = await session.state()
    #expect(same.version == start.token && afterSame.version == start.token && !afterSame.dirty)
    let changed = try await session.apply([.rename(id, "Changed")], base: start.token, label: "Rename")
    #expect(await session.state().dirty)
    _ = try await session.apply([.rename(id, name)], base: changed.version, label: "Rename back")
    #expect(await session.state().dirty == false)
    #expect(await session.current.document.hasSameContent(as: start.document))
    await store.releaseLibraryOwner(owner)
}

/// A library tab's lazy open: edits load the stubs they touch in their own transaction, undo returns to the clean stubs.
@Test func aLazyLibraryRenamesAndRemovesNeverLoadedItemsAndUndoesToClean() async throws {
    let archive = try await EditableLibraryArchive(data: LibraryFixture.pcb(), kind: .pcb)
    var model = archive.original
    for name in ["Second", "Third"] { model = try LibraryEdit.add(archive.newItem(named: name, in: model)).apply(to: model) }
    let bytes = try archive.preservingData(model), url = try editingLibraryURL(bytes)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let store = DocumentStore(), owner = DocumentStore.Owner.make(), session = try await store.library(at: url, for: owner, lazily: true)
    let start = await session.current, ids = start.document.order
    #expect(ids.allSatisfy { start.document.items[$0]?.isLoaded == false })
    let shown = try await session.loadedItem(ids[1])
    let token = await session.current.token
    #expect(shown.isLoaded && shown.board != nil && token == start.token)
    _ = try await session.apply([.rename(ids[0], "Renamed")], base: start.token, label: "Rename")
    let renamed = await session.current
    #expect(renamed.document.items[ids[0]]?.isLoaded == true && renamed.document.items[ids[1]]?.isLoaded == false)
    _ = try await session.apply([.remove(ids[2])], base: renamed.token, label: "Remove")
    #expect(await session.state().undoCount == 2)
    try await session.save()
    let saved = try await EditableLibraryArchive(data: Data(contentsOf: url), kind: .pcb)
    #expect(saved.original.order.map { saved.original.items[$0]!.name } == ["Renamed", "Second"])
    _ = try await session.undo(); _ = try await session.undo()
    #expect(await session.current.document.hasSameContent(as: start.document))
    try await session.save()
    #expect(try Data(contentsOf: url) == bytes)
    #expect(await session.state().dirty == false)
    await store.releaseLibraryOwner(owner)
}
