import Foundation
import CoreGraphics
import ImageIO
import Testing
import SwiftiumTestSupport
import AltiumContainer
@testable import AltiumFormats
import SwiftiumModel
import SwiftiumDerived
@testable import SwiftiumSession

@Suite struct SheetSetupTests {
    @Test func generatedSizesAndNativeHeader() throws {
        for size in SchematicSheetSize.allCases {
            let document = try SchematicDocument.newSheet(size: size)
            let sheet = document.schematic, node = sheet.nodes[sheet.drawingOrder[0]]!
            guard case let .sheet(w,h,_) = node.content else { Issue.record("Missing sheet"); return }
            #expect(w == size.dimensions.width && h == size.dimensions.height)
            let file = try CompoundFile(data: document.originalData)
            let header = Data(file.bytes(of: file.stream("FileHeader")!))
            let text = String(decoding: header.dropFirst(4), as: UTF8.self)
            #expect(text.hasPrefix("|HEADER=Protel for Windows - Schematic Capture Binary File Version 5.0|Weight=1|MinorVersion=2|UniqueID="))
            #expect(try document.preservingData(sheet) == document.originalData)
        }
    }
    @Test func generatedSheetProfileMatchesNativeCorpus() throws {
        let url = Corpus.root.appending(path: "fixtures/design/kicad_kicad/eeschema/plugins/altium/issue16903/harness_subscheet.SchDoc")
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("Native sheet profile corpus missing") }
        let native = try SchematicDocument(contentsOf: url), generated = try SchematicDocument.newSheet()
        func keys(_ document: SchematicDocument) -> [String] {
            let id = document.original.drawingOrder[0], source = document.original.nodes.source(of: id)!
            let bytes = document.streams[Int(source.stream)].data[source.range].dropFirst(4)
            return String(data: Data(bytes), encoding: .windowsCP1252)!.split(separator: "|").compactMap { $0.split(separator: "=", maxSplits: 1).first.map { String($0).trimmingCharacters(in: .controlCharacters).uppercased() } }.filter { $0 != "SHEETSTYLE" }
        }
        #expect(keys(native) == keys(generated))
        let a = native.schematic.nodes[native.schematic.drawingOrder[0]]!, b = generated.schematic.nodes[generated.schematic.drawingOrder[0]]!
        for key in ["HOTSPOTGRIDSIZE","SYSTEMFONT","BORDERON","TITLEBLOCKON","SNAPGRIDSIZE","VISIBLEGRIDSIZE","CUSTOMX","CUSTOMY","CUSTOMXZONES","CUSTOMYZONES","CUSTOMMARGINWIDTH","DISPLAY_UNIT"] { #expect(a.properties[key] == b.properties[key], "\(key)") }
    }
    @Test func templateUndoSizeParametersAndReplace() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Sheet.SchDoc")
        try await SheetFile.create(at: url)
        let project = try await ProjectSession.open(document: url, store: DocumentStore())
        let editor = try await project.sheetEditor(at: url.path)
        let initial = await editor.current.document.schematic, root = initial.drawingOrder[0]
        var metadata = initial.nodes[root]!; metadata.properties["UNKNOWN_METADATA"] = "Keep me"
        _ = try await editor.apply([.replace(root, metadata)], base: await editor.current.token); try await editor.save()
        var source = try SchematicDocument.newSheet(size: .a3).schematic
        var label = SchematicNode.altiumDefault(.label); label.content = .text("=Title")
        source = try SchematicEdit.add(label).apply(to: source)
        source = try SchematicEdit.parameters(["Title":"Template title"]).apply(to: source)
        let result = try await editor.apply([.template(source, filename: "A3.SchDot"), .parameters(["Title":"Owner title","DrawnBy":"Engineer"])], base: await editor.current.token)
        #expect(!result.changes.added.isEmpty)
        #expect(await editor.state().dirty)
        _ = try await editor.undo(); #expect(await !editor.state().dirty)
        _ = try await editor.redo()
        let sheet = await editor.current.document.schematic
        #expect(sheet.drawingOrder.filter { sheet.nodes[$0]?.record == .template }.count == 1)
        #expect(SchematicObjects(sheet).parameters(of: sheet.drawingOrder[0]).first { $0.name == "Title" }?.value == "Owner title")
        #expect(SchematicSceneBuilder.build(sheet).objects.contains { if case let .text(t) = $0.geometry { return t.text == "Owner title" }; return false })
        let stale = await editor.current.token
        _ = try await editor.apply([.parameters(["Title":"Changed live"])], base: stale)
        await #expect(throws: CommandError.self) { try await editor.apply([.parameters(["Title":"Stale overwrite"])], base: stale) }
        let live = await editor.current.document.schematic
        #expect(SchematicSceneBuilder.build(live).objects.contains { if case let .text(t) = $0.geometry { return t.text == "Changed live" }; return false })
        _ = try await editor.undo()
        try await editor.save()
        _ = try await editor.apply([.template(source, filename: "Again.SchDot"), .size(.letter, portrait: true)], base: await editor.current.token)
        try await editor.save()
        let reopened = try SchematicDocument(contentsOf: url).schematic
        #expect(reopened.nodes[reopened.drawingOrder[0]]?.properties["UNKNOWN_METADATA"] == "Keep me")
        #expect(reopened.drawingOrder.filter { reopened.nodes[$0]?.record == .template }.count == 1)
        #expect(reopened.drawingOrder.filter { reopened.nodes[$0]?.record == .label }.count == 1)
        guard case let .sheet(w,h,_) = reopened.nodes[reopened.drawingOrder[0]]!.content else { return }
        #expect(w == 85000000 && h == 110000000)
        _ = try await editor.apply([.template(nil)], base: await editor.current.token)
        try await editor.save()
        let bare = try SchematicDocument(contentsOf: url).schematic
        #expect(!bare.nodes.ids.contains { bare.nodes[$0]?.record == .template || bare.nodes[$0]?.record == .label })
        await project.close()
    }
    @Test func imagesKeepLinkedPathsAndEmbeddedPayloads() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let context = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        let output = NSMutableData(), destination = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil); #expect(CGImageDestinationFinalize(destination))
        let png = output as Data
        try png.write(to: folder.appending(path: "logo.png"))
        for embedded in [false,true] {
            var template = try SchematicDocument.newSheet().schematic
            var image = SchematicNode(recordKind: 30, content: .image(corner: .init(x: 3000000, y: 3000000)), properties: ["FILENAME":"logo.png","EMBEDIMAGE":embedded ? "T" : "F"])
            image.location = .init(x: 1000000, y: 1000000); image.parent = template.drawingOrder[0]
            template.drawingOrder.append(template.nodes.append(image)); template.imageAssets["logo.png"] = png
            let base = try SchematicDocument.newSheet()
            let applied = try SchematicEdit.template(template, filename: "Own.SchDot").apply(to: base)
            let bytes = try applied.preservingData(applied.schematic), url = folder.appending(path: "\(embedded).SchDoc")
            try bytes.write(to: url)
            let reopened = try SchematicDocument(contentsOf: url)
            let node = reopened.schematic.nodes.ids.compactMap { reopened.schematic.nodes[$0] }.first { $0.record == .image }!
            #expect(node.properties["FILENAME"] == "logo.png" && node.properties["EMBEDIMAGE"] == (embedded ? "T" : "F"))
            #expect(reopened.schematic.imageAssets["logo.png"] == png)
            #expect(SchematicSceneBuilder.build(reopened.schematic).objects.filter { if case .image = $0.geometry { return true }; return false }.count == 1)
            if !embedded {
                let id = template.nodes.ids.first { template.nodes[$0]?.record == .image }!
                var promoted = template.nodes[id]!; promoted.properties["EMBEDIMAGE"] = "T"
                let embeddedTemplate = try SchematicEdit.replace(id, promoted).apply(to: template)
                let edited = try SchematicEdit.template(embeddedTemplate, filename: "Embedded.SchDot").apply(to: reopened)
                let saved = try edited.preservingData(edited.schematic)
                #expect(try SchematicDocument(data: saved).schematic.embeddedImages["logo.png"] == SchematicImageData(png).bitmap)
            }
            if embedded {
                template.imageAssets = [:]
                #expect(throws: CommandError.self) { try SchematicEdit.template(template, filename: "Broken.SchDot").apply(to: base) }
            }
        }
    }
    @Test func linkedTemplateAssetsTravelToCreateSaveAndExportWithoutOverwrites() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let source = folder.appending(path: "templates"), projectFolder = folder.appending(path: "project"), exportFolder = folder.appending(path: "export")
        for url in [source, projectFolder, exportFolder] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: folder) }
        let context = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let output = NSMutableData(), destination = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil); try #require(CGImageDestinationFinalize(destination))
        let png = output as Data, logo = source.appending(path: "logo.png"), templateURL = source.appending(path: "Own.SchDot")
        try png.write(to: logo)
        let base = try SchematicDocument.newSheet()
        var image = SchematicNode(recordKind: 30, content: .image(corner: .init(x: 3000000, y: 3000000)), properties: ["FILENAME":"logo.png","EMBEDIMAGE":"F"])
        image.location = .init(x: 1000000, y: 1000000)
        let template = try SchematicEdit.add(image).apply(to: base)
        let originalTemplate = try template.preservingData(template.schematic)
        try originalTemplate.write(to: templateURL)
        let created = projectFolder.appending(path: "Created.SchDoc")
        try await SheetFile.create(at: created, template: templateURL)
        func verify(_ url: URL) throws {
            let sheet = try SchematicDocument(contentsOf: url).schematic
            #expect(sheet.imageAssets["logo.png"] == png && sheet.embeddedImages.isEmpty)
            #expect(SchematicSceneBuilder.build(sheet).objects.filter { if case .image = $0.geometry { return true }; return false }.count == 1)
            #expect(sheet.nodes.ids.contains { sheet.nodes[$0]?.properties["FILENAME"] == "logo.png" && sheet.nodes[$0]?.properties["EMBEDIMAGE"] == "F" })
        }
        try verify(created)
        let url = projectFolder.appending(path: "Existing.SchDoc")
        try await SheetFile.create(at: url)
        let project = try await ProjectSession.open(document: url, store: DocumentStore())
        let editor = try await project.sheetEditor(at: url.path)
        _ = try await editor.apply([SchematicEdit.template(contentsOf: templateURL)], base: await editor.current.token)
        _ = try await editor.undo(); #expect(await !editor.state().dirty)
        _ = try await editor.redo(); try await editor.save(); try verify(url)
        var replacement = try SchematicEdit.template(contentsOf: templateURL).apply(to: base).schematic
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        let differentOutput = NSMutableData(), differentDestination = CGImageDestinationCreateWithData(differentOutput, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(differentDestination, context.makeImage()!, nil)
        try #require(CGImageDestinationFinalize(differentDestination))
        replacement.imageAssets["logo.png"] = differentOutput as Data
        let beforeReplacement = await editor.current
        await #expect(throws: CommandError.self) {
            _ = try await editor.apply([.template(replacement, filename: "Different.SchDot")], base: beforeReplacement.token)
        }
        #expect(await editor.current.token == beforeReplacement.token)
        try await editor.save(); try verify(url)
        // Removing or undoing the old template must not hide files already published beside the sheet.
        _ = try await editor.apply([.template(nil)], base: await editor.current.token)
        let removed = await editor.current
        await #expect(throws: CommandError.self) {
            _ = try await editor.apply([.template(replacement, filename: "Different.SchDot")], base: removed.token)
        }
        #expect(await editor.current.token == removed.token)
        try await editor.save()
        #expect(try SchematicDocument(contentsOf: url).schematic.imageAssets.isEmpty)
        _ = try await editor.undo()
        _ = try await editor.undo()
        let undone = await editor.current
        await #expect(throws: CommandError.self) {
            _ = try await editor.apply([.template(replacement, filename: "Different.SchDot")], base: undone.token)
        }
        #expect(await editor.current.token == undone.token)
        _ = try await editor.apply([SchematicEdit.template(contentsOf: templateURL)], base: await editor.current.token)
        try await editor.save(); try verify(url)
        // Native sheets can store a different case from the existing sibling image (OpenRex).
        let actualLogo = projectFolder.appending(path: "Logo.PNG")
        try FileManager.default.moveItem(at: projectFolder.appending(path: "logo.png"), to: actualLogo)
        _ = try await editor.apply([.parameters(["CaseTest":"edited"])], base: await editor.current.token)
        try await editor.save(); try verify(url)
        #expect(try Data(contentsOf: actualLogo) == png)
        let saved = try Data(contentsOf: url)
        try await editor.save(); #expect(try Data(contentsOf: url) == saved)
        let exported = exportFolder.appending(path: "Copy.SchDoc"), exportLogo = exportFolder.appending(path: "logo.png")
        let conflict = Data("different logo".utf8); try conflict.write(to: exportLogo)
        await #expect(throws: (any Error).self) { try await editor.save(to: exported) }
        #expect(!FileManager.default.fileExists(atPath: exported.path))
        #expect(try Data(contentsOf: exportLogo) == conflict)
        try FileManager.default.removeItem(at: exportLogo)
        try FileManager.default.createSymbolicLink(at: exportLogo, withDestinationURL: logo)
        await #expect(throws: (any Error).self) { try await editor.save(to: exported) }
        #expect(!FileManager.default.fileExists(atPath: exported.path))
        try FileManager.default.removeItem(at: exportLogo)
        try await editor.save(to: exported); try verify(exported)
        _ = try await editor.undo(); _ = try await editor.undo(); try await editor.save()
        #expect(try SchematicDocument(contentsOf: url).schematic.imageAssets.isEmpty)
        #expect(try Data(contentsOf: logo) == png)
        #expect(try Data(contentsOf: templateURL) == originalTemplate)
        await project.close()
    }
    @Test func linkedAssetPlansRefuseCaseInsensitiveConflicts() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var sheet = try SchematicDocument.newSheet().schematic
        for name in ["images/logo.png", "Images/Logo.png"] {
            let image = SchematicNode(recordKind: 30, content: .image(corner: .init(x: 1, y: 1)), properties: ["FILENAME":name,"EMBEDIMAGE":"F"])
            sheet.drawingOrder.append(sheet.nodes.append(image)); sheet.imageAssets[name] = Data("same bytes".utf8)
        }
        await #expect(throws: (any Error).self) { try await SheetFile.saveLinkedAssets(sheet, to: folder.appending(path: "Sheet.SchDoc")) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        try FileManager.default.createDirectory(at: folder.appending(path: "IMAGES"), withIntermediateDirectories: true)
        await #expect(throws: (any Error).self) { try await SheetFile.saveLinkedAssets(sheet, to: folder.appending(path: "Sheet.SchDoc")) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "IMAGES").path).isEmpty)
    }
    @Test func linkedTemplateReplacementKeepsImageHistory() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Sheet.SchDoc")
        try await SheetFile.create(at: url)
        let project = try await ProjectSession.open(document: url, store: DocumentStore())
        let editor = try await project.sheetEditor(at: url.path)
        let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let output = NSMutableData(), destination = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil); try #require(CGImageDestinationFinalize(destination))
        for iteration in 0..<3 {
            var source = try SchematicDocument.newSheet().schematic
            var png = output as Data
            // Valid PNG with trailing input bytes: exercise encoded input retention without large decoded pixels.
            png.append(Data(repeating: UInt8(iteration), count: 9 * 1024 * 1024 - png.count))
            for index in 0..<4 {
                let name = "logo\(iteration)-\(index).png"
                var node = SchematicNode(recordKind: 30, content: .image(corner: .init(x: 3_000_000, y: 3_000_000)), properties: ["FILENAME":name,"EMBEDIMAGE":"F"])
                node.parent = source.drawingOrder[0]
                source.drawingOrder.append(source.nodes.append(node)); source.imageAssets[name] = png
            }
            #expect(source.embeddedImages.isEmpty)
            _ = try await editor.apply([.template(source, filename: "\(iteration).SchDot")], base: await editor.current.token)
        }
        let state = await editor.state()
        #expect(state.trimmedHistory == 0 && state.undoCount == 3)  // no byte cap: large steps are all kept
        _ = try await editor.undo()
        #expect(await editor.state().redoCount == 1)
        _ = try await editor.redo()
        #expect(await editor.current.document.schematic.imageAssets.values.reduce(0) { $0 + $1.count } == 36 * 1024 * 1024)
        await project.close()
    }
    @Test func privateTemplateCorpus() async throws {
        let root = Corpus.repo
        var files: [URL] = []
        for directory in [Corpus.root, Corpus.libraries.appending(path: "ParalaX/Templates")] {
            files += Corpus.files(under: directory.resolvingSymlinksInPath()).filter { $0.pathExtension.lowercased() == "schdot" }
        }
        guard !files.isEmpty else { try Test.cancel("Schematic template corpus missing") } // Private corpus is optional; generated coverage always runs.
        print("J2 template corpus: \(files.count) templates")
        for file in files {
            let original = try Data(contentsOf: file), template = try SchematicDocument(contentsOf: file)
            let base = try SchematicDocument.newSheet()
            let applied = try SchematicEdit.template(contentsOf: file).apply(to: base)
            let saved = try applied.preservingData(applied.schematic), reopened = try SchematicDocument(data: saved)
            let scene = SchematicSceneBuilder.build(reopened.schematic)
            #expect(scene.objects.contains { $0.identity.schematic.flatMap { reopened.schematic.nodes[$0]?.parent }.flatMap { reopened.schematic.nodes[$0]?.record } == .template }, "\(file.lastPathComponent)")
            #expect(reopened.schematic.drawingOrder.filter { reopened.schematic.nodes[$0]?.record == .template }.count == 1)
            #expect(reopened.schematic.embeddedImages == template.schematic.embeddedImages)
            let imageCount = scene.objects.filter { if case .image = $0.geometry { return true }; return false }.count
            let expectedImages = template.schematic.drawingOrder.filter { id in guard let node = template.schematic.nodes[id], node.record == .image else { return false }; return template.schematic.imageAssets[node.properties["FILENAME"] ?? ""] != nil }.count
            #expect(imageCount == expectedImages, "\(file.lastPathComponent)")
            let sourceGraphics = template.schematic.drawingOrder.filter { ![31,39].contains(template.schematic.nodes[$0]!.recordKind) }
            let copiedGraphics = reopened.schematic.drawingOrder.filter { ![31,39].contains(reopened.schematic.nodes[$0]!.recordKind) }
            let sourceOrdered = sourceGraphics.filter { template.schematic.nodes[$0]?.record != .parameter } + sourceGraphics.filter { template.schematic.nodes[$0]?.record == .parameter }
            #expect(sourceGraphics.count == copiedGraphics.count)
            for (a,b) in zip(sourceOrdered,copiedGraphics) {
                let x = template.original.nodes.source(of: a)!, y = reopened.original.nodes.source(of: b)!
                let left = Data(template.streams[Int(x.stream)].data[x.range]), right = Data(reopened.streams[Int(y.stream)].data[y.range])
                #expect(preservedPropertyRecord(left, right, excluding: ["OWNERINDEX","OWNERINDEXADDITIONALLIST","UNIQUEID","FONTID","NAME_CUSTOMFONTID","DESIGNATOR_CUSTOMFONTID","TEXTFONTID"]), "\(file.lastPathComponent) record \(a.slot)")
            }
            #expect(try Data(contentsOf: file) == original)
            let replaced = try SchematicEdit.template(contentsOf: file).apply(to: applied)
            _ = try replaced.preservingData(replaced.schematic)
        }
    }
}

