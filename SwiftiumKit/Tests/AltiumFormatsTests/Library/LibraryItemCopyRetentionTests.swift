import Foundation
import AltiumContainer
import SwiftiumModel
import Testing
import SwiftiumTestSupport
@testable import AltiumFormats

/// DF-71: a copy is retained as the destination's baseline, so it holds the copied item, not the whole source library
/// (measured before: a 20.5 MB PcbLib kept 20.5 MB per copied 8.7 KB item, a 2.2 MB SchLib kept 2.2 MB).
@Suite struct LibraryItemCopyRetentionTests {
    @Test(arguments: [EditableLibrary.Kind.schematic,.pcb])
    func copyDropsOtherItemsStreams(_ kind: EditableLibrary.Kind) async throws {
        let created = try await EditableLibraryArchive.newLibrary(kind:kind)
        let model = try LibraryEdit.add(created.newItem(named:"Other",in:created.original)).apply(to:created.original)
        let other = model.items[model.order[1]]!.storage
        let big = Data(repeating:7,count:1_000_000)
        let bytes = try created.preservingData(model)
        let archive = try await EditableLibraryArchive(
            data:CompoundFile(data:bytes).rebuilt(changing:[other+"/Big":big,"Library/Models/9":big]),kind:kind)
        let copy = try await archive.copyItem(archive.original.order[0],in:archive.original)
        #expect(copy.archive.container.data.count < 200_000)
        let item = try archive.copiedItem(copy,in:archive.original)
        var destination = archive.original
        destination = try LibraryEdit.add(item).apply(to:destination)
        try await archive.verify(archive.preservingData(destination),against:destination)
    }

