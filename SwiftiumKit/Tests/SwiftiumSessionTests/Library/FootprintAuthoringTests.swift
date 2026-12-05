import Foundation
import Testing
import AltiumContainer
import SwiftiumModel
import SwiftiumDerived
import SwiftiumTestSupport
@testable import AltiumFormats
@testable import SwiftiumSession

@Suite struct FootprintAuthoringTests {
    private func folder() throws -> URL {
        let root = Corpus.package
        let url = root.appending(path:".build/a4-footprint-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:url,withIntermediateDirectories:true); return url
    }
    @Test func footprintPropertiesAndSTEPBodyRoundTripUndoAnd3DInput() async throws {
        let directory = try folder(),url = directory.appending(path:"Parts.PcbLib")
        defer { try? FileManager.default.removeItem(at:directory) }
        try await LibraryFile.create(at:url)
        let source = Corpus.root.appending(path:"ti-tmds62levm/3d/PROC181E1-1_BRD.step")
        guard FileManager.default.fileExists(atPath:source.path) else { try Test.cancel("STEP corpus unavailable") }
        let sourceBytes = try Data(contentsOf:source)
        let store = DocumentStore(),owner = DocumentStore.Owner.make(),session = try await store.library(at:url,for:owner)
        let original = try Data(contentsOf:url),first = await session.current,id = first.document.order[0]
        let props = FootprintProperties(name:"Authored",description:"Embedded resistor",height:1_250_000)
        _ = try await session.apply([.footprint(id,.properties(props))],base:first.token)
        let placement = FootprintBodyPlacement(x:1_000_000,y:-2_000_000,standoff:100_000,rotation:90,rotationX:180,rotationY:0,rotationZ:45)
        _ = try await session.apply([.footprint(id,try FootprintAuthoring.linkSTEP(contentsOf:source,placement:placement))],base:await session.current.token)
        let current = await session.current,item = current.document.items[id]!,slot = try #require(item.stepBodies.keys.first)
        #expect(await session.state().undoCount == 2)
        let input = await session.input3D(id,board:try #require(item.board))
        #expect(input.parameters.bodies[slot]?.placement?.xTicks == placement.x)
        #expect(try input.stepPayload.get()(item.stepBodies[slot]!.modelID) == sourceBytes)
        try await session.save()
        let reopened = try await EditableLibraryArchive(data:Data(contentsOf:url),kind:.pcb)
        let saved = reopened.original.items[reopened.original.order[0]]!
        #expect(saved.name == props.name && saved.description == props.description && saved.height == props.height)
        #expect(saved.stepBodies[0]?.placement == placement)
        let embedded = try EmbeddedPCBModels(container:reopened.container,storage:"Library/Models")
        #expect(try embedded.stepPayload(modelID:try #require(saved.stepBodies[0]?.modelID)) == sourceBytes)
        let metadata = try libraryStream(reopened.container,"Library/Models/Data")
        let text = String(decoding:metadata.dropFirst(4),as:UTF8.self)
        #expect(text.hasPrefix("EMBED=TRUE|MODELSOURCE=Undefined|ID={"))
        #expect(text.contains("|ROTX=180.000|ROTY=0.000|ROTZ=45.000|DZ=100000|CHECKSUM="))
        let summary = String(decoding:try libraryStream(reopened.container,"Library/ComponentParamsTOC/Data").dropFirst(4),as:UTF8.self)
        #expect(summary.contains("Height=125"))
        _ = try await session.apply([.footprint(id,.placement(slot,.init(x:3_000_000,standoff:200_000,rotation:180)))],base:await session.current.token)
        try await session.save()
        _ = try await session.apply([.footprint(id,.removeBody(slot))],base:await session.current.token)
        #expect(await session.current.document.items[id]?.board?.bodies.count == 0)
        try await session.save()
        _ = try await session.undo(); _ = try await session.undo()
        try await session.save()
        _ = try await session.undo(); _ = try await session.undo()
        try await session.save()
        #expect(try Data(contentsOf:url) == original)
        #expect(try Data(contentsOf:source) == sourceBytes)
        await store.releaseLibraryOwner(owner)
    }
    @Test func footprintImportedBodyPlacementRemovalAndOpaqueBytes() async throws {
        let archive = try await EditableLibraryArchive(data:LibraryFixture.pcb(body:true),kind:.pcb)
        let id = archive.original.order[0],before = archive.original.items[id]!,body = try #require(before.stepBodies[0])
        var model = try LibraryEdit.footprint(id,.placement(0,.init(x:200_000,y:300_000,standoff:40_000,rotation:90))).apply(to:archive.original)
        var data = try archive.preservingData(model)
        try await archive.verify(data,against:model)
        #expect(try EmbeddedPCBModels(container:CompoundFile(data:data),storage:"Library/Models").stepPayload(modelID:body.modelID).starts(with:Data("ISO-10303-21;".utf8)))
        model = try LibraryEdit.footprint(id,.removeBody(0)).apply(to:model)
        data = try archive.preservingData(model)
        try await archive.verify(data,against:model)
        #expect(try await PcbLibrary(data:data).footprint(named:before.name).board.bodies.count == 0)
        #expect(try CompoundFile(data:data).stream("FutureRoot").map { Data(try CompoundFile(data:data).bytes(of:$0)) } == Data([9,8,7,6]))
    }
    private func outline(_ item: EditableLibraryItem?,_ slot: UInt32) throws -> [[Int64]] {
        let board = try #require(item?.board), id = try #require(ComponentBodyID(board.document,slot)), row = try #require(board.bodies[id])
        return board.contours[row.contours.lowerBound].map { [$0.x.whole,$0.y.whole] }
    }
    /// DF-119: a stored body's contour follows its move (turned about the body origin); the writer rewrites the record's points.
    @Test func movingAStoredBodyMovesItsContourAndSaveVerifies() async throws {
        let archive = try await EditableLibraryArchive(data:LibraryFixture.pcb(body:true),kind:.pcb)
        let id = archive.original.order[0]
        var model = try LibraryEdit.footprint(id,.placement(0,.init(x:200_000,y:300_000,standoff:40_000,rotation:90))).apply(to:archive.original)
        #expect(try outline(model.items[id],0) == [[200_000,300_000],[200_000,700_000],[-200_000,700_000],[-200_000,300_000]])
        model = try LibraryEdit.footprint(id,.placement(0,.init(x:400_000,y:300_000,standoff:40_000,rotation:0))).apply(to:model)
        #expect(try outline(model.items[id],0) == [[400_000,300_000],[800_000,300_000],[800_000,700_000],[400_000,700_000]])
        let data = try archive.preservingData(model)
        try await archive.verify(data,against:model)
        let reopened = try await EditableLibraryArchive(data:data,kind:.pcb)
        #expect(try outline(reopened.original.items[reopened.original.order[0]],0) == outline(model.items[id],0))
    }
    @Test func movingACopiedBodyMovesItsContourAndSaveVerifies() async throws {
        let archive = try await EditableLibraryArchive(data:LibraryFixture.pcb(body:true),kind:.pcb)
        var model = archive.original
        let source = model.order[0]
        let copy = try await archive.copyItem(source,in:model)
        model = try LibraryEdit.add(archive.copiedItem(copy,in:model)).apply(to:model)
        let id = model.order.last!, slot = try #require(model.items[id]?.stepBodies.keys.first)
        model = try LibraryEdit.footprint(id,.placement(slot,.init(x:400_000,y:300_000,standoff:40_000,rotation:90))).apply(to:model)
        #expect(try outline(model.items[id],slot) == [[400_000,300_000],[400_000,700_000],[0,700_000],[0,300_000]])
        let data = try archive.preservingData(model)
        try await archive.verify(data,against:model)
    }
    /// DF-119: a placement carrying a re-measured outline (an X/Y tilt change) replaces the contour; save writes it and undo
    /// restores the stored one.
    @Test func retiltWithAMeasuredOutlineReplacesTheContourAndUndoRestoresIt() async throws {
        let directory = try folder(),url = directory.appending(path:"Parts.PcbLib")
        defer { try? FileManager.default.removeItem(at:directory) }
        try LibraryFixture.pcb(body:true).write(to:url)
        let store = DocumentStore(),owner = DocumentStore.Owner.make(),session = try await store.library(at:url,for:owner)
        let original = try Data(contentsOf:url),first = await session.current,id = first.document.order[0],item = try #require(first.document.items[id])
        let before = try outline(item,0), tilted = FootprintBodyPlacement(x:100_000,rotationX:90)
        #expect(FootprintEdit.placement(0,tilted).retilts(item) == 0)
        #expect(FootprintEdit.placement(0,.init(x:100_000)).retilts(item) == nil)
        #expect(FootprintEdit.placement(0,tilted,outlineRect:[0,0,1,1]).retilts(item) == nil)
        #expect(await session.stepPayload(id,slot:0)?.starts(with:Data("ISO-10303-21;".utf8)) == true)
        _ = try await session.apply([.footprint(id,.placement(0,tilted,outlineRect:[-10_000,-20_000,30_000,40_000]))],base:first.token)
        let placed = [[90_000,-20_000],[130_000,-20_000],[130_000,40_000],[90_000,40_000]] as [[Int64]]
        #expect(try outline(await session.current.document.items[id],0) == placed)
        #expect(await session.current.document.items[id]?.stepBodies[0]?.outlineRect == [-10_000,-20_000,30_000,40_000])
        try await session.save()
        let reopened = try await EditableLibraryArchive(data:Data(contentsOf:url),kind:.pcb)
        #expect(try outline(reopened.original.items[reopened.original.order[0]],0) == placed)
        _ = try await session.undo()
        #expect(try outline(await session.current.document.items[id],0) == before)
        try await session.save()
        #expect(try Data(contentsOf:url) == original)
        await store.releaseLibraryOwner(owner)
    }
    /// DF-119: a body linked and saved is a stored record afterwards; moving it later writes the moved contour.
    @Test func aNewBodySavedThenMovedWritesItsMovedContour() async throws {
        let directory = try folder(),url = directory.appending(path:"Parts.PcbLib")
        defer { try? FileManager.default.removeItem(at:directory) }
        try await LibraryFile.create(at:url)
        let store = DocumentStore(),owner = DocumentStore.Owner.make(),session = try await store.library(at:url,for:owner)
        let id = await session.current.document.order[0]
        let step = Data("ISO-10303-21;\nHEADER;\nENDSEC;\nDATA;\nENDSEC;\nEND-ISO-10303-21;\n".utf8)
        _ = try await session.apply([.footprint(id,.linkSTEP(.init(modelID:"{"+UUID().uuidString+"}",name:"box.step",step:step)))],base:await session.current.token)
        try await session.save()
        let slot = try #require(await session.current.document.items[id]?.stepBodies.keys.first)
        _ = try await session.apply([.footprint(id,.placement(slot,.init(x:1_000_000,y:500_000)))],base:await session.current.token)
        let moved = [[500_000,0],[1_500_000,0],[1_500_000,1_000_000],[500_000,1_000_000]] as [[Int64]]
        #expect(try outline(await session.current.document.items[id],slot) == moved)
        try await session.save()
        let reopened = try await EditableLibraryArchive(data:Data(contentsOf:url),kind:.pcb)
        let saved = try #require(reopened.original.items[reopened.original.order[0]])
        let savedSlot = try #require(saved.stepBodies.keys.first)
        #expect(try outline(saved,savedSlot) == moved)
        await store.releaseLibraryOwner(owner)
    }
    @Test func footprintRejectsInvalidPayloadHeightAndRotation()async throws {
        let archive = try await EditableLibraryArchive.newLibrary(kind:.pcb),id = archive.original.order[0]
        for action: FootprintEdit in [.properties(.init(name:"Bad",height:-1)),.linkSTEP(.init(modelID:"bad",name:"bad.step",step:Data())),.placement(0,.init(rotation:.nan))] {
            #expect(throws:CommandError.self) { try LibraryEdit.footprint(id,action).apply(to:archive.original) }
        }
    }
    @Test func footprintBodyKeysAndModelOrderMatchNativeCorpus() async throws {
        let url = Corpus.root.appending(path:"bunny-brain/design/bunny_brain_D.PcbLib")
        guard FileManager.default.fileExists(atPath:url.path) else { try Test.cancel("Native model library unavailable") }
        let library = try PcbLibrary(contentsOf:url),native = try EmbeddedPCBModels(container:library.container,storage:"Library/Models")
        #expect(!native.models.isEmpty)
        let metadata = String(decoding:try libraryStream(library.container,"Library/Models/Data").dropFirst(4),as:UTF8.self)
        #expect(metadata.hasPrefix("EMBED=TRUE|MODELSOURCE=Undefined|ID="))
        let archive = try await EditableLibraryArchive.newLibrary(kind:.pcb),id = archive.original.order[0]
        let source = try #require(native.models.first),step = try native.stepPayload(modelID:source.id)
        let body = FootprintSTEPBody(modelID:"{"+UUID().uuidString+"}",name:"Corpus.step",step:step)
        let edited = try LibraryEdit.footprint(id,.linkSTEP(body)).apply(to:archive.original)
        let bytes = try archive.preservingData(edited)
        try await archive.verify(bytes,against:edited)
        let saved = try PcbLibrary(data:bytes),footprint = try await saved.footprint(named:edited.items[id]!.name)
        let stream = try #require(footprint.source.streams.first { stream in stream.records.first.map { stream.bytes[$0.lowerBound] == 12 } == true })
        let raw = stream.bytes.withUnsafeBytes { Data($0[stream.records[0]]) }
        let props = String(decoding:raw.dropFirst(27),as:UTF8.self)
        #expect(props.hasPrefix("|V7_LAYER=MECHANICAL1|NAME= |KIND=0|SUBPOLYINDEX=-1|UNIONINDEX=0|ARCRESOLUTION=0.5mil|ISSHAPEBASED=FALSE|CAVITYHEIGHT=0mil|STANDOFFHEIGHT="))
        #expect(props.components(separatedBy:"ARCRESOLUTION=").count == 3)
    }
}