extension SheetSetupTests {
    @Test func templateFilenamesArePortableAndAnchorMatches() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let templates = root.appending(path: "Templates"), sheets = root.appending(path: "Sheets")
        for folder in [templates, sheets] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: root) }
        let source = templates.appending(path: "Own.SchDot"), sheetURL = sheets.appending(path: "A.SchDoc")
        let base = try SchematicDocument.newSheet()
        try base.preservingData(base.schematic).write(to: source)
        for (project, filename) in [(Optional(root), "..\\Templates\\Own.SchDot"), (nil, "Own.SchDot")] {
            let result = try SchematicEdit.template(contentsOf: source, relativeTo: sheetURL, projectFolder: project).apply(to: base)
            let bytes = try result.preservingData(result.schematic), reopened = try SchematicDocument(data: bytes).schematic
            #expect(reopened.nodes[reopened.drawingOrder[0]]?.properties["TEMPLATEFILENAME"] == filename)
            let anchor = try #require(reopened.drawingOrder.first { reopened.nodes[$0]?.record == .template })
            #expect(reopened.nodes[anchor]?.properties["FILENAME"] == filename)
            #expect(bytes.range(of: Data(filename.utf8)) != nil)
        }
    }

    @Test func linkedRelativeBasenameSaveUsesReaderDestinationAndRefusesAmbiguityOrSymlink() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let png = Data([1, 2, 3]), logo = root.appending(path: "logo.png"), destination = root.appending(path: "A.SchDoc")
        try png.write(to: logo)
        let name = "Images\\logo.png"
        var sheet = Schematic(), image = SchematicNode.altiumDefault(.image)
        image.properties["FILENAME"] = name; image.properties["EMBEDIMAGE"] = "F"
        sheet.drawingOrder = [sheet.nodes.append(image)]; sheet.imageAssets[name] = png
        #expect(try SchematicLinkedImages.resolve(name, relativeTo: root) == logo)
        try await SheetFile.saveLinkedAssets(sheet, to: destination)
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "Images").path))
        #expect(try Data(contentsOf: logo) == png)
        let duplicate = root.appending(path: "LOGO.PNG")
        try png.write(to: duplicate)
        let caseMatches = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.caseInsensitiveCompare("logo.png") == .orderedSame }
        if caseMatches.count == 2 {
            await #expect(throws: (any Error).self) { try await SheetFile.saveLinkedAssets(sheet, to: destination) }
            try FileManager.default.removeItem(at: duplicate)
        }
        try FileManager.default.moveItem(at: logo, to: root.appending(path: "real.png"))
        try FileManager.default.createSymbolicLink(atPath: logo.path, withDestinationPath: "real.png")
        await #expect(throws: (any Error).self) { try await SheetFile.saveLinkedAssets(sheet, to: destination) }
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "Images").path))
    }
}
