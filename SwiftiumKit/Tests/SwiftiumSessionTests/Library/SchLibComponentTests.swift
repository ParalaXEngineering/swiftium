import Foundation
import AltiumContainer
import Testing
import SwiftiumModel
import SwiftiumDerived
import SwiftiumTestSupport
@testable import SwiftiumSession
@testable import AltiumFormats

@Suite struct SchLibComponentTests {
    private func folder() throws -> URL {
        let root = Corpus.package
        let url = root.appending(path:".build/a3-tests-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:url,withIntermediateDirectories:true); return url
    }
    @Test(arguments:[false,true]) func renamedComponentPropertiesSurviveSaveReopenAndUndo(corpus: Bool) async throws {
        let directory = try folder(),url = directory.appending(path:"Parts.SchLib")
        defer { try? FileManager.default.removeItem(at:directory) }
        if corpus {
            let source = Corpus.root.appending(path:"einsy-rambo/design/libraries/murata-filter.SCHLIB")
            guard FileManager.default.fileExists(atPath:source.path) else { try Test.cancel("Native SchLib corpus unavailable") }
            try Data(contentsOf:source).write(to:url)
        } else { try await LibraryFile.create(at:url) }
        let original = try Data(contentsOf:url),store = DocumentStore(),owner = DocumentStore.Owner.make()
        let session = try await store.library(at:url,for:owner),current = await session.current,item = current.document.order[0]
        let before = try SchLibComponent(current.document.items[item]!).properties
        _ = try await session.apply([.rename(item,"Renamed")],base:current.token)
        let inspection = await session.inspect()
        var properties = try #require(inspection.items[0].component).properties
        #expect(inspection.items[0].name == "Renamed" && properties.libraryReference == "Renamed")
        properties.description = "Edited after rename"
        _ = try await session.apply([.component(item,.properties(properties))],base:await session.current.token)
        #expect(await session.state().undoCount == 2)
        try await session.save()
        let saved = try await EditableLibraryArchive(data:Data(contentsOf:url),kind:.schematic)
        let reopened = saved.original.items[saved.original.order[0]]!
        #expect(reopened.name == "Renamed")
        #expect(try SchLibComponent(reopened).properties == properties)
        let sheet = reopened.schematic!,root = sheet.nodes[sheet.drawingOrder[0]]!
        #expect(root.content == .component(currentPart:1,displayMode:0,reference:"Renamed"))
        _ = try await session.undo()
        #expect(try SchLibComponent(await session.current.document.items[item]!).properties.description == before.description)
        #expect(try SchLibComponent(await session.current.document.items[item]!).properties.libraryReference == "Renamed")
        _ = try await session.undo()
        #expect(try SchLibComponent(await session.current.document.items[item]!).properties == before)
        try await session.save()
        #expect(try Data(contentsOf:url) == original)
        await store.releaseLibraryOwner(owner)
    }
    @Test func addedComponentSystemTextMatchesNativeCommentIndices() async throws {
        let url = Corpus.root.appending(path:"einsy-rambo/design/libraries/murata-filter.SCHLIB")
        guard FileManager.default.fileExists(atPath:url.path) else { try Test.cancel("Native SchLib corpus unavailable") }
        let input = try Data(contentsOf:url),archive = try await EditableLibraryArchive(data:input,kind:.schematic)
        func comments(_ container: CompoundFile,_ model: EditableLibrary) throws -> [[String:String]] {
            var result: [[String:String]] = []
            for id in model.order {
                var cursor = LibraryCursor(try libraryStream(container,model.items[id]!.storage+"/Data"))
                while cursor.offset < cursor.data.count {
                    let block = try cursor.propblock()
                    if block.flag == 0 {
                        let properties = try libraryProperties(Data(cursor.data[block.range]))
                        if properties["RECORD"] == "41",properties["NAME"] == "Comment" { result.append(properties) }
                    }
                }
            }
            return result
        }
        let nativeComments = try comments(archive.container,archive.original)
        #expect(nativeComments.count == 5)
        #expect(nativeComments.allSatisfy { $0["INDEXINSHEET"] == "-1" })
        let draft = try archive.newItem(named:"Added",in:archive.original)
        var model = try LibraryEdit.add(draft).apply(to:archive.original)
        let id = try #require(model.order.last)
        let properties = SchLibComponentProperties(libraryReference:"Added",designator:"U",comment:"New comment")
        model = try LibraryEdit.component(id,.properties(properties)).apply(to:model)
        let bytes = try archive.preservingData(model)
        let savedComments = try comments(CompoundFile(data:bytes),model)
        #expect(savedComments.count == nativeComments.count+1)
        #expect(savedComments.allSatisfy { $0["INDEXINSHEET"] == "-1" })
        try await archive.verify(bytes,against:model)
        let reopened = try await EditableLibraryArchive(data:bytes,kind:.schematic)
        let saved = try SchLibComponent(reopened.original.items[try #require(reopened.original.order.last)]!)
        #expect(saved.properties.comment == "New comment" && saved.properties.designator == "U?")
        #expect(try Data(contentsOf:url) == input)
    }
    @Test func actionsRoundTripPlaceAndUndoWithOneTransactionEach() async throws {
        let directory = try folder(),url = directory.appending(path:"Parts.SchLib")
        defer { try? FileManager.default.removeItem(at:directory) }
        try await LibraryFile.create(at:url)
        let original = try Data(contentsOf:url),store = DocumentStore(),owner = DocumentStore.Owner.make()
        let session = try await store.library(at:url,for:owner),item = await session.current.document.order[0]
        var actions = 0
        func apply(_ action: SchLibComponentEdit) async throws {
            let result = try await session.apply([.component(item,action)],base:await session.current.token)
            actions += 1
            #expect(!result.changes.changed.isEmpty || !result.changes.added.isEmpty || !result.changes.removed.isEmpty)
            #expect(await session.state().undoCount == actions)
        }
        try await apply(.properties(.init(libraryReference:"Amplifier",designItemID:"AMP-µ",designator:"U",comment:"=MPN",description:"Dual amplifier Ω")))
        try await apply(.parameter(slot:nil,name:"MPN",value:"A-1"))
        var values = try SchLibComponent(await session.current.document.items[item]!)
        let parameter = try #require(values.parameters.first?.slot)
        try await apply(.parameter(slot:parameter,name:"MPN",value:"A-2"))
        try await apply(.parameter(slot:nil,name:"Unused",value:""))
        values = try SchLibComponent(await session.current.document.items[item]!)
        try await apply(.removeParameter(try #require(values.parameters.first { $0.name == "Unused" }?.slot)))
        try await apply(.addUnit)
        var sheet = await session.current.document.items[item]!.schematic!
        var first = SchematicNode.altiumDefault(.pin); first.parent = sheet.drawingOrder[0]; first.part = 1; first.content = .pin(length:2_000_000,conglomerate:24,name:"IN",designator:"1")
        var second = first; second.part = 2; second.content = .pin(length:2_000_000,conglomerate:24,name:"OUT",designator:"2")
        _ = try await session.apply([.insertObject(item,.node(first)),.insertObject(item,.node(second))],base:await session.current.token); actions += 1
        sheet = await session.current.document.items[item]!.schematic!
        let pins = sheet.drawingOrder.filter { sheet.nodes[$0]?.record == .pin }
        var child = SchematicNode.altiumDefault(.parameter); child.parent = pins[1]; child.properties["NAME"] = "Pin parameter"
        _ = try await session.apply([.insertObject(item,.node(child))],base:await session.current.token); actions += 1
        try await apply(.reorderUnits([2,1]))
        sheet = await session.current.document.items[item]!.schematic!
        #expect(sheet.nodes[pins[0]]?.part == 2 && sheet.nodes[pins[1]]?.part == 1)
        try await apply(.removeUnit(1))
        sheet = await session.current.document.items[item]!.schematic!
        #expect(sheet.nodes[pins[0]]?.part == 1 && sheet.nodes[pins[1]] == nil)
        #expect(!sheet.nodes.ids.contains { sheet.nodes[$0]?.properties["NAME"] == "Pin parameter" })
        try await apply(.footprint(slot:nil,.init(name:"SO8",library:"Old.PcbLib",description:"Small package µ")))
        values = try SchLibComponent(await session.current.document.items[item]!)
        let model = try #require(values.footprints.first?.slot)
        try await apply(.footprint(slot:model,.init(name:"SOIC8",library:"Parts.PcbLib",description:"Eight pads Ω")))
        try await apply(.pinMap(model:model,[.init(pin:"1",pads:["A","B"])]))
        try await apply(.footprint(slot:nil,.init(name:"DIP8",current:true)))
        values = try SchLibComponent(await session.current.document.items[item]!)
        #expect(values.footprints.filter(\.value.current).map(\.value.name) == ["DIP8"])
        try await apply(.removeFootprint(try #require(values.footprints.first { $0.value.name == "DIP8" }?.slot)))
        try await apply(.footprint(slot:model,.init(name:"SOIC8",library:"Parts.PcbLib",description:"Eight pads Ω")))
        try await session.save()
        let data = try Data(contentsOf:url),archive = try await EditableLibraryArchive(data:data,kind:.schematic),saved = archive.original.items[archive.original.order[0]]!
        let snapshot = try SchLibComponent(saved)
        #expect(snapshot.properties.libraryReference == "Amplifier" && snapshot.properties.designItemID == "AMP-µ")
        #expect(snapshot.properties.designator == "U?" && snapshot.properties.comment == "=MPN" && snapshot.properties.description == "Dual amplifier Ω")
        #expect(snapshot.unitCount == 1 && snapshot.parameters.count == 1 && snapshot.parameters[0].value == "A-2")
        #expect(snapshot.footprints.count == 1 && snapshot.footprints[0].value.library == "Parts.PcbLib" && snapshot.footprints[0].value.description == "Eight pads Ω")
        #expect(snapshot.footprints[0].mappings == [.init(pin:"1",pads:["A","B"])])
        #expect(try libraryProperties(libraryStream(archive.container,"FileHeader"))["PARTCOUNT0"] == "2")
        let newSheet = try SchematicDocument.newSheet()
        let placed = try SchematicEdit.place(saved,at:.init(x:10_000_000,y:10_000_000),library:"Parts.SchLib").apply(to:newSheet)
        let reopened = try SchematicDocument(data:placed.preservingData(placed.schematic))
        let component = try #require(SchematicObjects(reopened.schematic).components.first)
        #expect(component.footprint == "SOIC8" && component.pads(ofPin:"1") == ["A","B"])
        let props = reopened.schematic.nodes[try #require(component.footprintModel?.id)]!.properties
        #expect(props["MODELDATAFILE0"] == "Parts.PcbLib" && props["DESCRIPTION"] == "Eight pads Ω")
        for _ in 0..<actions { _ = try await session.undo() }
        try await session.save()
        #expect(try Data(contentsOf:url) == original)
        await store.releaseLibraryOwner(owner)
    }
    @Test func corpusComponentUnitsKeepNativePinsAndSideStreams() async throws {
        let source = Corpus.root.appending(path:"einsy-rambo/design/libraries/3Delight.SCHLIB")
        guard FileManager.default.fileExists(atPath:source.path) else { try Test.cancel("Native SchLib corpus unavailable") }
        let data = try Data(contentsOf:source),archive = try await EditableLibraryArchive(data:data,kind:.schematic)
        let id = try #require(archive.original.order.first { id in archive.original.items[id]?.schematic?.nodes.ids.contains { archive.original.items[id]?.schematic?.nodes[$0]?.record == .pin } == true })
        let old = archive.original.items[id]!,before = try SchLibComponent(old)
        var model = try LibraryEdit.component(id,.properties(.init(libraryReference:old.name,designItemID:"Corpus-ID",designator:"J?",comment:"Edited",description:"Edited native symbol"))).apply(to:archive.original)
        model = try LibraryEdit.component(id,.addUnit).apply(to:model)
        let count = before.unitCount+1
        var pin = SchematicNode.altiumDefault(.pin); pin.parent = old.schematic!.drawingOrder[0]; pin.part = count; pin.content = .pin(length:2_000_000,conglomerate:24,name:"TEMP",designator:"TEMP")
        model = try LibraryEdit.insertObject(id,.node(pin)).apply(to:model)
        model = try LibraryEdit.component(id,.reorderUnits(Array((1...count).reversed()))).apply(to:model)
        let middle = try archive.preservingData(model)
        try await archive.verify(middle,against:model)
        let middleArchive = try await EditableLibraryArchive(data:middle,kind:.schematic)
        #expect(try SchLibComponent(middleArchive.original.items[middleArchive.original.order[archive.original.order.firstIndex(of:id)!]]!).unitCount == count)
        model = try LibraryEdit.component(id,.removeUnit(1)).apply(to:model)
        let sheet = model.items[id]!.schematic!,originalSheet = old.schematic!
        for pinID in originalSheet.nodes.ids where originalSheet.nodes[pinID]?.record == .pin {
            let a = originalSheet.nodes[pinID]!,b = try #require(sheet.nodes[pinID])
            #expect(a.content == b.content)
            #expect(b.part == (a.part > 0 ? before.unitCount+1-a.part : a.part))
        }
        let bytes = try archive.preservingData(model); try await archive.verify(bytes,against:model)
        let reopened = try await EditableLibraryArchive(data:bytes,kind:.schematic)
        let restored = reopened.original.items[reopened.original.order[archive.original.order.firstIndex(of:id)!]]!
        #expect(try SchLibComponent(restored).unitCount == before.unitCount)
        for stream in archive.container.streams where stream.path.hasPrefix(old.storage+"/Pin") {
            #expect(try libraryStream(reopened.container,stream.path) == libraryStream(archive.container,stream.path))
        }
        #expect(try Data(contentsOf:source) == data)
    }
    @Test func invalidActionsRefuseWithoutPublishingOrLosingOpaqueData() async throws {
        let directory = try folder(),url = directory.appending(path:"Parts.SchLib")
        defer { try? FileManager.default.removeItem(at:directory) }
        try await LibraryFile.create(at:url)
        let store = DocumentStore(),owner = DocumentStore.Owner.make(),session = try await store.library(at:url,for:owner)
        let current = await session.current,id = current.document.order[0]
        let actions: [SchLibComponentEdit] = [.removeUnit(1),.reorderUnits([1,1]),.parameter(slot:nil,name:"Comment",value:"x"),.properties(.init(libraryReference:"bad|name")),.removeFootprint(0),.pinMap(model:0,[])]
        for action in actions { await #expect(throws:CommandError.self) { try await session.apply([.component(id,action)],base:current.token) } }
        let state = await session.state()
        #expect(state.undoCount == 0 && !state.dirty)
        _ = try await session.apply([.component(id,.addUnit)],base:current.token)
        await #expect(throws:CommandError.self) { try await session.apply([.component(id,.addUnit)],base:current.token) }
        let lease = try await session.acquireControl(client:"Test")
        await #expect(throws:CommandError.self) { try await session.apply([.component(id,.addUnit)],base:await session.current.token) }
        try await session.releaseControl(lease); await store.releaseLibraryOwner(owner)
    }
    @Test func nativeFootprintEditsAndMappingSurviveReopenAndSheetPlacement() async throws {
        let url = Corpus.root.appending(path:"einsy-rambo/design/libraries/murata-filter.SCHLIB")
        guard FileManager.default.fileExists(atPath:url.path) else { try Test.cancel("Native model-link SchLib missing") }
        let input = try Data(contentsOf:url),archive = try await EditableLibraryArchive(data:input,kind:.schematic)
        let id = archive.original.order[0],item = archive.original.items[id]!,snapshot = try SchLibComponent(item)
        let modelSlot = try #require(snapshot.footprints.first?.slot),pin = try #require(snapshot.pins.first)
        var model = try LibraryEdit.component(id,.footprint(slot:modelSlot,.init(name:"Replacement",library:"Parts.PcbLib",description:"Native link Ω"))).apply(to:archive.original)
        model = try LibraryEdit.component(id,.pinMap(model:modelSlot,[.init(pin:pin,pads:["A","B"])])).apply(to:model)
        model = try LibraryEdit.component(id,.parameter(slot:nil,name:"Owner",value:"µ")).apply(to:model)
        let data = try archive.preservingData(model); try await archive.verify(data,against:model)
        let fresh = try await EditableLibraryArchive(data:data,kind:.schematic),saved = fresh.original.items[fresh.original.order[0]]!
        #expect(try SchLibComponent(saved).footprints[0].value == .init(name:"Replacement",library:"Parts.PcbLib",description:"Native link Ω"))
        let document = try SchematicDocument.newSheet()
        let placed = try SchematicEdit.place(saved,at:.init(x:10_000_000,y:10_000_000),library:"Symbols.SchLib").apply(to:document)
        let sheet = try SchematicDocument(data:placed.preservingData(placed.schematic))
        let component = try #require(SchematicObjects(sheet.schematic).components.first)
        #expect(component.footprint == "Replacement" && component.pads(ofPin:pin) == ["A","B"])
        #expect(sheet.schematic.nodes[component.implementations[0].id]?.properties["MODELDATAFILE0"] == "Parts.PcbLib")
        // Every other symbol is verified byte-for-byte by the archive's untouched-subtree check.
        #expect(try Data(contentsOf:url) == input)
    }
    @Test func newImplementationAndMappingMatchNativeRecordOrderAndEncoding() async throws {
        let root = Corpus.repo
        let libURL = Corpus.libraries.appending(path: "ParalaX/Symbols/Connectors/SWITCHES.SchLib")
        let mapURL = Corpus.root.appending(path:"azure-mt3620-exmstlp/design/Altium P-MT3620EXMSTLP-2-0/PowerSupply.SchDoc")
        guard FileManager.default.fileExists(atPath:libURL.path),FileManager.default.fileExists(atPath:mapURL.path) else { try Test.cancel("Native implementation/mapping schema corpus missing") }
        let native = try SchematicLibrary(contentsOf:libURL).symbol(named:"SWITCH_SIMPLE",preservingRoot:true)
        let sheet = try SchematicDocument(contentsOf:mapURL)
        func raw(_ schematic: Schematic,_ streams: [SchematicSourceStream],kind: SchematicRecord) throws -> Data {
            let id = try #require(schematic.drawingOrder.first { schematic.nodes[$0]?.record == kind })
            let source = try #require(schematic.nodes.source(of:id))
            return Data(streams[Int(source.stream)].data[source.range])
        }
        func tokens(_ data: Data,ignoring: Set<String>) -> [Data] {
            data.dropFirst(4).dropLast().split(separator:124).map(Data.init).filter { token in
                let key = String(decoding:token.prefix { $0 != 61 },as:UTF8.self).uppercased()
                return !ignoring.contains(key)
            }
        }
        let archive = try await EditableLibraryArchive.newLibrary(kind:.schematic),id = archive.original.order[0]
        var pin = SchematicNode.altiumDefault(.pin); pin.part = 1; pin.content = .pin(length:2_000_000,conglomerate:24,name:"IN",designator:"5")
        var model = try LibraryEdit.insertObject(id,.node(pin)).apply(to:archive.original)
        let nativeModel = try #require(SchematicObjects(native.schematic).components.first?.implementations.first)
        model = try LibraryEdit.component(id,.footprint(slot:nil,.init(name:nativeModel.modelName,description:nativeModel.description))).apply(to:model)
        let slot = try #require(try SchLibComponent(model.items[id]!).footprints.first?.slot)
        model = try LibraryEdit.component(id,.pinMap(model:slot,[.init(pin:"5",pads:["6"])])).apply(to:model)
        let bytes = try archive.preservingData(model); try await archive.verify(bytes,against:model)
        let generated = try SchematicLibrary(data:bytes).symbol(named:"COMPONENT_1",preservingRoot:true)
        let a = try raw(native.schematic,native.streams,kind:.implementation),b = try raw(generated.schematic,generated.streams,kind:.implementation)
        #expect(tokens(a,ignoring:["OWNERINDEX","UNIQUEID"]) == tokens(b,ignoring:["OWNERINDEX","UNIQUEID"]))
        let c = try raw(sheet.schematic,sheet.streams,kind:.mapDefiner),d = try raw(generated.schematic,generated.streams,kind:.mapDefiner)
        #expect(tokens(c,ignoring:["OWNERINDEX"]) == tokens(d,ignoring:["OWNERINDEX"]))
    }

    @Test func componentRootSchemaEditsMetadataWithoutOwnerMembership() async throws {
        let archive = try await EditableLibraryArchive.newLibrary(kind:.schematic),item = archive.original.order[0]
        let sheet = archive.original.items[item]!.schematic!,root = sheet.drawingOrder[0]
        var object = LibraryObject(.node(sheet.nodes[root]!)),context = LibraryPropertyContext(unit:.mil,partCount:2,modeCount:2)
        context.locale = Locale(identifier:"en_US_POSIX")
        let fields = LibraryProperties.fields(object,context)
        #expect(fields.filter(\.editable).map(\.key) == ["Design item ID","Library reference","Type","Description"])
        #expect(!fields.contains { $0.key == "Part" || $0.key == "Display mode" })
        try LibraryProperties.set("Library reference","Changed",in:&object,context)
        try LibraryProperties.set("Design item ID","Separate ID",in:&object,context)
        try LibraryProperties.set("Description","New description",in:&object,context)
        let model = try LibraryEdit.replaceObject(item,.node(root),object.primitive).apply(to:archive.original)
        let data = try archive.preservingData(model); try await archive.verify(data,against:model)
        let fresh = try await EditableLibraryArchive(data:data,kind:.schematic)
        let result = try SchLibComponent(fresh.original.items[fresh.original.order[0]]!)
        #expect(result.properties.libraryReference == "Changed" && result.properties.designItemID == "Separate ID" && result.properties.description == "New description")
        let directoryOnly = try archive.container.rebuilt(changing:["FileHeader":libraryEditedBlock(libraryStream(archive.container,"FileHeader"),["COMPDESCR0":"Directory description"])])
        let original = try await EditableLibraryArchive(data:directoryOnly,kind:.schematic),itemID = original.original.order[0],oldSheet = original.original.items[itemID]!.schematic!
        var row = oldSheet.nodes[oldSheet.drawingOrder[0]]!; row.properties["DESIGNITEMID"] = "ID only"
        let idOnly = try LibraryEdit.replaceObject(itemID,.node(oldSheet.drawingOrder[0]),.node(row)).apply(to:original.original)
        #expect(idOnly.items[itemID]?.description == "Directory description")
        #expect(try SchLibComponent(idOnly.items[itemID]!).properties.description == "Directory description")
        let idBytes = try original.preservingData(idOnly); try await original.verify(idBytes,against:idOnly)
        #expect(try libraryStream(CompoundFile(data:idBytes),"FileHeader") == libraryStream(original.container,"FileHeader"))
    }

    @Test func footprintMetadataKeepsLookupFlagsAndOpaqueMappingsRefuse() async throws {
        let archive = try await EditableLibraryArchive.newLibrary(kind:.schematic),id = archive.original.order[0]
        var pin = SchematicNode.altiumDefault(.pin); pin.part = 1
        var model = try LibraryEdit.insertObject(id,.node(pin)).apply(to:archive.original)
        model = try LibraryEdit.component(id,.footprint(slot:nil,.init(name:"Display"))).apply(to:model)
        let slot = try #require(try SchLibComponent(model.items[id]!).footprints.first?.slot)
        model = try LibraryEdit.component(id,.pinMap(model:slot,[.init(pin:"1",pads:["A"])])).apply(to:model)
        let bytes = try archive.preservingData(model),source = try await EditableLibraryArchive(data:bytes,kind:.schematic)
        let item = source.original.items[source.original.order[0]]!,sheet = item.schematic!
        let impl = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .implementation })
        let mapping = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .mapDefiner })
        func patched(_ id: SchematicNodeID,_ edits: [String:String?]) throws -> Data {
            let range = try #require(sheet.nodes.source(of:id)?.range)
            var stream = try libraryStream(source.container,item.storage+"/Data")
            stream.replaceSubrange(range,with:try libraryEditedBlock(Data(stream[range]),edits))
            return try source.container.rebuilt(changing:[item.storage+"/Data":stream])
        }
        let flags = ["USECOMPONENTLIBRARY","DATALINKSLOCKED","DATABASEDATALINKSLOCKED","INTEGRATEDMODEL","DATABASEMODEL"]
        var edits = Dictionary(uniqueKeysWithValues:flags.map { ($0,Optional("T")) }); edits["MODELDATAFILEENTITY0"] = "Entity"
        let flagged = try await EditableLibraryArchive(data:patched(impl,edits),kind:.schematic),itemID = flagged.original.order[0]
        var changed = try LibraryEdit.component(itemID,.footprint(slot:impl.slot,.init(name:"Display",description:"Metadata only",current:false))).apply(to:flagged.original)
        let implID = SchematicNodeID(changed.items[itemID]!.schematic!.document,impl.slot)!
        var node = changed.items[itemID]!.schematic!.nodes[implID]!
        #expect(flags.allSatisfy { node.properties[$0] == "T" } && node.properties["MODELDATAFILEENTITY0"] == "Entity")
        try await flagged.verify(flagged.preservingData(changed),against:changed)
        changed = try LibraryEdit.component(itemID,.footprint(slot:impl.slot,.init(name:"Other",library:"Explicit.PcbLib"))).apply(to:flagged.original)
        node = changed.items[itemID]!.schematic!.nodes[implID]!
        #expect(flags.allSatisfy { node.properties[$0] == "F" } && node.properties["MODELDATAFILEENTITY0"] == "Other")
        try await flagged.verify(flagged.preservingData(changed),against:changed)
        let refusals: [[String:String?]] = [["MODELITEMGUID":"managed"],["DATAFILECOUNT":"2"]]
        for fields in refusals {
            let input = try patched(impl,fields),refused = try await EditableLibraryArchive(data:input,kind:.schematic)
            #expect(throws:CommandError.self) { try LibraryEdit.component(refused.original.order[0],.footprint(slot:impl.slot,.init(name:"Changed"))).apply(to:refused.original) }
            #expect(try refused.preservingData(refused.original) == input)
        }

        let legacyBytes = try patched(impl,["DATAFILECOUNT":nil,"MODELDATAFILEENTITY0":nil,"MODELDATAFILEKIND0":nil])
        let legacy = try await EditableLibraryArchive(data:legacyBytes,kind:.schematic),legacyID = legacy.original.order[0]
        let legacyEdit = try LibraryEdit.component(legacyID,.footprint(slot:impl.slot,.init(name:"Display",description:"Legacy metadata",current:false))).apply(to:legacy.original)
        let legacySaved = try legacy.preservingData(legacyEdit); try await legacy.verify(legacySaved,against:legacyEdit)
        let legacyReopen = try await EditableLibraryArchive(data:legacySaved,kind:.schematic)
        let legacyItem = legacyReopen.original.items[legacyReopen.original.order[0]]!
        let legacyModel = try #require(try SchLibComponent(legacyItem).footprints.first)
        let legacyNode = legacyItem.schematic!.nodes[SchematicNodeID(legacyItem.schematic!.document,legacyModel.slot)!]!
        #expect(legacyNode.properties["DATAFILECOUNT"] == nil && legacyNode.properties["MODELDATAFILEENTITY0"] == nil && legacyNode.properties["MODELDATAFILEKIND0"] == nil)
        #expect(legacyModel.value.description == "Legacy metadata" && !legacyModel.value.current)
        let retargeted = try LibraryEdit.component(legacyID,.footprint(slot:impl.slot,.init(name:"New",library:"Library.PcbLib"))).apply(to:legacy.original)
        try await legacy.verify(legacy.preservingData(retargeted),against:retargeted)
        let opaqueBytes = try patched(mapping,["OPAQUE_MAP":"preserve"]),opaque = try await EditableLibraryArchive(data:opaqueBytes,kind:.schematic)
        #expect(throws:CommandError.self) { try LibraryEdit.component(opaque.original.order[0],.pinMap(model:impl.slot,[])).apply(to:opaque.original) }
        #expect(try opaque.preservingData(opaque.original) == opaqueBytes)
        // Known UTF-8 twins and INDEXINSHEET do not block the edit; the rebuilt record carries the new values only.
        let twinBytes = try patched(mapping,["%UTF8%DESINTF":"1","%UTF8%DESIMP0":"A","INDEXINSHEET":"1"]),twin = try await EditableLibraryArchive(data:twinBytes,kind:.schematic)
        let twinEdit = try LibraryEdit.component(twin.original.order[0],.pinMap(model:impl.slot,[.init(pin:"1",pads:["B"])])).apply(to:twin.original)
        let twinSaved = try twin.preservingData(twinEdit); try await twin.verify(twinSaved,against:twinEdit)
        let twinReopen = try await EditableLibraryArchive(data:twinSaved,kind:.schematic)
        let twinSheet = try #require(twinReopen.original.items[twinReopen.original.order[0]]?.schematic)
        let twinMap = try #require(twinSheet.drawingOrder.compactMap { twinSheet.nodes[$0] }.first { $0.record == .mapDefiner })
        #expect(twinMap.properties["DESIMP0"] == "B" && twinMap.properties["DESINTF"] == "1" && !twinMap.properties.keys.contains { $0.hasPrefix("%UTF8%") })
        let unknownBytes = try patched(mapping,["%UTF8%DESINTF":"1","OPAQUE_MAP":"preserve"]),unknown = try await EditableLibraryArchive(data:unknownBytes,kind:.schematic)
        #expect(throws:CommandError.self) { try LibraryEdit.component(unknown.original.order[0],.pinMap(model:impl.slot,[])).apply(to:unknown.original) }
        let next = sheet.drawingOrder.count
        let sim = try libraryCreationProperties([("RECORD","45"),("OwnerIndex","3"),("IndexInSheet","-1"),("ModelName","Spice"),("ModelType","SIM"),("OPAQUE_SIM","keep")])
            + libraryCreationProperties([("RECORD","46"),("OwnerIndex",String(next))])
            + libraryCreationProperties([("RECORD","48"),("OwnerIndex",String(next))])
            + libraryCreationProperties([("RECORD","41"),("OwnerIndex",String(next+2)),("Name","SimParameter"),("Text","keep")])
        let originalStream = try libraryStream(source.container,item.storage+"/Data")+sim
        let simBytes = try source.container.rebuilt(changing:[item.storage+"/Data":originalStream])
        let simArchive = try await EditableLibraryArchive(data:simBytes,kind:.schematic)
        let withFootprint = try LibraryEdit.component(simArchive.original.order[0],.footprint(slot:nil,.init(name:"Another",current:false))).apply(to:simArchive.original)
        let simSaved = try simArchive.preservingData(withFootprint); try await simArchive.verify(simSaved,against:withFootprint)
        func records(_ bytes: Data) throws -> [Data] {
            var cursor = LibraryCursor(bytes),result: [Data] = []
            while cursor.offset < bytes.count { let block = try cursor.propblock(); result.append(Data(bytes[block.range])) }
            return result
        }
        let simOriginalRecords = try records(originalStream),simSavedRecords = try records(libraryStream(CompoundFile(data:simSaved),item.storage+"/Data"))
        for index in next..<(next+3) { #expect(simOriginalRecords[index] == simSavedRecords[index]) }
        #expect(try libraryEditedBlock(simOriginalRecords[next+3],["INDEXINSHEET":String(next+2)]) == simSavedRecords[next+3])
    }

    @Test func legacyNativeFootprintMetadataPreservesAbsentAssociationFields() async throws {
        // No kept SchLib has a legacy footprint link without data-file fields that round-trips this edit.
        let url = try Corpus.removed("odriverobotics_ODriveHardware/v3/STMicroelectronics STM32 F4/STMicroelectronics STM32 F4.SchLib")
        let input = try Data(contentsOf:url),archive = try await EditableLibraryArchive(data:input,kind:.schematic)
        let id = try #require(archive.original.order.first { archive.original.items[$0]?.name == "STM32F417IGH6" })
        let item = archive.original.items[id]!,link = try #require(try SchLibComponent(item).footprints.first)
        var value = link.value; value.description = "Edited native metadata"; value.current.toggle()
        let model = try LibraryEdit.component(id,.footprint(slot:link.slot,value)).apply(to:archive.original)
        let data = try archive.preservingData(model); try await archive.verify(data,against:model,only:[id])
        let symbol = try SchematicLibrary(data:data).symbol(named:item.name,preservingRoot:true)
        let implementation = try #require(SchematicObjects(symbol.schematic).components.first?.implementations.first)
        #expect(implementation.description == value.description && implementation.isCurrent == value.current)
        let properties = symbol.schematic.nodes[implementation.id]!.properties
        #expect(properties["DATAFILECOUNT"] == nil && properties["MODELDATAFILEENTITY0"] == nil && properties["MODELDATAFILEKIND0"] == nil)
        #expect(try Data(contentsOf:url) == input)
    }

}