    /// A body record footprintSTEPBodies cannot decode still references its model: the copy keeps Library/Models.
    @Test func copyKeepsModelsForUndecodableBody() async throws {
        let fixture = try await EditableLibraryArchive(data:LibraryFixture.pcb(body:true),kind:.pcb)
        var data = try libraryStream(fixture.container,"Footprint/Data")
        data.replaceSubrange(try #require(data.range(of:Data("MODEL.2D.X=".utf8))),with:Data("MODEL.2D.Q=".utf8))
        let archive = try await EditableLibraryArchive(data:fixture.container.rebuilt(changing:["Footprint/Data":data]),kind:.pcb)
        let copy = try await archive.copyItem(archive.original.order[0],in:archive.original)
        #expect(copy.archive.container.stream("Library/Models/0") != nil)
    }

    /// B130: pasting a footprint whose body record footprintSTEPBodies cannot decode into another library carries the model it
    /// names under the same ID with the source metadata block as-is; an identical model is reused, a different one under that ID refused.
    @Test func crossLibraryPasteCarriesModelOfUndecodableBody() async throws {
        let fixture = try await EditableLibraryArchive(data:LibraryFixture.pcb(body:true),kind:.pcb)
        var data = try libraryStream(fixture.container,"Footprint/Data")
        data.replaceSubrange(try #require(data.range(of:Data("MODEL.2D.X=".utf8))),with:Data("MODEL.2D.Q=".utf8))
        let source = try await EditableLibraryArchive(data:fixture.container.rebuilt(changing:["Footprint/Data":data]),kind:.pcb)
        #expect(source.original.items[source.original.order[0]]!.stepBodies.isEmpty)
        let copy = try await source.copyItem(source.original.order[0],in:source.original)
        let models = try EmbeddedPCBModels(container:source.container,storage:"Library/Models")
        let payload = try models.stepPayload(modelID:"{F13}")
        func paste(into destination: EditableLibraryArchive) throws -> (EditableLibrary,Data) {
            let model = try LibraryEdit.add(destination.copiedItem(copy,in:destination.original)).apply(to:destination.original)
            return (model,try destination.preservingData(model))
        }
        let destination = try await EditableLibraryArchive.newLibrary(kind:.pcb)
        let (model,saved) = try paste(into:destination)
        try await destination.verify(saved,against:model)
        let reopened = try await EditableLibraryArchive(data:saved,kind:.pcb)
        #expect(try EmbeddedPCBModels(container:reopened.container,storage:"Library/Models").stepPayload(modelID:"{F13}") == payload)
        #expect(try libraryStream(reopened.container,"Library/Models/Data") == libraryStream(source.container,"Library/Models/Data"))
        let (_,same) = try paste(into:source)
        #expect(try libraryStream(CompoundFile(data:same),"Library/Models/Header") == libraryLE(UInt32(1)))
        var other = payload; other.append(contentsOf:Data("x".utf8))
        let conflict = try await EditableLibraryArchive(data:source.container.rebuilt(changing:["Library/Models/0":libraryDeflate(other)]),kind:.pcb)
        let error = #expect(throws:LibraryError.self) { try paste(into:conflict) }
        #expect(String(describing:error).contains("Conflicting embedded model identity"))
    }

    /// B130: body and metadata naming an ID with a leading space (kept by the parser) still transfer across libraries.
    @Test func crossLibraryPasteKeepsLeadingSpaceModelID() async throws {
        let fixture = try await EditableLibraryArchive(data:LibraryFixture.pcb(body:true),kind:.pcb)
        func spaced(_ data: Data) throws -> Data {  // same length: "{F13}" -> " F13}"
            var data = data
            data.replaceSubrange(try #require(data.range(of:Data("{F13}".utf8))),with:Data(" F13}".utf8))
            return data
        }
        var body = try libraryStream(fixture.container,"Footprint/Data")
        body.replaceSubrange(try #require(body.range(of:Data("MODEL.2D.X=".utf8))),with:Data("MODEL.2D.Q=".utf8))
        let source = try await EditableLibraryArchive(data:fixture.container.rebuilt(changing:[
            "Footprint/Data":spaced(body),"Library/Models/Data":spaced(libraryStream(fixture.container,"Library/Models/Data"))]),kind:.pcb)
        let copy = try await source.copyItem(source.original.order[0],in:source.original)
        let payload = try EmbeddedPCBModels(container:source.container,storage:"Library/Models").stepPayload(modelID:" F13}")
        let destination = try await EditableLibraryArchive.newLibrary(kind:.pcb)
        let model = try LibraryEdit.add(destination.copiedItem(copy,in:destination.original)).apply(to:destination.original)
        let saved = try destination.preservingData(model)
        let reopened = try await EditableLibraryArchive(data:saved,kind:.pcb)
        #expect(try EmbeddedPCBModels(container:reopened.container,storage:"Library/Models").stepPayload(modelID:" F13}") == payload)
    }

    /// B130: MODELID as first property after binary framing (nonzero length byte, no leading `|`) is still found by plain byte match.
    @Test func crossLibraryPasteKeepsModelAfterBinaryFraming() async throws {
        let fixture = try await EditableLibraryArchive(data:LibraryFixture.pcb(body:true),kind:.pcb)
        var data = try libraryStream(fixture.container,"Footprint/Data")
        data.replaceSubrange(try #require(data.range(of:Data("MODEL.2D.X=".utf8))),with:Data("MODEL.2D.Q=".utf8))
        let key = try #require(data.range(of:Data("|MODELID=".utf8)))
        data.replaceSubrange(key.lowerBound..<key.lowerBound+1,with:Data([5]))
        let source = try await EditableLibraryArchive(data:fixture.container.rebuilt(changing:["Footprint/Data":data]),kind:.pcb)
        let copy = try await source.copyItem(source.original.order[0],in:source.original)
        let payload = try EmbeddedPCBModels(container:source.container,storage:"Library/Models").stepPayload(modelID:"{F13}")
        let destination = try await EditableLibraryArchive.newLibrary(kind:.pcb)
        let model = try LibraryEdit.add(destination.copiedItem(copy,in:destination.original)).apply(to:destination.original)
        let reopened = try await EditableLibraryArchive(data:destination.preservingData(model),kind:.pcb)
        #expect(try EmbeddedPCBModels(container:reopened.container,storage:"Library/Models").stepPayload(modelID:"{F13}") == payload)
    }

    /// Source whose undecodable body record names its model through `property` (replacing `MODELID={F13}`) and whose metadata names `id`;
    /// `binaryFraming` hides the property from the readers (only a byte match finds it).
    private func undecodableSource(id: String, property: String, binaryFraming: Bool = false) async throws -> EditableLibraryArchive {
        let fixture = try await EditableLibraryArchive(data:LibraryFixture.pcb(body:true),kind:.pcb)
        var data = try libraryStream(fixture.container,"Footprint/Data")
        data.replaceSubrange(try #require(data.range(of:Data("MODEL.2D.X=".utf8))),with:Data("MODEL.2D.Q=".utf8))
        let props = try #require(data.range(of:Data("|V7_LAYER=MECHANICAL1|STANDOFFHEIGHT=0mil".utf8))).lowerBound
        #expect(data[props-27] == 12)
        let old = Data("MODELID={F13}".utf8), new = Data(property.utf8)
        data.replaceSubrange(try #require(data.range(of:old)),with:new)
        for at in [props-26,props-4] {  // record length and property length words
            let value = data[at..<at+4].withUnsafeBytes { Int($0.loadUnaligned(as:UInt32.self).littleEndian) }
            data.replaceSubrange(at..<at+4,with:libraryLE(UInt32(value+new.count-old.count)))
        }
        if binaryFraming { let bar = try #require(data.range(of:Data(("|"+property).utf8))).lowerBound; data.replaceSubrange(bar..<bar+1,with:Data([5])) }
        var cursor = LibraryCursor(try libraryStream(fixture.container,"Library/Models/Data"))
        var payload = Data(try cursor.propblock().payload)
        payload.replaceSubrange(try #require(payload.range(of:Data("{F13}".utf8))),with:Data(id.utf8))
        return try await EditableLibraryArchive(data:fixture.container.rebuilt(changing:[
            "Footprint/Data":data,"Library/Models/Data":libraryBlock(payload)]),kind:.pcb)
    }

    private func pasteCarriesModel(_ source: EditableLibraryArchive,id: String) async throws {
        let copy = try await source.copyItem(source.original.order[0],in:source.original)
        let payload = try EmbeddedPCBModels(container:source.container,storage:"Library/Models").stepPayload(modelID:id)
        let destination = try await EditableLibraryArchive.newLibrary(kind:.pcb)
        let model = try LibraryEdit.add(destination.copiedItem(copy,in:destination.original)).apply(to:destination.original)
        let reopened = try await EditableLibraryArchive(data:destination.preservingData(model),kind:.pcb)
        #expect(try EmbeddedPCBModels(container:reopened.container,storage:"Library/Models").stepPayload(modelID:id) == payload)
    }

    /// B130: a MODELID written as `UNICODE__MODELID=` (UTF-16 code list) still names its model.
    @Test func crossLibraryPasteKeepsUnicodeEncodedModelID() async throws {
        let source = try await undecodableSource(id:"{F13}",property:"UNICODE__MODELID=123,70,49,51,125")
        let copy = try await source.copyItem(source.original.order[0],in:source.original)
        #expect(copy.archive.container.stream("Library/Models/0") != nil)
        try await pasteCarriesModel(source,id:"{F13}")
    }

    /// B130: model IDs of one or two bytes are not skipped.
    @Test func crossLibraryPasteKeepsShortModelID() async throws {
        for id in ["A","AB"] {
            try await pasteCarriesModel(undecodableSource(id:id,property:"MODELID="+id,binaryFraming:true),id:id)
        }
    }

    /// B130: copying a footprint pasted into the model but not yet saved (no `footprints` entry) keeps Library/Models.
    @Test func copyOfUnsavedPastedFootprintKeepsModels() async throws {
        let source = try await undecodableSource(id:"{F13}",property:"UNICODE__MODELID=123,70,49,51,125")
        let first = try await source.copyItem(source.original.order[0],in:source.original)
        let model = try LibraryEdit.add(source.copiedItem(first,in:source.original)).apply(to:source.original)
        let again = try await source.copyItem(model.order[1],in:model)
        #expect(again.archive.container.stream("Library/Models/0") != nil)
    }

    /// B130: a body naming a model while the source has no Library/Models storage pastes and saves.
    @Test func bodyNamingModelWithoutModelsStoragePastes() async throws {
        let full = try await undecodableSource(id:"{F13}",property:"UNICODE__MODELID=123,70,49,51,125")
        var drops: [String:Data?] = [:]
        for stream in full.container.streams where stream.path.hasPrefix("Library/Models") { drops[stream.path] = .some(nil) }
        let source = try await EditableLibraryArchive(data:full.container.rebuilt(changing:drops),kind:.pcb)
        let copy = try await source.copyItem(source.original.order[0],in:source.original)
        let destination = try await EditableLibraryArchive.newLibrary(kind:.pcb)
        let model = try LibraryEdit.add(destination.copiedItem(copy,in:destination.original)).apply(to:destination.original)
        let saved = try destination.preservingData(model)
        _ = try await EditableLibraryArchive(data:saved,kind:.pcb)
    }

    /// B130: model metadata that cannot be parsed is never read as "no models": the copy keeps the storage and the paste refuses.
    @Test func unparseableModelMetadataIsKeptAndRefused() async throws {
        let fixture = try await EditableLibraryArchive(data:LibraryFixture.pcb(body:true),kind:.pcb)
        let source = try await EditableLibraryArchive(data:fixture.container.rebuilt(changing:["Library/Models/Data":Data([1,2,3])]),kind:.pcb)
        let copy = try await source.copyItem(source.original.order[0],in:source.original)
        #expect(copy.archive.container.stream("Library/Models/Data") != nil)
        let destination = try await EditableLibraryArchive.newLibrary(kind:.pcb)
        #expect(throws:(any Error).self) {
            let model = try LibraryEdit.add(destination.copiedItem(copy,in:destination.original)).apply(to:destination.original)
            _ = try destination.preservingData(model)
        }
    }

    /// Two directory names mapped to one storage keep the copied item resolvable (its own storage is never dropped).
    @Test func copyKeepsStorageSharedByTwoNames() async throws {
        let created = try await EditableLibraryArchive.newLibrary(kind:.schematic)
        let model = try LibraryEdit.add(created.newItem(named:"Other",in:created.original)).apply(to:created.original)
        let first = model.items[model.order[0]]!, other = model.items[model.order[1]]!
        let keys: [String:String] = ["KEYCOUNT":"2","LIBREF0":first.name,"SECTIONKEY0":first.storage,"LIBREF1":other.name,"SECTIONKEY1":first.storage]
        let data = try CompoundFile(data:created.preservingData(model)).rebuilt(changing:["SectionKeys":libraryPropertiesBlock(keys)])
        let archive = try await EditableLibraryArchive(data:data,kind:.schematic)
        let copy = try await archive.copyItem(archive.original.order[0],in:archive.original)
        let item = try archive.copiedItem(copy,in:archive.original)
        #expect(item.schematic != nil)
        #expect(copy.archive.original.items[copy.id]?.issue == nil)
        #expect(copy.archive.container.stream(first.storage+"/Data") != nil)
    }
}
