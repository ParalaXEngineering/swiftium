import Foundation
import AltiumContainer
import SwiftiumModel
import Testing
import SwiftiumTestSupport
@testable import AltiumFormats

@Suite struct LibraryItemCopyTests {
    @Test(arguments: [EditableLibrary.Kind.schematic,.pcb])
    func duplicatePreservesOpaqueStreamsWithFreshIdentity(_ kind: EditableLibrary.Kind) async throws {
        let created = try await EditableLibraryArchive.newLibrary(kind:kind)
        let id = created.original.order[0], storage = created.original.items[id]!.storage
        let opaque = Data([0,255,17,81,0])
        let bytes = try created.container.rebuilt(changing:[storage+"/PrivateOpaque":opaque])
        let archive = try await EditableLibraryArchive(data:bytes,kind:kind)
        var model = archive.original
        let copy = try await archive.copyItem(model.order[0],in:model)
        let item = try archive.copiedItem(copy,in:model)
        #expect(item.name != model.items[model.order[0]]!.name)
        #expect((item.schematic?.document ?? item.board?.document) != (model.items[model.order[0]]!.schematic?.document ?? model.items[model.order[0]]!.board?.document))
        if let copiedSheet = item.schematic,let originalSheet = model.items[model.order[0]]!.schematic {
            #expect(copiedSheet.nodes[copiedSheet.drawingOrder[0]]!.uniqueID != originalSheet.nodes[originalSheet.drawingOrder[0]]!.uniqueID)
        }
        model = try LibraryEdit.add(item).apply(to:model)
        let repeated = try archive.copiedItem(copy,in:model)
        #expect(repeated.name != item.name)
        let saved = try archive.preservingData(model)
        try await archive.verify(saved,against:model)
        let reopened = try await EditableLibraryArchive(data:saved,kind:kind)
        #expect(reopened.original.order.count == 2)
        let stream = try #require(reopened.container.stream(item.storage+"/PrivateOpaque"))
        #expect(Data(reopened.container.bytes(of:stream)) == opaque)
        #expect(try archive.preservingData(archive.original) == bytes)
    }

    @Test func crossPcbLibraryCopyInheritsDestinationSettings() async throws {
        let source = try await EditableLibraryArchive.newLibrary(kind:.pcb)
        let destination = try await EditableLibraryArchive.newLibrary(kind:.pcb)
        let sourceLibrary = try PcbLibrary(data:source.container.data)
        let settings = try libraryStream(source.container,"Library/Data")
        let edited = try libraryEditedBlock(Data(settings[sourceLibrary.settingsRange]),["V9_MASTERSTACK_NAME":"Source stack only"])+Data(settings.dropFirst(sourceLibrary.settingsRange.upperBound))
        let changedSource = try await EditableLibraryArchive(data:source.container.rebuilt(changing:["Library/Data":edited]),kind:.pcb)
        let copy = try await changedSource.copyItem(changedSource.original.order[0],in:changedSource.original)
        var model = destination.original
        let copied = try destination.copiedItem(copy,in:model)
        model = try LibraryEdit.add(copied).apply(to:model)
        #expect(copied.board!.layerStack == destination.original.items[destination.original.order[0]]!.board!.layerStack)
        try await destination.verify(destination.preservingData(model),against:model)
    }

    @Test func crossLibraryCopyCarriesEmbeddedImageAndAvoidsNameCollisions() async throws {
        let base = try await EditableLibraryArchive.newLibrary(kind:.schematic)
        let storage = base.original.items[base.original.order[0]]!.storage
        let image = Data([66,77,0,1,2,3,4])
        let record = try libraryPropertiesBlock(["RECORD":"30","OWNERINDEX":"0","OWNERPARTID":"1","FILENAME":"shared.bmp","EMBEDIMAGE":"T","CORNER.X":"10","CORNER.Y":"10"])
        let payload = try libraryCreationProperties([("HEADER","Icon storage"),("Weight","1")])+schematicImageBlock(name:"shared.bmp",bytes:image)
        let bytes = try base.container.rebuilt(changing:[storage+"/Data":libraryStream(base.container,storage+"/Data")+record,"Storage":payload])
        let source = try await EditableLibraryArchive(data:bytes,kind:.schematic)
        let destination = try await EditableLibraryArchive.newLibrary(kind:.schematic)
        var model = destination.original
        let payloadCopy = try await source.copyItem(source.original.order[0],in:source.original)
        let copied = try destination.copiedItem(payloadCopy,in:model)
        model = try LibraryEdit.add(copied).apply(to:model)
        let saved = try destination.preservingData(model)
        try await destination.verify(saved,against:model)
        #expect(copied.schematic!.embeddedImages.values.first == image)
        #expect(copied.schematic!.embeddedImages.keys.first != "shared.bmp")
    }

