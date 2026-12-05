import Foundation
import Dispatch
import Synchronization
import CoreGraphics
import ImageIO
import Testing
import AltiumContainer
@testable import AltiumFormats
import SwiftiumModel
import SwiftiumDerived
import SwiftiumTestSupport
@testable import SwiftiumSession

@Suite struct ImageEditingTests {
    private func raster(_ type: String = "public.png", blue: Bool = false) throws -> Data {
        var pixels = Data([255, 0, 0, 255, 255, 0, 0, 255, 0, 0, 255, 255, 0, 0, 255, 255])
        if blue { pixels[0] = 0; pixels[2] = 255 }
        let image = try #require(CGImage(width: 2, height: 2, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 8,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: CGDataProvider(data: pixels as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let output = NSMutableData(), destination = try #require(CGImageDestinationCreateWithData(output, type as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil); #expect(CGImageDestinationFinalize(destination))
        return output as Data
    }
    private func folder() throws -> URL {
        let url = Corpus.package.appending(path: ".build/i7-images/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true); return url
    }
    private let corners: [SchematicPoint] = [.init(x: 1_000_000, y: 1_000_000), .init(x: 5_000_000, y: 3_000_000)]
    @Test(.blocksAThread, .timeLimit(.minutes(2)), arguments: [false, true]) func revokedLeaseRefusesStagedLinkedImageSave(library: Bool) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: library ? "Symbols.SchLib" : "Sheet.SchDoc")
        let image = try SheetImage(data: raster(), filename: "linked.png")
        var node = try image.placed(image.template(embedded: false), through: corners)
        let store = DocumentStore(), owner = DocumentStore.Owner.make()
        if library {
            try await LibraryFile.create(at: file)
            let editor = try await store.library(at: file, for: owner), lease = try await editor.acquireControl(client: "writer")
            let item = await editor.current.document.order[0]; node.part = 1
            _ = try await editor.apply([.insertImage(item, node, bytes: image.bytes(for: node))], base: editor.current.token, as: lease)
            try await refuseRevokedAssetSave(editor, lease: lease, file: file)
            let reopened = try SchematicLibrary(contentsOf: file), name = await editor.current.document.items[item]!.name
            #expect(try reopened.symbol(named: name).schematic.imageAssets["linked.png"] == image.data.original)
            await store.releaseLibraryOwner(owner)
        } else {
            try SchematicDocument.newSheet().originalData.write(to: file)
            let project = try await ProjectSession.open(document: file, store: store)
            let editor = try await project.sheetEditor(at: file.path), lease = try await editor.acquireControl(client: "writer")
            _ = try await editor.apply([.insert(image.fragment(node))], base: editor.current.token, as: lease)
            try await refuseRevokedAssetSave(editor, lease: lease, file: file)
            #expect(try SchematicDocument(contentsOf: file).schematic.imageAssets["linked.png"] == image.data.original)
            await project.close()
        }
    }
    private func refuseRevokedAssetSave<A: EditingArchive>(_ editor: EditingSession<A>, lease: ControlLease, file: URL) async throws {
        let original = try Data(contentsOf: file), folder = file.deletingLastPathComponent(), asset = folder.appending(path: "linked.png")
        let entered = DispatchSemaphore(value: 0), finish = DispatchSemaphore(value: 0)
        let paused = Mutex(false)
        let save = Task {
            defer { entered.signal() }
            try await SafeWrite.$checkpoint.withValue({ step, target in
                if target == asset && step == .replace {
                    paused.withLock { $0 = true }
                    entered.signal()
                    finish.wait()
                }
            }) { try await editor.save(as: lease) }
        }
        try await withTaskCancellationHandler {
            do {
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().async { entered.wait(); continuation.resume() }
                }
                try Task.checkCancellation()
                if !paused.withLock({ $0 }) { try await save.value }
                try #require(paused.withLock { $0 }, "Save finished before the linked-asset checkpoint")
                try #require(!FileManager.default.fileExists(atPath: asset.path))
                await editor.session.revokeControl()
            } catch { finish.signal(); _ = await save.result; throw error }
            finish.signal()
            await #expect(throws: CommandError.controlRevoked) { try await save.value }
        } onCancel: {
            save.cancel(); entered.signal(); finish.signal()
        }
        #expect(try Data(contentsOf: file) == original)
        #expect(!FileManager.default.fileExists(atPath: asset.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [file.lastPathComponent])
        let state = await editor.state()
        #expect(state.dirty && !state.saving)
        let retry = try await editor.acquireControl(client: "retry")
        try await editor.save(as: retry)
        try await editor.releaseControl(retry)
        #expect(await !editor.state().dirty)
    }
    @Test(.blocksAThread, .timeLimit(.minutes(2))) func linkedImageSaveFailureBeforeCheckpointWakesWaiter() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Sheet.SchDoc")
        try SchematicDocument.newSheet().originalData.write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.sheetEditor(at: file.path), lease = try await editor.acquireControl(client: "writer")
        let image = try SheetImage(data: raster(), filename: "linked.png")
        let node = try image.placed(image.template(embedded: false), through: corners)
        _ = try await editor.apply([.insert(image.fragment(node))], base: editor.current.token, as: lease)
        await editor.session.revokeControl()
        await #expect(throws: CommandError.controlRevoked) { try await refuseRevokedAssetSave(editor, lease: lease, file: file) }
        #expect(await editor.state().dirty)
        await project.close()
    }
    @Test(arguments: [false, true]) func sameFilenameLinkedImageReplacementPublishesSavesAndUndoes(cached: Bool) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Sheet.SchDoc"), asset = folder.appending(path: "A.png")
        let a = try SheetImage(data: raster(), filename: "A.png"), b = try SheetImage(data: raster(blue: true), filename: "A.png")
        let fresh = try SchematicDocument.newSheet()
        let node = try a.placed(a.template(embedded: false), through: corners)
        let placed = try SchematicEdit.insert(a.fragment(node)).apply(to: fresh)
        let bytes = try fresh.preservingData(placed.schematic)
        try bytes.write(to: file)
        if cached { try a.data.original.write(to: asset) }
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let session = try await project.sheetEditor(at: file.path), before = await session.current
        let id = try #require(before.document.schematic.drawingOrder.first { before.document.schematic.nodes[$0]?.record == .image })
        #expect(before.document.schematic.imageAssets["A.png"] == (cached ? a.data.original : nil))
        if cached { try FileManager.default.removeItem(at: asset) }
        _ = try await session.apply([.replaceImage(id, b)], base: before.token)
        let changed = await session.current
        #expect(changed.token != before.token)
        #expect(changed.document.schematic.nodes[id] == before.document.schematic.nodes[id])
        #expect(changed.document.schematic.drawingOrder == before.document.schematic.drawingOrder)
        #expect(changed.document.schematic.imageAssets["A.png"] == b.data.original)
        #expect(changed.document.schematic.imageProblems["A.png"] == nil)
        let edited = await session.state()
        #expect(edited.dirty && edited.undoCount == 1)
        try await session.save()
        #expect(try Data(contentsOf: asset) == b.data.original)
        #expect(try Data(contentsOf: file) == bytes)
        #expect(try SchematicDocument(contentsOf: file).schematic.imageAssets["A.png"] == b.data.original)
        #expect(await !session.state().dirty)
        _ = try await session.undo()
        #expect(await session.current.document.schematic.imageAssets["A.png"] == (cached ? a.data.original : nil))
        #expect(await session.current.document.schematic.imageProblems == before.document.schematic.imageProblems)
        let undone = await session.state()
        #expect(undone.undoCount == 0 && undone.redoCount == 1)
        _ = try await session.redo()
        #expect(await session.current.document.schematic.imageAssets["A.png"] == b.data.original)
        #expect(await !session.state().dirty)
        // A second replacement of the same name must compare payloads too.
        try FileManager.default.removeItem(at: asset)
        _ = try await session.apply([.replaceImage(id, a)], base: await session.current.token)
        #expect(await session.state().undoCount == 2)
        #expect(await session.current.document.schematic.imageAssets["A.png"] == a.data.original)
        _ = try await session.undo()
        #expect(await session.current.document.schematic.imageAssets["A.png"] == b.data.original)
        await project.close()
    }

    @Test func imageReplaceKeepsOrderAndPublishesNewBytes() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Sheet.SchDoc")
        try SchematicDocument.newSheet().originalData.write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let session = try await project.sheetEditor(at: file.path)
        let a = try SheetImage(data: raster(), filename: "A.png"), b = try SheetImage(data: raster(blue: true), filename: "B.png")
        let node = try a.placed(a.template(embedded: false, keepAspect: false), through: corners)
        _ = try await session.apply([.insert(a.fragment(node))], base: await session.current.token)
        try await session.save()
        let before = await session.current.document.schematic
        let id = try #require(before.drawingOrder.first { before.nodes[$0]?.record == .image })
        let index = try #require(before.drawingOrder.firstIndex(of: id))
        _ = try await session.apply([.replaceImage(id, b)], base: await session.current.token)
        let changed = await session.current.document.schematic
        var expected = try #require(before.nodes[id]); expected.properties["FILENAME"] = "B.png"
        #expect(changed.nodes[id] == expected && changed.drawingOrder[index] == id)
        #expect(await session.state().undoCount == 2)
        try await session.save()
        #expect(try Data(contentsOf: folder.appending(path: "B.png")) == b.data.original)
        #expect(try Data(contentsOf: folder.appending(path: "A.png")) == a.data.original)
        let saved = try SchematicDocument(contentsOf: file).schematic
        let reopened = try #require(saved.nodes[saved.drawingOrder[index]])
        #expect(saved.imageAssets["B.png"] == b.data.original)
        #expect(reopened.location == expected.location && reopened.content == expected.content)
        for key in ["FILENAME", "EMBEDIMAGE", "KEEPASPECT", "UNIQUEID"] { #expect(reopened.properties[key] == expected.properties[key]) }
        _ = try await session.undo()
        #expect(await session.current.document.schematic.nodes[id] == before.nodes[id])
        #expect(await session.current.document.schematic.imageAssets["A.png"] == a.data.original)
        var renamed = try #require(before.nodes[id]); renamed.properties["FILENAME"] = "Missing.png"
        _ = try await session.apply([.replace(id, renamed)], base: await session.current.token)
        #expect(await session.current.document.schematic.imageAssets["Missing.png"] == nil)
        #expect(await session.current.document.schematic.imageProblems["Missing.png"] != nil)
        try await session.save()
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "Missing.png").path))
        #expect(try SchematicDocument(contentsOf: file).schematic.imageProblems["Missing.png"] != nil)
        await project.close()
    }

    @Test func libraryImageReplaceKeepsOrderAndPublishesNewBytes() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Images.SchLib"), store = DocumentStore(), owner = DocumentStore.Owner.make()
        try await LibraryFile.create(at: file)
        let session = try await store.library(at: file, for: owner), item = await session.current.document.order[0]
        let a = try SheetImage(data: raster(), filename: "A.png"), b = try SheetImage(data: raster(blue: true), filename: "B.png")
        var node = try a.placed(a.template(embedded: false), through: corners); node.part = 1
        _ = try await session.apply([.insertImage(item, node, bytes: a.data.original)], base: await session.current.token)
        try await session.save()
        let before = try #require(await session.current.document.items[item]?.schematic)
        let id = try #require(before.drawingOrder.first { before.nodes[$0]?.record == .image })
        _ = try await session.apply([.replaceImage(item, id, b)], base: await session.current.token)
        let changed = try #require(await session.current.document.items[item]?.schematic)
        var expected = try #require(before.nodes[id]); expected.properties["FILENAME"] = "B.png"
        #expect(changed.nodes[id] == expected && changed.drawingOrder == before.drawingOrder)
        #expect(await session.state().undoCount == 2)
        try await session.save()
        let saved = try await EditableLibraryArchive(data: Data(contentsOf: file), kind: .schematic, sourceURL: file).original
        #expect(saved.items[saved.order[0]]?.schematic?.imageAssets["B.png"] == b.data.original)
        #expect(try Data(contentsOf: folder.appending(path: "B.png")) == b.data.original)
        #expect(try Data(contentsOf: folder.appending(path: "A.png")) == a.data.original)
        _ = try await session.undo()
        #expect(await session.current.document.items[item]?.schematic?.nodes[id] == before.nodes[id])
        var renamed = try #require(before.nodes[id]); renamed.properties["FILENAME"] = "Missing.png"
        _ = try await session.apply([.replaceObject(item, .node(id), .node(renamed))], base: await session.current.token)
        try await session.save()
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "Missing.png").path))
        await store.releaseLibraryOwner(owner)
    }

    @Test func imageReplaceSeparatesMixedModesAndRefusesOtherNameConflicts() throws {
        let a = try SheetImage(data: raster(), filename: "Logo.png"), b = try SheetImage(data: raster(blue: true), filename: "logo.PNG")
        var sheet = try SchematicDocument.newSheet().schematic
        let linked = try a.placed(a.template(embedded: false), through: corners)
        sheet = try SchematicEdit.insert(a.fragment(linked)).apply(to: sheet)
        sheet = try SchematicEdit.insert(a.fragment(linked)).apply(to: sheet)
        let ids = Array(sheet.drawingOrder.suffix(2))
        #expect(throws: CommandError.self) { try SchematicEdit.replaceImage(ids[1], b).apply(to: sheet) }
        var embedded = try #require(sheet.nodes[ids[1]]); embedded.properties["EMBEDIMAGE"] = "T"
        sheet = try SchematicEdit.replace(ids[1], embedded).apply(to: sheet)
        let changed = try SchematicEdit.replaceImage(ids[1], b).apply(to: sheet)
        let name = try #require(changed.nodes[ids[1]]?.properties["FILENAME"])
        #expect(name.lowercased().hasPrefix("logo.embedded") && name.hasSuffix(".bmp"))
        #expect(changed.imageAssets[name] == b.data.bitmap && changed.imageAssets["Logo.png"] == a.data.original)
        #expect(changed.drawingOrder == sheet.drawingOrder)
        #expect(throws: CommandError.self) { try SchematicEdit.replaceImage(sheet.drawingOrder[0], b).apply(to: sheet) }
    }

    @Test func importRasterFormatsAspectAndPixelOrientation() throws {
        for type in ["public.png", "public.jpeg"] {
            let bytes = try raster(type), source = try SheetImage(data: bytes, filename: "Logo.png")
            #expect(source.data.bitmap.starts(with: [0x42, 0x4D]))
            #expect(try SchematicImageData(source.data.bitmap).bitmap == source.data.bitmap)
            let original = try SceneImagePixels(encoded: bytes), bitmap = try SceneImagePixels(encoded: source.data.bitmap)
            #expect(original.width == bitmap.width && original.height == bitmap.height)
            #expect(original.rgba == bitmap.rgba)
            let square = try source.placed(through: corners)
            #expect(square.content == .image(corner: .init(x: 3_000_000, y: 3_000_000)))
            let stretched = try source.placed(source.template(keepAspect: false), through: corners)
            #expect(stretched.content == .image(corner: corners[1]))
            #expect(throws: CommandError.self) { try source.placed(through: [.init(), .init()]) }
        }
        #expect(throws: CommandError.self) { try SheetImage(data: Data("<svg/>".utf8), filename: "Logo.svg") }
        #expect(throws: CommandError.self) { try SheetImage(data: raster(), filename: "bad|name.png") }
    }
    @Test func embeddedAndLinkedSheetImagesSaveReopenCopyAndUndo() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Sheet.SchDoc"), store = DocumentStore()
        try SchematicDocument.newSheet().originalData.write(to: file)
        let project = try await ProjectSession.open(document: file, store: store), session = try await project.sheetEditor(at: file.path)
        let image = try SheetImage(data: raster(), filename: "Logo.png")
        let node = try image.placed(through: corners)
        _ = try await session.apply([.insert(image.fragment(node))], base: await session.current.token)
        #expect(await session.state().undoCount == 1)
        _ = try await session.undo(); #expect(await session.state().dirty == false)
        _ = try await session.redo(); try await session.save()
        let saved = try SchematicDocument(contentsOf: file)
        #expect(saved.schematic.embeddedImages == ["Logo.png": image.data.bitmap])
        let id = try #require(saved.schematic.drawingOrder.first { saved.schematic.nodes[$0]?.record == .image })
        let selection = try SchematicSelection(document: saved, ids: [id])
        let copy = try selection.placing(at: .init(x: 6_000_000, y: 6_000_000))
        let copied = try copy.apply(to: saved)
        let reopened = try SchematicDocument(data: saved.preservingData(copied.schematic))
        #expect(reopened.schematic.nodes.ids.count { reopened.schematic.nodes[$0]?.record == .image } == 2)
        #expect(reopened.schematic.embeddedImages == saved.schematic.embeddedImages)
        #expect(SchematicSceneBuilder.build(reopened.schematic).objects.count { if case .image = $0.geometry { true } else { false } } == 2)
        let source = try SheetImage(data: raster(), filename: "linked.png")
        let linked = try source.placed(source.template(embedded: false), through: corners)
        _ = try await session.apply([.insert(source.fragment(linked))], base: await session.current.token)
        try await session.save()
        #expect(try Data(contentsOf: folder.appending(path: "linked.png")) == source.data.original)
        let final = try SchematicDocument(contentsOf: file).schematic
        #expect(final.nodes.ids.contains { final.nodes[$0]?.properties["FILENAME"] == "linked.png" && final.nodes[$0]?.properties["EMBEDIMAGE"] != "T" })
        #expect(final.imageAssets["linked.png"] == source.data.original)
        let current = await session.current, imageID = try #require(current.document.schematic.nodes.ids.first { current.document.schematic.nodes[$0]?.properties["FILENAME"] == "linked.png" })
        var embedded = try #require(current.document.schematic.nodes[imageID]); embedded.properties["EMBEDIMAGE"] = "T"
        _ = try await session.apply([.replace(imageID, embedded)], base: current.token); try await session.save()
        #expect(try SchematicDocument(contentsOf: file).schematic.embeddedImages["linked.png"] == source.data.bitmap)
        _ = try await session.undo(); try await session.save()
        #expect(try SchematicDocument(contentsOf: file).schematic.imageAssets["linked.png"] == source.data.original)
        // A name collision must fail before publishing a document or replacing the asset.
        let conflict = try SheetImage(data: raster("public.jpeg"), filename: "linked.png")
        await #expect(throws: CommandError.self) {
            try await session.apply([.insert(conflict.fragment(linked))], base: await session.current.token)
        }
        #expect(try Data(contentsOf: folder.appending(path: "linked.png")) == source.data.original)
        await project.close()
    }
    /// DF-60: the system pasteboard payload (a SchDoc) decodes to a selection that pastes like the in-process copy.
    @Test func pasteboardPayloadPastesLikeTheInProcessCopy() throws {
        var source = try SchematicDocument(data: schematicFixture(["|RECORD=31|FONTIDCOUNT=1|FONTNAME1=Arial|SIZE1=13|BOLD1=T",
            "|RECORD=1|LIBREFERENCE=R|UNIQUEID=AAAAAAAA|LOCATION.X=10|LOCATION.Y=20",
            "|RECORD=34|OWNERINDEX=1|TEXT=R1|LOCATION.X=11|LOCATION.Y=21|FONTID=1",
            "|RECORD=2|OWNERINDEX=1|LOCATION.X=10|LOCATION.Y=20|PINLENGTH=10|DESIGNATOR=1",
            "|RECORD=27|LOCATIONCOUNT=2|X1=20|Y1=20|X2=40|Y2=20", "|RECORD=27|LOCATIONCOUNT=2|X1=40|Y1=20|X2=40|Y2=40",
            "|RECORD=25|LOCATION.X=30|LOCATION.Y=20|TEXT=Signal|FONTID=1"]))
        let image = try SheetImage(data: raster(), filename: "Logo.png")
        let withImage = try SchematicEdit.insert(image.fragment(image.placed(through: corners))).apply(to: source.schematic)
        source = try SchematicDocument(data: source.preservingData(withImage))
        let copied = try SchematicSelection(document: source, ids: Array(source.schematic.drawingOrder.dropFirst()))
        let decoded = try SchematicSelection(pasteboardData: copied.pasteboardData())
        #expect(decoded.anchor == copied.anchor && decoded.fragment.nodes.count == copied.fragment.nodes.count)
        func pasted(_ selection: SchematicSelection) throws -> (nodes: [SchematicNode], owners: [Int?], images: [String: Data]) {
            let target = try SchematicDocument.newSheet(), edit = try selection.placing(at: .init(x: 5_000_000, y: 6_000_000))
            let sheet = try SchematicDocument(data: target.preservingData(edit.apply(to: target.schematic))).schematic
            let nodes = sheet.drawingOrder.map { id in var node = sheet.nodes[id]!; node.parent = nil; node.properties["UNIQUEID"] = nil; return node }
            return (nodes, sheet.drawingOrder.map { sheet.nodes[$0]!.parent.flatMap(sheet.drawingOrder.firstIndex) }, sheet.embeddedImages)
        }
        let expected = try pasted(copied), actual = try pasted(decoded)
        #expect(expected.nodes.count == 8 && expected.images == ["Logo.png": image.data.bitmap])
        #expect(actual.nodes == expected.nodes && actual.owners == expected.owners && actual.images == expected.images)
        #expect(throws: (any Error).self) { try SchematicSelection(pasteboardData: Data("not a sheet".utf8)) }
    }
    @Test func libraryImageWriterPropertiesClipboardAndSavedReopen() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Symbols.SchLib"), store = DocumentStore(), owner = DocumentStore.Owner.make()
        try await LibraryFile.create(at: file)
        let session = try await store.library(at: file, for: owner), before = await session.current.document, item = before.order[0]
        let image = try SheetImage(data: raster(), filename: "Logo.png")
        var node = try image.placed(through: corners); node.part = 1
        _ = try await session.apply([.insertImage(item, node, bytes: image.bytes(for: node))], base: await session.current.token)
        try await session.save()
        let state = await session.current, sheet = try #require(state.document.items[item]?.schematic)
        let id = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .image })
        let selection = try await session.selection(item: item, objects: [.node(id)])
        let edits = try selection.placing(in: state.document, item: item, at: .init(x: 7_000_000, y: 7_000_000))
        _ = try await session.apply(edits, base: state.token)
        let current = await session.current, context = LibraryProperties.context(.mil)
        var object = LibraryObject(.node(try #require(current.document.items[item]?.schematic?.nodes[id])))
        let fields = LibraryProperties.fields(object, context)
        for key in ["X1", "Y1", "Width", "Height", "Embedded", "File name", "Show border", "Color", "Keep aspect"] {
            #expect(fields.first { $0.key == key }?.editable == true, "\(key)")
        }
        try LibraryProperties.set(["Show border": "Yes", "Color": "#FF0000", "Keep aspect": "No", "Width": "400 mil", "Height": "200 mil", "Embedded": "No", "File name": "linked.bmp"], in: &object, context)
        let linkedImage = try SheetImage(data: image.data.bitmap, filename: "linked.bmp")
        _ = try await session.apply([.replaceObject(item, .node(id), object.primitive), .replaceImage(item, id, linkedImage)], base: current.token)
        try await session.save()
        let saved = try await EditableLibraryArchive(data: Data(contentsOf: file), kind: .schematic).original
        let final = try #require(saved.items[saved.order[0]]?.schematic)
        #expect(final.embeddedImages == ["Logo.png": image.data.bitmap])
        #expect(final.nodes.ids.count { final.nodes[$0]?.record == .image } == 2)
        let linked = try #require(final.nodes.ids.compactMap { final.nodes[$0] }.first { $0.properties["FILENAME"] == "linked.bmp" })
        #expect(linked.properties["SHOWBORDER"] == "T" && linked.color == 255)
        #expect(linked.properties["EMBEDIMAGE"] != "T")
        #expect(linked.content == .image(corner: .init(x: linked.location.x + 4_000_000, y: linked.location.y + 2_000_000)))
        #expect(try Data(contentsOf: folder.appending(path: "linked.bmp")) == image.data.bitmap)
        await store.releaseLibraryOwner(owner)
    }
    @Test func mixedImageModesAndEmbeddingOneLinkedDuplicateKeepOriginalBytes() async throws {
        for type in ["public.png", "public.jpeg"] {
            let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
            let file = folder.appending(path: "Mixed.SchDoc"), image = try SheetImage(data: raster(type), filename: "Logo.png")
            let linked = try image.placed(image.template(embedded: false), through: corners)
            let fresh = try SchematicDocument.newSheet()
            var document = try SchematicEdit.insert(image.fragment(linked)).apply(to: fresh)
            document = try SchematicEdit.insert(image.fragment(linked)).apply(to: document)
            try await fresh.saveAssets(document, to: file)
            let saved = try SchematicDocument(data: fresh.preservingData(document.schematic), sourceURL: file)
            let id = try #require(saved.schematic.drawingOrder.first { saved.schematic.nodes[$0]?.record == .image })
            var node = saved.schematic.nodes[id]!; node.properties["EMBEDIMAGE"] = "T"
            let converted = try SchematicEdit.replace(id, node).apply(to: saved)
            try await saved.checkAssets(converted, to: file); try await saved.saveAssets(converted, to: file)
            let reopened = try SchematicDocument(data: saved.preservingData(converted.schematic), sourceURL: file).schematic
            #expect(reopened.embeddedImages.values.first == image.data.bitmap)
            #expect(reopened.imageAssets["Logo.png"] == image.data.original)
            #expect(try Data(contentsOf: folder.appending(path: "Logo.png")) == image.data.original)
            #expect(reopened.nodes.ids.count { reopened.nodes[$0]?.record == .image } == 2)
            for embeddedFirst in [true, false] {
                let first = try image.placed(image.template(embedded: embeddedFirst), through: corners)
                let second = try image.placed(image.template(embedded: !embeddedFirst), through: corners)
                let one = try SchematicEdit.insert(image.fragment(first)).apply(to: fresh)
                let two = try SchematicEdit.insert(image.fragment(second)).apply(to: one)
                #expect(two.schematic.imageAssets.values.contains(image.data.original))
                #expect(two.schematic.embeddedImages.values.contains(image.data.bitmap))
                let archive = try await EditableLibraryArchive.newLibrary(kind: .schematic), item = archive.original.order[0]
                let a = try LibraryEdit.insertImage(item, first, bytes: image.bytes(for: first)).apply(to: archive.original)
                let b = try LibraryEdit.insertImage(item, second, bytes: image.bytes(for: second)).apply(to: a)
                let bytes = try archive.preservingData(b); try await archive.verify(bytes, against: b)
                #expect(b.items[item]?.schematic?.imageAssets.values.contains(image.data.original) == true)
            }
        }
    }

    @Test(arguments: ["public.png", "public.jpeg"], ["convert", "linked-first", "embedded-first"])
    func mixedImageModesAcrossSymbolsSaveReopenAndUndo(type: String, mode: String) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Mixed.SchLib"), archive = try await EditableLibraryArchive.newLibrary(kind: .schematic)
        let initial = try LibraryEdit.add(archive.newItem(named: "Second", in: archive.original)).apply(to: archive.original)
        try archive.preservingData(initial).write(to: file)
        let store = DocumentStore(), owner = DocumentStore.Owner.make(), image = try SheetImage(data: raster(type), filename: "Logo.png")
        let session = try await store.library(at: file, for: owner), items = await session.current.document.order
        for (index, item) in items.enumerated() {
            let embedded = mode == "embedded-first" ? index == 0 : mode == "linked-first" && index == 1
            var node = try image.placed(image.template(embedded: embedded), through: corners); node.part = 1
            _ = try await session.apply([.insertImage(item, node, bytes: image.bytes(for: node))], base: await session.current.token)
        }
        try await session.save()
        if mode == "convert" {
            let current = await session.current, sheet = try #require(current.document.items[items[0]]?.schematic)
            let id = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .image })
            var node = try #require(sheet.nodes[id]); node.properties["EMBEDIMAGE"] = "T"
            _ = try await session.apply([.replaceObject(items[0], .node(id), .node(node))], base: current.token)
            try await session.save()
            _ = try await session.undo(); try await session.save()
            let undone = try await EditableLibraryArchive(data: Data(contentsOf: file), kind: .schematic, sourceURL: file).original
            for item in undone.order { #expect(undone.items[item]?.schematic?.embeddedImages.isEmpty == true) }
            _ = try await session.redo(); try await session.save()
        }
        await store.releaseLibraryOwner(owner)
        let reopenedStore = DocumentStore(), reopenedOwner = DocumentStore.Owner.make()
        let reopened = try await reopenedStore.library(at: file, for: reopenedOwner), saved = await reopened.current.document
        for (index, item) in saved.order.enumerated() {
            let sheet = try #require(saved.items[item]?.schematic)
            let embedded = mode == "linked-first" ? index == 1 : index == 0
            #expect(sheet.embeddedImages == (embedded ? ["Logo.png": image.data.bitmap] : [:]))
            #expect(sheet.imageAssets["Logo.png"] == (embedded ? image.data.bitmap : image.data.original))
            #expect(sheet.imageProblems.isEmpty)
            #expect(SchematicSceneBuilder.build(sheet).objects.count { if case .image = $0.geometry { true } else { false } } == 1)
        }
        #expect(try Data(contentsOf: folder.appending(path: "Logo.png")) == image.data.original)
        await reopenedStore.releaseLibraryOwner(reopenedOwner)
    }

    @Test(arguments: [false, true]) func conflictingImagePayloadsAcrossSymbolsStillRefuse(embedded: Bool) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Conflict.SchLib"), archive = try await EditableLibraryArchive.newLibrary(kind: .schematic)
        let initial = try LibraryEdit.add(archive.newItem(named: "Second", in: archive.original)).apply(to: archive.original)
        try archive.preservingData(initial).write(to: file)
        let store = DocumentStore(), owner = DocumentStore.Owner.make(), session = try await store.library(at: file, for: owner)
        let items = await session.current.document.order
        let first = try SheetImage(data: raster(), filename: "Logo.png"), other = try SheetImage(data: raster("public.jpeg"), filename: "Logo.png")
        var node = try first.placed(first.template(embedded: embedded), through: corners); node.part = 1
        _ = try await session.apply([.insertImage(items[0], node, bytes: first.bytes(for: node))], base: await session.current.token)
        try await session.save()
        let before = await session.current, bytes = try Data(contentsOf: file)
        await #expect(throws: CommandError.self) {
            try await session.apply([.insertImage(items[1], node, bytes: other.bytes(for: node))], base: before.token)
        }
        #expect(await session.current.token == before.token)
        #expect(await !session.state().dirty)
        #expect(try Data(contentsOf: file) == bytes)
        if !embedded { #expect(try Data(contentsOf: folder.appending(path: "Logo.png")) == first.data.original) }
        await store.releaseLibraryOwner(owner)
    }

    @Test func closedLibraryCatalogPreviewLoadsLinkedImageFromItsOrigin() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Linked.SchLib"), archive = try await EditableLibraryArchive.newLibrary(kind: .schematic)
        let item = archive.original.order[0], image = try SheetImage(data: raster(), filename: "Linked.png")
        var node = try image.placed(image.template(embedded: false), through: corners); node.part = 1
        let model = try LibraryEdit.insertImage(item, node, bytes: image.data.original).apply(to: archive.original)
        try archive.preservingData(model).write(to: file); try await archive.saveAssets(model, to: file)
        let resolver = try CatalogReferenceResolver(root: folder)
        let result = try await resolver.resolve(.init(kind: .symbol, path: file.lastPathComponent, item: model.items[item]!.name))
        let preview = try await resolver.preview(try #require(result.candidates.first))
        #expect(preview.scene.objects.count { if case .image = $0.geometry { true } else { false } } == 1)
        #expect(!preview.diagnostics.contains { $0.localizedCaseInsensitiveContains("image") })
    }

    @Test func nativeImageRecordKeysOrderAndStorageMatchCorpus() throws {
        let file = Corpus.root.appending(path: "oak-dm3370-rae/design/PCB/Project_Information.SchDoc")
        guard FileManager.default.isReadableFile(atPath: file.path) else { try Test.cancel("Native image sheet unavailable") }
        let source = try SchematicDocument(contentsOf: file), sheet = source.schematic
        let id = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .image && sheet.nodes[$0]?.properties["EMBEDIMAGE"] == "T" })
        let node = try #require(sheet.nodes[id]), reference = try #require(sheet.nodes.source(of: id))
        let raw = Data(source.streams[Int(reference.stream)].data[reference.range])
        let original = try libraryProperties(raw), encoded = try schematicImageRecord(symbolProperties(node).merging(original) { _, native in native }, keeping: node.properties)
        let expected = raw
        func keys(_ block: Data) -> [String] {
            String(decoding: block.dropFirst(4).dropLast(), as: UTF8.self).split(separator: "|").map { String($0.split(separator: "=", maxSplits: 1)[0]).uppercased() }
        }
        #expect(keys(encoded) == keys(expected))
        #expect(try libraryProperties(encoded) == libraryProperties(expected))
        let name = try #require(node.properties["FILENAME"]), bitmap = try #require(sheet.imageAssets[name])
        #expect(bitmap.starts(with: [0x42, 0x4D]))
        var fragment = Schematic(); var copy = node; copy.parent = nil
        fragment.drawingOrder = [fragment.nodes.append(copy)]; fragment.imageAssets[name] = bitmap
        let document = try SchematicDocument.newSheet(), changed = try SchematicEdit.insert(fragment).apply(to: document)
        let reopened = try SchematicDocument(data: document.preservingData(changed.schematic))
        #expect(reopened.schematic.embeddedImages[name] == bitmap)
        let replacement = try SheetImage(data: raster(blue: true), filename: name)
        let replaced = try SchematicEdit.replaceImage(id, replacement).apply(to: source)
        let nativeReopen = try SchematicDocument(data: source.preservingData(replaced.schematic))
        let savedID = nativeReopen.schematic.drawingOrder[sheet.drawingOrder.firstIndex(of: id)!]
        let savedReference = try #require(nativeReopen.schematic.nodes.source(of: savedID))
        let savedRaw = Data(nativeReopen.streams[Int(savedReference.stream)].data[savedReference.range])
        #expect(savedRaw == raw)
        #expect(nativeReopen.schematic.embeddedImages[name] == replacement.data.bitmap)
    }
    @Test func underlineFontsAppendDeduplicateAndKeepExistingIndices() async throws {
        let source = try SchematicDocument(data: schematicFixture(["|RECORD=31|FONTIDCOUNT=2|SIZE1=10|FONTNAME1=Arial|SIZE2=12|FONTNAME2=Courier New|UNDERLINE2=T", "|RECORD=4|FONTID=2|TEXT=Old"]))
        let before = source.schematic, context = LibraryProperties.sheetContext(before, selected: nil, info: nil, context: LibraryProperties.context(.mil))
        var text = LibraryObject(.node(SchematicNode.altiumDefault(.label)))
        try LibraryProperties.set(["Font": "Helvetica 14 Bold Italic Underline"], in: &text, context)
        let fonts = context.fonts + context.added.fonts
        guard case let .node(label) = text.primitive else { Issue.record("No label"); return }
        let edits = [SchematicEdit.add(label, fonts: fonts)]
        let once = try edits[0].apply(to: source), twice = try edits[0].apply(to: once)
        let saved = try SchematicDocument(data: source.preservingData(twice.schematic)).schematic
        guard case let .sheet(_, _, table)? = saved.nodes[saved.drawingOrder[0]]?.content else { Issue.record("No sheet"); return }
        #expect(table.count == 3 && table[0] == fonts[0] && table[1] == fonts[1])
        #expect(table[2].underline && table[2].bold && table[2].italic)
        #expect(saved.nodes[saved.drawingOrder[1]]?.font == 2)
        #expect(saved.drawingOrder.suffix(2).allSatisfy { saved.nodes[$0]?.font == 3 })
    }
    @Test func libraryFontAppendKeepsDuplicateNativeFontIndices() async throws {
        let fresh = try await EditableLibraryArchive.newLibrary(kind: .schematic)
        let header = try libraryStream(fresh.container, "FileHeader")
        let font = try #require(fresh.original.items[fresh.original.order[0]]?.fonts.first)
        let duplicate = try libraryEditedBlock(header, ["FONTIDCOUNT": "2", "FONTNAME2": font.name, "SIZE2": String(font.size)])
        let archive = try await EditableLibraryArchive(data: fresh.container.rebuilt(changing: ["FileHeader": duplicate]), kind: .schematic)
        var model = archive.original
        let item = model.order[0]
        var label = SchematicNode.altiumDefault(.label); label.font = 2
        model = try LibraryEdit.insertObject(item, .node(label)).apply(to: model)
        let added = model.items[item]!.fonts + [SchematicFont(name: "Helvetica", size: 15, bold: true, underline: true)]
        label.font = 3
        model = try LibraryEdit.insertObject(item, .node(label), fonts: added).apply(to: model)
        let bytes = try archive.preservingData(model); try await archive.verify(bytes, against: model)
        let saved = try await EditableLibraryArchive(data: bytes, kind: .schematic).original
        let symbol = try #require(saved.items[saved.order[0]]), sheet = try #require(symbol.schematic)
        #expect(symbol.fonts.count == 3 && symbol.fonts[0] == symbol.fonts[1])
        #expect(sheet.drawingOrder.compactMap { sheet.nodes[$0] }.filter { $0.record == .label }.suffix(2).map(\.font) == [2, 3])
        #expect(symbol.fonts[2].underline)
    }

    @Test func linkedLibraryImageRecoveryCarriesUnpublishedBytes() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let archive = try await EditableLibraryArchive.newLibrary(kind: .schematic)
        let image = try SheetImage(data: raster(), filename: "Unsaved.png")
        var node = try image.placed(image.template(embedded: false), through: corners); node.part = 1
        let model = try LibraryEdit.insertImage(archive.original.order[0], node, bytes: image.data.original).apply(to: archive.original)
        let data = try archive.preservingData(model)
        let (recovered, state) = try await archive.recoveryArchive(data, assets: archive.recoveryAssets(model), url: folder.appending(path: "L.SchLib"))
        let sheet = try #require(state.items[state.order[0]]?.schematic)
        #expect(sheet.imageAssets["Unsaved.png"] == image.data.original)
        try await recovered.saveAssets(state, to: folder.appending(path: "L.SchLib"))
        #expect(try Data(contentsOf: folder.appending(path: "Unsaved.png")) == image.data.original)
    }

    @Test func lazilyOpenedLibraryRecoveryAssetsIncludeUnloadedSymbolsLinkedImages() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "L.SchLib"), archive = try await EditableLibraryArchive.newLibrary(kind: .schematic)
        let image = try SheetImage(data: raster(), filename: "Linked.png")
        var node = try image.placed(image.template(embedded: false), through: corners); node.part = 1
        let model = try LibraryEdit.insertImage(archive.original.order[0], node, bytes: image.data.original).apply(to: archive.original)
        try archive.preservingData(model).write(to: file); try image.data.original.write(to: folder.appending(path: "Linked.png"))
        let lazy = try await EditableLibraryArchive(data: Data(contentsOf: file), kind: .schematic, sourceURL: file, loading: .names)
        #expect(lazy.original.items[lazy.original.order[0]]?.isLoaded == false)
        #expect(try await lazy.recoveryAssets(lazy.original) == ["Linked.png": image.data.original])
    }

    @Test(arguments: [false, true]) func mixedSymbolRecoveryKeepsLinkedAndEmbeddedPayloads(embeddedFirst: Bool) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Mixed.SchLib"), archive = try await EditableLibraryArchive.newLibrary(kind: .schematic)
        var model = try LibraryEdit.add(archive.newItem(named: "Second", in: archive.original)).apply(to: archive.original)
        let image = try SheetImage(data: raster(), filename: "Logo.png")
        for (index, item) in model.order.enumerated() {
            var node = try image.placed(image.template(embedded: index == 0 ? embeddedFirst : !embeddedFirst), through: corners)
            node.part = 1
            model = try LibraryEdit.insertImage(item, node, bytes: image.bytes(for: node)).apply(to: model)
        }
        // An existing linked PNG must survive recovery even when Storage holds a BMP with the same name.
        try image.data.original.write(to: folder.appending(path: "Logo.png"))
        let assets = try await archive.recoveryAssets(model)
        #expect(assets == ["Logo.png": image.data.original])
        let bytes = try archive.preservingData(model)
        let (recovered, state) = try await archive.recoveryArchive(bytes, assets: assets, url: file)
        try await recovered.checkAssets(state, to: file)
        try await recovered.saveAssets(state, to: file)
        try await recovered.savedData(state).write(to: file)
        let reopened = try await EditableLibraryArchive(data: Data(contentsOf: file), kind: .schematic, sourceURL: file).original
        for (index, item) in reopened.order.enumerated() {
            let sheet = try #require(reopened.items[item]?.schematic), embedded = index == 0 ? embeddedFirst : !embeddedFirst
            #expect(sheet.embeddedImages == (embedded ? ["Logo.png": image.data.bitmap] : [:]))
            #expect(sheet.imageAssets["Logo.png"] == (embedded ? image.data.bitmap : image.data.original))
            #expect(sheet.imageProblems.isEmpty)
        }
        #expect(try Data(contentsOf: folder.appending(path: "Logo.png")) == image.data.original)
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test func nativeUnderlineFontIsReadAndKeptWhenAppending() throws {
        let file = Corpus.root.appending(path: "einsy-rambo/design/Heaters.SchDoc")
        guard FileManager.default.isReadableFile(atPath: file.path) else { try Test.cancel("Native underlined font unavailable") }
        let source = try SchematicDocument(contentsOf: file), sheet = source.schematic
        guard case let .sheet(_, _, fonts)? = sheet.nodes[sheet.drawingOrder[0]]?.content else { Issue.record("No font table"); return }
        #expect(fonts[5].underline)
        var label = SchematicNode.altiumDefault(.label); label.font = fonts.count + 1
        let changed = try SchematicEdit.add(label, fonts: fonts + [SchematicFont(name: "Helvetica", size: 15, underline: true)]).apply(to: source)
        let saved = try SchematicDocument(data: source.preservingData(changed.schematic)).schematic
        guard case let .sheet(_, _, table)? = saved.nodes[saved.drawingOrder[0]]?.content else { Issue.record("No saved font table"); return }
        #expect(table.starts(with: fonts) && table.last?.underline == true)
        for (before, after) in zip(sheet.drawingOrder.dropFirst(), saved.drawingOrder.dropFirst()) {
            #expect(sheet.nodes[before]?.font == saved.nodes[after]?.font)
        }
    }

    @Test func linkedImageWriterRetainsRelativeSubdirectoryPath() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Sheet.SchDoc"), document = try SchematicDocument.newSheet()
        let image = try SheetImage(data: raster(), filename: "logos/Logo.png")
        let node = try image.placed(image.template(embedded: false), through: corners)
        let changed = try SchematicEdit.insert(image.fragment(node)).apply(to: document)
        try await document.saveAssets(changed, to: file)
        let saved = try SchematicDocument(data: document.preservingData(changed.schematic), sourceURL: file).schematic
        #expect(saved.nodes.ids.contains { saved.nodes[$0]?.properties["FILENAME"] == "logos/Logo.png" })
        #expect(saved.imageAssets["logos/Logo.png"] == image.data.original)
        #expect(try Data(contentsOf: folder.appending(path: "logos/Logo.png")) == image.data.original)
    }

    /// DF-161: a placed linked image gets a unique file; the save owns it and deletes it once unused or when the sheet publish fails.
    @Test func uniqueLinkedImageFileIsDeletedWhenUnusedOrSaveFails() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Sheet.SchDoc")
        try SchematicDocument.newSheet().originalData.write(to: file)
        let image = try SheetImage(data: raster(), filename: "Logo.png")
        let template = image.template(embedded: false, uniqueName: true), name = try #require(template.properties["FILENAME"])
        #expect(name != "Logo.png" && name.hasPrefix("Logo-") && name.hasSuffix(".png"))
        #expect(image.template(embedded: true, uniqueName: true).properties["FILENAME"] == "Logo.png")
        let asset = folder.appending(path: name)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.sheetEditor(at: file.path)
        let node = try image.placed(template, through: corners)
        var fragment = Schematic(); fragment.drawingOrder = [fragment.nodes.append(node)]; fragment.imageAssets[name] = image.data.original
        _ = try await editor.apply([.insert(fragment)], base: editor.current.token)
        // A failing sheet publish removes the file this attempt created.
        await #expect(throws: (any Error).self) { try await editor.save(as: nil, checkpoint: { withUnsafeCurrentTask { $0?.cancel() } }) }
        #expect(!FileManager.default.fileExists(atPath: asset.path))
        try await editor.save()
        #expect(try Data(contentsOf: asset) == image.data.original)
        _ = try await editor.undo()
        try await editor.save()
        #expect(!FileManager.default.fileExists(atPath: asset.path))
        await project.close()
    }
    @Test func saveACopyGivesUpOwnershipOfSharedLinkedImageFile() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Sheet.SchDoc"), copy = folder.appending(path: "Copy.SchDoc")
        try SchematicDocument.newSheet().originalData.write(to: file)
        let image = try SheetImage(data: raster(), filename: "Logo.png")
        let template = image.template(embedded: false, uniqueName: true), name = try #require(template.properties["FILENAME"])
        let asset = folder.appending(path: name)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.sheetEditor(at: file.path)
        let node = try image.placed(template, through: corners)
        var fragment = Schematic(); fragment.drawingOrder = [fragment.nodes.append(node)]; fragment.imageAssets[name] = image.data.original
        _ = try await editor.apply([.insert(fragment)], base: editor.current.token)
        try await editor.save()
        try await editor.save(to: copy)
        _ = try await editor.undo()
        try await editor.save()
        #expect(try Data(contentsOf: asset) == image.data.original)
        await project.close()
    }
    @Test func preExistingIdenticalLinkedImageFileIsNeverDeleted() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Sheet.SchDoc"), asset = folder.appending(path: "Logo.png")
        try SchematicDocument.newSheet().originalData.write(to: file)
        let image = try SheetImage(data: raster(), filename: "Logo.png")
        try image.data.original.write(to: asset)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.sheetEditor(at: file.path)
        let node = try image.placed(image.template(embedded: false), through: corners)
        _ = try await editor.apply([.insert(image.fragment(node))], base: editor.current.token)
        try await editor.save()
        _ = try await editor.undo()
        try await editor.save()
        #expect(try Data(contentsOf: asset) == image.data.original)
        await project.close()
    }

    @Test func wholeSymbolClipboardCarriesLinkedBytesAfterSourceCloses() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let sourceFolder = folder.appending(path: "source"), destinationFolder = folder.appending(path: "destination")
        for directory in [sourceFolder, destinationFolder] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        let sourceURL = sourceFolder.appending(path: "Source.SchLib"), destinationURL = destinationFolder.appending(path: "Destination.SchLib")
        try await LibraryFile.create(at: sourceURL); try await LibraryFile.create(at: destinationURL)
        let store = DocumentStore(), sourceOwner = DocumentStore.Owner.make(), destinationOwner = DocumentStore.Owner.make()
        let source = try await store.library(at: sourceURL, for: sourceOwner)
        let image = try SheetImage(data: raster(), filename: "logos/Linked.png")
        var node = try image.placed(image.template(embedded: false), through: corners); node.part = 1
        _ = try await source.apply([.insertImage(await source.current.document.order[0], node, bytes: image.data.original)], base: await source.current.token)
        try await source.save()
        let copy = try await source.copyItem(await source.current.document.order[0])
        await store.releaseLibraryOwner(sourceOwner)
        try FileManager.default.removeItem(at: sourceFolder)
        let destination = try await store.library(at: destinationURL, for: destinationOwner)
        for _ in 0..<2 {
            let item = try await destination.copiedItemDraft(copy)
            #expect(item.schematic?.imageAssets["logos/Linked.png"] == image.data.original)
            _ = try await destination.apply([.add(item)], base: await destination.current.token)
        }
        try await destination.save()
        let saved = try await EditableLibraryArchive(data: Data(contentsOf: destinationURL), kind: .schematic, sourceURL: destinationURL).original
        for id in saved.order.dropFirst() {
            let sheet = try #require(saved.items[id]?.schematic)
            #expect(sheet.imageAssets["logos/Linked.png"] == image.data.original)
            #expect(sheet.nodes.ids.contains { sheet.nodes[$0]?.properties["FILENAME"] == "logos/Linked.png" && sheet.nodes[$0]?.properties["EMBEDIMAGE"] != "T" })
        }
        #expect(try Data(contentsOf: destinationFolder.appending(path: "logos/Linked.png")) == image.data.original)
        await store.releaseLibraryOwner(destinationOwner)
    }

    @Test func dbLibLinkedImagePlacementNeedsNoOpenLibraryEditor() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "part.SchLib")
        let archive = try await EditableLibraryArchive.newLibrary(kind: .schematic)
        var model = archive.original; let id = model.order[0]
        model = try LibraryEdit.rename(id, "S").apply(to: model)
        let image = try SheetImage(data: raster(), filename: "Logo.png")
        var node = try image.placed(image.template(embedded: false), through: corners); node.part = 1
        model = try LibraryEdit.insertImage(id, node, bytes: image.data.original).apply(to: model)
        try archive.preservingData(model).write(to: file); try await archive.saveAssets(model, to: file)
        let catalog = try CatalogFixture.make(directory: folder), dbLib = try CatalogFixture.makeDbLib(for: catalog)
        try CatalogFixture.execute(catalog, sql: "UPDATE Parts SET MPN='PART-' || __swiftium_id WHERE __swiftium_id IN (7,11)")
        let store = DocumentStore(), owner = DocumentStore.Owner.make()
        #expect(await DocumentStore.shared.existingLibrary(at: file) == nil)
        let loaded = try await PartCatalog.load(dbLib, catalog: catalog, root: folder, store: store, owner: owner)
        let rows = try await PartCatalog.search("CAF", in: [loaded.source])
        let choice = try await PartCatalog.prepare(try #require(rows.first))
        #expect(choice.item.schematic?.imageAssets["Logo.png"] == image.data.original)
        let document = try SchematicDocument.newSheet()
        let changed = try choice.edit(at: .init()).apply(to: document)
        let output = folder.appending(path: "Placed.SchDoc")
        try await document.saveAssets(changed, to: output)
        let saved = try SchematicDocument(data: document.preservingData(changed.schematic), sourceURL: output).schematic
        #expect(saved.imageAssets["Logo.png"] == image.data.original)
        #expect(SchematicSceneBuilder.build(saved).objects.contains { if case .image = $0.geometry { true } else { false } })
        #expect(await store.releaseCatalog(owner))
    }

    @Test func libraryImageHistoryCountsChangedRemovedPayloadsAndKeepsEveryStep() async throws {
        let archive = try await EditableLibraryArchive.newLibrary(kind: .schematic), id = archive.original.order[0]
        let image = try SheetImage(data: raster(), filename: "Logo.png")
        var node = try image.placed(through: corners); node.part = 1
        let model = try LibraryEdit.insertImage(id, node, bytes: image.data.bitmap).apply(to: archive.original)
        var item = try #require(model.items[id]), sheet = try #require(item.schematic)
        // Payload accounting is independent of raster decoding; a small budget exercises the production trimming path.
        sheet.imageAssets["Logo.png"] = Data(repeating: 7, count: 8192); item.schematic = sheet
        let large = try LibraryEdit.replace(id, item).apply(to: model)
        #expect(large.historyCost(comparedTo: model) >= 8192)
        #expect(try large.historyCost(comparedTo: LibraryEdit.remove(id).apply(to: large)) >= 8192)
        let session = DocumentSession(large, historyLimit: 100,
            historyCost: { $0.historyCost(comparedTo: $1) }, changes: { $0.changes(to: $1) }, equal: { $0.hasSameContent(as: $1) })
        for value in [UInt8(8), 9, 10] {
            var next = try #require(await session.current.document.items[id])
            next.schematic?.imageAssets["Logo.png"] = Data(repeating: value, count: 8192)
            _ = try await session.apply(.init("Replace image", base: await session.current.token, commands: [LibraryEdit.replace(id, next)]))
        }
        #expect(await session.historyBytes >= 8192)
        #expect(await session.undoHistory.count == 3)  // no byte cap: large steps are all kept
        #expect(await session.trimmedHistory == 0)
        _ = try await session.undo()
        #expect(await session.current.document.items[id]?.schematic?.imageAssets["Logo.png"] == Data(repeating: 9, count: 8192))
    }

}
