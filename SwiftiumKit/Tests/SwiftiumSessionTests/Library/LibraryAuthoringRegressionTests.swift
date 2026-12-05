import Foundation
import Testing
import AltiumContainer
import SwiftiumModel
import SwiftiumTestSupport
@testable import AltiumFormats
@testable import SwiftiumSession

@Suite struct LibraryAuthoringRegressionTests {
    @Test func binaryPinPasteAndDuplicatePreserveEncodingAndReopen() async throws {
        let file = try CompoundFile(data:LibraryFixture.schematic(unknown:false))
        let data = try file.rebuilt(changing:["Symbol/PinWideText":nil,"Symbol/PinPackageLength":nil])
        let archive = try await EditableLibraryArchive(data:data,kind:.schematic)
        var model = archive.original
        let id = model.order[0], sheet = model.items[id]!.schematic!
        let pin = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .pin })
        for x: Int64 in [2_000_000,4_000_000] {
            let source = try archive.selectionSource(item:id,in:model,objects:[.node(pin)])
            let copy = try LibrarySelection(library:model,item:id,objects:[.node(pin)],source:source)
            model = try copy.placing(in:model,item:id,at:.init(x:x),part:2,displayMode:1).reduce(model) { try $1.apply(to:$0) }
            let saved = try archive.preservingData(model)
            try await archive.verify(saved,against:model)
            let reopened = try SchematicLibrary(data:saved).symbol(named:"Symbol",preservingRoot:true)
            let pins = reopened.schematic.drawingOrder.filter { reopened.schematic.nodes[$0]?.record == .pin }
            let added = try #require(pins.last), node = try #require(reopened.schematic.nodes[added])
            #expect(node.part == 2 && node.displayMode == 1 && node.location.x == x)
            #expect(node.properties["UNIQUEID"] == nil)
            let record = try #require(reopened.schematic.nodes.source(of:added))
            #expect(reopened.streams[Int(record.stream)].data[record.range.lowerBound+3] == 1)
        }
        #expect(model.items[id]!.schematic!.nodes.ids.filter { model.items[id]!.schematic!.nodes[$0]?.record == .pin }.count == 4)
    }

    @Test func copiedItemPrimitiveClipboardUsesRetainedSourceTemplates() async throws {
        let archive = try await EditableLibraryArchive(data:LibraryFixture.pcb(),kind:.pcb)
        var model = archive.original
        let id = model.order[0]
        model = try LibraryEdit.rename(id,"R_AXIAL").apply(to:model)
        let copy = try await archive.copyItem(id,in:model)
        let item = try archive.copiedItem(copy,in:model)
        model = try LibraryEdit.add(item).apply(to:model)
        let copiedID = model.order.last!, board = model.items[copiedID]!.board!
        #expect(item.name == "R_AXIAL Copy")
        let track = try #require(board.tracks.ids.first { _ in true })
        let source = try archive.selectionSource(item:copiedID,in:model,objects:[.track(track)])
        #expect(source.copiedPrimitives[.track(track)] != nil)
        let clipboard = try LibrarySelection(library:model,item:copiedID,objects:[.track(track)],source:source)
        model = try clipboard.placing(in:model,item:copiedID,at:.init(x:2_000_000)).reduce(model) { try $1.apply(to:$0) }
        let saved = try archive.preservingData(model)
        try await archive.verify(saved,against:model)
        let reopened = try await PcbLibrary(data:saved).footprint(named:"R_AXIAL Copy")
        #expect(reopened.board.tracks.count == 2)
    }

    @Test func copiedSymbolPrimitiveClipboardUsesRetainedSourceTemplates() async throws {
        let archive = try await EditableLibraryArchive.newLibrary(kind:.schematic)
        var model = archive.original
        let copy = try await archive.copyItem(model.order[0],in:model)
        let item = try archive.copiedItem(copy,in:model)
        model = try LibraryEdit.add(item).apply(to:model)
        let id = model.order.last!, sheet = item.schematic!
        let text = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .designator })
        let source = try archive.selectionSource(item:id,in:model,objects:[.node(text)])
        #expect(source.copiedPrimitives[.node(text)] != nil)
        let clipboard = try LibrarySelection(library:model,item:id,objects:[.node(text)],source:source)
        model = try clipboard.placing(in:model,item:id,at:.init(x:2_000_000)).reduce(model) { try $1.apply(to:$0) }
        let saved = try archive.preservingData(model)
        try await archive.verify(saved,against:model)
        let reopened = try SchematicLibrary(data:saved).symbol(named:item.name,preservingRoot:true)
        #expect(reopened.schematic.nodes.count == sheet.nodes.count+1)
    }

    @Test func importedSTEPPreviewRetainsNondefaultColorOverrideAndOpacity() async throws {
        let base = try await EditableLibraryArchive(data:LibraryFixture.pcb(body:true),kind:.pcb)
        let original = try #require(base.parsed.footprint(base.original.order[0]))
        let stream = try #require(original.source.streams.first { stream in stream.records.first.map { stream.bytes[$0.lowerBound] == 12 } == true })
        let range = stream.records[0]
        var raw = Data(stream.bytes[range])
        let length = raw.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset:23,as:UInt32.self).littleEndian) }
        let properties = try libraryEditedBlock(Data(raw[23..<27+length]),["BODYPROJECTION":"1","BODYCOLOR3D":"255","BODYOVERRIDECOLOR":"TRUE","BODYOPACITY3D":"0.350"])
        raw.replaceSubrange(23..<27+length,with:properties)
        raw.replaceSubrange(1..<5,with:libraryLE(UInt32(raw.count-5)))
        var bytes = stream.bytes.withUnsafeBytes { Data($0) }
        bytes.replaceSubrange(range,with:raw)
        let archive = try await EditableLibraryArchive(data:base.container.rebuilt(changing:[stream.path:bytes]),kind:.pcb)
        let id = archive.original.order[0]
        let model = try LibraryEdit.footprint(id,.placement(0,.init(x:2_000_000,rotation:90))).apply(to:archive.original)
        let item = model.items[id]!
        let metadata = archive.input3D(id,board:item.board!,parameters:.init(),item:item).parameters.bodies[0]
        #expect(metadata?.projection == 1 && metadata?.colorBGR == 255)
        #expect(metadata?.overrideColor == true && metadata?.opacity == 0.35)
        #expect(metadata?.placement?.xTicks == 2_000_000)
        let saved = try archive.preservingData(model)
        try await archive.verify(saved,against:model)
        let reopened = try await EditableLibraryArchive(data:saved,kind:.pcb)
        let savedID = reopened.original.order[0], savedItem = reopened.original.items[savedID]!
        let preview = reopened.input3D(savedID,board:savedItem.board!,parameters:.init(),item:savedItem).parameters.bodies[0]
        #expect(preview?.projection == 1 && preview?.colorBGR == 255)
        #expect(preview?.overrideColor == true && preview?.opacity == 0.35)
    }

    @Test func importedSTEPPreviewRetainsSideColorAndOpacityThroughPlacementAndCopy() async throws {
        // No kept PcbLib saves a STEP body with projection 1.
        let url = try Corpus.removed("wavenumber-eng_altium_monkey/examples/assets/pcblib/RT_SUPER_C1.PcbLib")
        let archive = try await EditableLibraryArchive(data:Data(contentsOf:url),kind:.pcb)
        let id = try #require(archive.original.order.first { archive.original.items[$0]?.name == "MACHINE_PIN_SOLDERHOLE" })
        let item = archive.original.items[id]!, board = try #require(item.board)
        let savedMetadata = archive.input3D(id,board:board,parameters:.init()).parameters.bodies
        let slot = try #require(item.stepBodies.keys.first), native = try #require(savedMetadata[slot])
        #expect(native.projection == 1)
        let unchanged = archive.input3D(id,board:board,parameters:.init(),item:item).parameters.bodies[slot]
        #expect(unchanged?.projection == native.projection && unchanged?.colorBGR == native.colorBGR)
        #expect(unchanged?.overrideColor == native.overrideColor && unchanged?.opacity == native.opacity)
        let model = try LibraryEdit.footprint(id,.placement(slot,.init(x:2_000_000,rotation:90))).apply(to:archive.original)
        let changed = model.items[id]!
        let preview = archive.input3D(id,board:changed.board!,parameters:.init(),item:changed).parameters.bodies[slot]
        #expect(preview?.projection == 1 && preview?.colorBGR == native.colorBGR)
        #expect(preview?.overrideColor == native.overrideColor && preview?.opacity == native.opacity)
        #expect(preview?.placement?.xTicks == 2_000_000)
        let bytes = try archive.preservingData(model)
        try await archive.verify(bytes,against:model)
        let reopened = try await EditableLibraryArchive(data:bytes,kind:.pcb)
        let reopenedID = try #require(reopened.original.order.first { reopened.original.items[$0]?.name == item.name })
        let reopenedItem = reopened.original.items[reopenedID]!
        let metadata = reopened.input3D(reopenedID,board:reopenedItem.board!,parameters:.init(),item:reopenedItem).parameters.bodies[slot]
        #expect(metadata?.projection == 1 && metadata?.placement?.rotation == 90)
        let destination = try await EditableLibraryArchive.newLibrary(kind:.pcb)
        let copy = try await archive.copyItem(id,in:model)
        let copied = try destination.copiedItem(copy,in:destination.original)
        let copiedPreview = destination.input3D(destination.original.order[0],board:copied.board!,parameters:.init(),item:copied).parameters.bodies[slot]
        #expect(copiedPreview?.projection == 1 && copiedPreview?.colorBGR == native.colorBGR)
    }
    @Test(arguments:[false,true]) func primitiveClipboardPreservesNativeEmbeddedFontBytesAndRefusesConflicts(generated: Bool) async throws {
        let url = Corpus.root.appending(path:"einsy-rambo/design/libraries/3Delight.PcbLib")
        guard FileManager.default.fileExists(atPath:url.path) else { try Test.cancel("Native font library unavailable") }
        let source = try await EditableLibraryArchive(data:Data(contentsOf:url),kind:.pcb)
        let id = try #require(source.original.order.first { source.original.items[$0]?.name == "3POL2.54-RtAngle" })
        let board = try #require(source.original.items[id]?.board)
        var text = try #require(board.texts.ids.first { board.texts[$0]?.kind == 1 })
        var sourceModel = source.original
        if generated {
            var item = sourceModel.items[id]!, edited = board
            text = edited.texts.append(board.texts[text]!)
            item.board = edited; try sourceModel.items.update(id,to:item)
        }
        let snapshot = try source.selectionSource(item:id,in:sourceModel,objects:[.text(text)])
        let fonts = try libraryStream(source.container,"Library/EmbeddedFonts")
        #expect(snapshot.copiedPCBFonts[.text(text)] == fonts)
        let clipboard = try LibrarySelection(library:sourceModel,item:id,objects:[.text(text)],source:snapshot)
        let destination = try await EditableLibraryArchive.newLibrary(kind:.pcb)
        let targetID = destination.original.order[0]
        let model = try clipboard.placing(in:destination.original,item:targetID,at:.init(x:2_000_000)).reduce(destination.original) { try $1.apply(to:$0) }
        let bytes = try destination.preservingData(model), file = try CompoundFile(data:bytes)
        #expect(try libraryStream(file,"Library/EmbeddedFonts") == fonts)
        try await destination.verify(bytes,against:model)
        let reopened = try await PcbLibrary(data:bytes).footprint(named:model.items[targetID]!.name)
        #expect(reopened.board.texts.count == 1)
        #expect(reopened.board.texts.ids.contains { reopened.board.texts[$0]?.font == sourceModel.items[id]?.board?.texts[text]?.font })
        let pastedText = try #require(model.items[targetID]?.board?.texts.ids.first { _ in true })
        let retained = try destination.selectionSource(item:targetID,in:model,objects:[.text(pastedText)])
        #expect(retained.copiedPCBFonts[.text(pastedText)] == fonts)
        let copiedAgain = try LibrarySelection(library:model,item:targetID,objects:[.text(pastedText)],source:retained)
        let next = try await EditableLibraryArchive.newLibrary(kind:.pcb), nextID = next.original.order[0]
        let twice = try copiedAgain.placing(in:next.original,item:nextID,at:.init()).reduce(next.original) { try $1.apply(to:$0) }
        let nextFile = try CompoundFile(data:next.preservingData(twice))
        #expect(try libraryStream(nextFile,"Library/EmbeddedFonts") == fonts)
        let corrupted = try file.rebuilt(changing:["Library/EmbeddedFonts":libraryLE(UInt32(0))])
        await #expect(throws:(any Error).self) { try await destination.verify(corrupted,against:model) }
        var conflicting = fonts; conflicting[conflicting.count-1] ^= 1
        let conflict = try await EditableLibraryArchive(data:destination.container.rebuilt(changing:["Library/EmbeddedFonts":conflicting]),kind:.pcb)
        let conflictID = conflict.original.order[0]
        let rejected = try clipboard.placing(in:conflict.original,item:conflictID,at:.init()).reduce(conflict.original) { try $1.apply(to:$0) }
        #expect(throws:(any Error).self) { try conflict.preservingData(rejected) }
        #expect(try Data(contentsOf:url) == source.container.data)
    }

    /// DF-72: a native shape-based region (text arcs and binary outline) is captured for copying with its record, whose text
    /// outline matches its binary one and follows a moved copy (`PcbRecordCodec.textOutlineCarried`).
    @Test func primitiveClipboardCopiesNativeShapeBasedRegion() async throws {
        let url = Corpus.root.appending(path:"einsy-rambo/design/libraries/3Delight.PcbLib")
        guard FileManager.default.fileExists(atPath:url.path) else { try Test.cancel("Native shape-based region unavailable") }
        let archive = try await EditableLibraryArchive(data:Data(contentsOf:url),kind:.pcb)
        let model = archive.original
        let id = try #require(model.order.first { model.items[$0]?.name == "FIDUCIAL-2x3-Panel" })
        let board = try #require(model.items[id]?.board), region = try #require(board.regions.ids.first { _ in true })
        let footprint = try #require(archive.parsed.footprint(id)), record = try #require(board.regions.source(of:region))
        let raw = Data(footprint.source.streams[Int(record.stream)].bytes[record.range])
        var cursor = LibraryCursor(raw); _ = try cursor.take(23)
        let properties = SchematicDocument.properties(try cursor.propblock().payload)
        #expect(properties["ISSHAPEBASED"] == "TRUE" && properties["VX0"] != nil && properties["CX0"] != nil)
        let copied = try archive.selectionSource(item:id,in:model,objects:[.region(region)])
        #expect(copied.copiedPrimitives[.region(region)]?.bytes == raw)
        let ring = Array(board.contours[board.regions[region]!.contours.lowerBound])
        let moved = try PcbRecordCodec.textOutlineCarried(raw, to: ring.map { ContourPoint(x: $0.x.whole + 100_000, y: $0.y.whole - 50_000) })
        let movedProperties = SchematicDocument.properties(try { var c = LibraryCursor(moved); _ = try c.take(23); return try c.propblock().payload }())
        #expect(movedProperties.count == properties.count && movedProperties["ISSHAPEBASED"] == "TRUE")
        #expect(movedProperties["VX0"] != properties["VX0"] && movedProperties["SA0"] == properties["SA0"])
        #expect(model.hasSameContent(as:archive.original))
        #expect(try archive.preservingData(model) == archive.container.data)
        #expect(try Data(contentsOf:url) == archive.container.data)
    }

}