    @Test func crossLibraryCopyMergesFontsWithoutChangingExistingText() async throws {
        let base = try await EditableLibraryArchive.newLibrary(kind:.schematic)
        let header = try libraryStream(base.container,"FileHeader")
        let bytes = try base.container.rebuilt(changing:["FileHeader":libraryEditedBlock(header,["FONTNAME1":"Arial","SIZE1":"14","BOLD1":"T"])])
        let source = try await EditableLibraryArchive(data:bytes,kind:.schematic)
        let destination = try await EditableLibraryArchive.newLibrary(kind:.schematic)
        let copy = try await source.copyItem(source.original.order[0],in:source.original)
        var model = destination.original
        let item = try destination.copiedItem(copy,in:model)
        model = try LibraryEdit.add(item).apply(to:model)
        let saved = try destination.preservingData(model)
        try await destination.verify(saved,against:model)
        let reopened = try await EditableLibraryArchive(data:saved,kind:.schematic)
        let original = reopened.original.items[reopened.original.order[0]]!
        let copied = reopened.original.items[reopened.original.order[1]]!
        #expect(original.fonts.count == 2)
        let originalText = original.schematic!.nodes[original.schematic!.drawingOrder[1]]!
        let copiedText = copied.schematic!.nodes[copied.schematic!.drawingOrder[1]]!
        #expect(original.fonts[originalText.font-1].name == "Times New Roman")
        #expect(copied.fonts[copiedText.font-1].name == "Arial")
        #expect(copied.fonts[copiedText.font-1].bold)
    }

    @Test func crossLibrarySnapshotSurvivesSourceChangesAndRejectsKindMismatch() async throws {
        let source = try await EditableLibraryArchive.newLibrary(kind:.schematic)
        let destination = try await EditableLibraryArchive.newLibrary(kind:.schematic)
        var current = source.original
        let id = current.order[0]
        current = try LibraryEdit.rename(id,"Unsaved source").apply(to:current)
        let copy = try await source.copyItem(id,in:current)
        current = try LibraryEdit.rename(id,"Later source").apply(to:current)
        var target = destination.original
        let copied = try destination.copiedItem(copy,in:target)
        #expect(copied.name == "Unsaved source")
        target = try LibraryEdit.add(copied).apply(to:target)
        try await destination.verify(destination.preservingData(target),against:target)
        let pcb = try await EditableLibraryArchive.newLibrary(kind:.pcb)
        #expect(throws:(any Error).self) { try pcb.copiedItem(copy,in:pcb.original) }
        #expect(current.items[id]!.name == "Later source")
    }
    @Test func crossPcbLibraryCopyMergesNativeEmbeddedFontsAndRefusesFaceConflicts() async throws {
        let url = Corpus.root.appending(path:"einsy-rambo/design/libraries/3Delight.PcbLib")
        guard FileManager.default.fileExists(atPath:url.path) else { try Test.cancel("Native font library unavailable") }
        let source = try await EditableLibraryArchive(data:Data(contentsOf:url),kind:.pcb)
        let id = try #require(source.original.order.first { source.original.items[$0]?.name == "3POL2.54-RtAngle" })
        let fonts = try libraryStream(source.container,"Library/EmbeddedFonts")
        #expect(fonts.count > 4)
        let destination = try await EditableLibraryArchive.newLibrary(kind:.pcb)
        let copy = try await source.copyItem(id,in:source.original)
        var model = destination.original
        let copied = try destination.copiedItem(copy,in:model)
        model = try LibraryEdit.add(copied).apply(to:model)
        let bytes = try destination.preservingData(model), file = try CompoundFile(data:bytes)
        try await destination.verify(bytes,against:model)
        #expect(try libraryStream(file,"Library/EmbeddedFonts") == fonts)
        let reopened = try await PcbLibrary(data:bytes).footprint(named:copied.name)
        #expect(reopened.board.texts.ids.contains { reopened.board.texts[$0]?.font == "Arial" })
        let corrupted = try file.rebuilt(changing:["Library/EmbeddedFonts":libraryLE(UInt32(0))])
        await #expect(throws:(any Error).self) { try await destination.verify(corrupted,against:model) }
        var conflicting = fonts; conflicting[conflicting.count-1] ^= 1
        let conflict = try await EditableLibraryArchive(data:destination.container.rebuilt(changing:["Library/EmbeddedFonts":conflicting]),kind:.pcb)
        var conflictModel = conflict.original
        let conflictItem = try conflict.copiedItem(copy,in:conflictModel)
        conflictModel = try LibraryEdit.add(conflictItem).apply(to:conflictModel)
        #expect(throws:(any Error).self) { try conflict.preservingData(conflictModel) }
        #expect(try Data(contentsOf:url) == source.container.data)
    }

}
