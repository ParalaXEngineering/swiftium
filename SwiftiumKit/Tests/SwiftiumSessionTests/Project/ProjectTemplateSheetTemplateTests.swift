import AltiumFormats
import CoreGraphics
import Foundation
import ImageIO
import SwiftiumModel
@testable import SwiftiumSession
import Testing

@Suite struct ProjectTemplateSheetTemplateTests {
    func template() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), url = root.appending(path: "T.PrjTpl")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try ProjectTemplate.writeStarter(to: url)
        return url
    }
    func remove(_ url: URL) { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    func png() throws -> Data {
        let pixels = Data(repeating: 200, count: 16)
        let image = try #require(CGImage(width: 2, height: 2, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 8, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: CGDataProvider(data: pixels as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let output = NSMutableData(), destination = try #require(CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil); #expect(CGImageDestinationFinalize(destination))
        return output as Data
    }

    @Test func generateSetsBothKeysReopensAndRegenerateReplaces() async throws {
        let url = try template(); defer { remove(url) }
        let path = try await ProjectTemplate.setSheetTemplate(.generate(.init(company: "ACME", logo: try png(), size: .a3, font: .system)), fileName: "ACME", in: url)
        #expect(path == "Templates/ACME.SchDot")
        var loaded = try ProjectTemplate.load(from: url)
        #expect(loaded.version == 2 && loaded.schematic.sheetTemplate == path && loaded.schematic.sheetSize == .a3)
        let block = try #require(loaded.schematic.titleBlock)
        #expect(block.generator == "swiftium-title-block" && block.company == "ACME" && block.logo == "Templates/ACME-logo.png" && block.size == .a3 && block.font == "system")
        #expect(block.fields.contains("sheet") && FileManager.default.fileExists(atPath: url.appending(path: "Templates/ACME-logo.png").path))
        _ = try SchematicDocument(data: Data(contentsOf: url.appending(path: "Templates/ACME.SchDot")))
        #expect(try await ProjectTemplate.check(folder: url).allSatisfy { $0.severity != .error })
        // The same file again replaces it; another existing file does not.
        try await ProjectTemplate.setSheetTemplate(.generate(.init(company: "Other")), fileName: "ACME", in: url)
        loaded = try ProjectTemplate.load(from: url)
        #expect(loaded.schematic.titleBlock?.company == "Other" && loaded.schematic.titleBlock?.logo == nil)
        try await ProjectTemplate.setSheetTemplate(nil, fileName: nil, in: url)
        await #expect(throws: ProjectTemplate.Failure.self) { try await ProjectTemplate.setSheetTemplate(.generate(.init()), fileName: "ACME", in: url) }
    }

    @Test func generateRefusesAnUnrelatedLogoFile() async throws {
        let url = try template(); defer { remove(url) }
        try FileManager.default.createDirectory(at: url.appending(path: "Templates"), withIntermediateDirectories: true)
        let other = url.appending(path: "Templates/ACME-logo.png")
        try Data("mine".utf8).write(to: other)
        let before = try Data(contentsOf: url.appending(path: ProjectTemplate.manifestName))
        await #expect(throws: ProjectTemplate.Failure.self) { try await ProjectTemplate.setSheetTemplate(.generate(.init(company: "ACME", logo: try png())), fileName: "ACME", in: url) }
        #expect(try Data(contentsOf: other) == Data("mine".utf8))
        #expect(!FileManager.default.fileExists(atPath: url.appending(path: "Templates/ACME.SchDot").path))
        #expect(try Data(contentsOf: url.appending(path: ProjectTemplate.manifestName)) == before)
    }

    @Test func importCopiesAndClearsTitleBlockAndNilClears() async throws {
        let url = try template(); defer { remove(url) }
        try await ProjectTemplate.setSheetTemplate(.generate(.init(company: "ACME")), fileName: "Gen", in: url)
        let document = try SchematicDocument.newSheet(size: .a4), picked = url.deletingLastPathComponent().appending(path: "Mine.SchDot")
        try document.preservingData(document.schematic).write(to: picked)
        #expect(try await ProjectTemplate.setSheetTemplate(.importFile(picked), fileName: nil, in: url) == "Templates/Mine.SchDot")
        var loaded = try ProjectTemplate.load(from: url)
        #expect(loaded.schematic.sheetTemplate == "Templates/Mine.SchDot" && loaded.schematic.titleBlock == nil)
        #expect(try Data(contentsOf: url.appending(path: "Templates/Mine.SchDot")) == Data(contentsOf: picked))
        // A name taken by other content is refused, not replaced; a non-SchDot too.
        try Data("x".utf8).write(to: url.appending(path: "Templates/Taken.SchDot"))
        let before = try Data(contentsOf: url.appending(path: ProjectTemplate.manifestName))
        await #expect(throws: ProjectTemplate.Failure.self) { try await ProjectTemplate.setSheetTemplate(.importFile(picked), fileName: "Taken", in: url) }
        await #expect(throws: ProjectTemplate.Failure.self) { try await ProjectTemplate.setSheetTemplate(.importFile(url.appending(path: ProjectTemplate.manifestName)), fileName: nil, in: url) }
        #expect(try Data(contentsOf: url.appending(path: ProjectTemplate.manifestName)) == before)
        // Nil clears both keys and leaves the files.
        #expect(try await ProjectTemplate.setSheetTemplate(nil, fileName: nil, in: url) == nil)
        loaded = try ProjectTemplate.load(from: url)
        #expect(loaded.schematic.sheetTemplate == nil && loaded.schematic.titleBlock == nil)
        #expect(FileManager.default.fileExists(atPath: url.appending(path: "Templates/Mine.SchDot").path))
    }

    @Test func aCreatedProjectGetsTheSheetTemplate() async throws {
        let url = try template(); defer { remove(url) }
        try await ProjectTemplate.setSheetTemplate(.generate(.init(company: "ACME")), fileName: "ACME", in: url)
        let parent = url.deletingLastPathComponent().appending(path: "out")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let options = try ProjectTemplate.load(from: url).defaultOptions(named: "Demo")
        let project = try await ProjectTemplate.createProject(from: url, in: parent, options: options).project.deletingLastPathComponent()
        let sheet = try SchematicDocument(data: Data(contentsOf: project.appending(path: "[0] Top.SchDoc"))).schematic
        let applied = sheet.nodes[sheet.drawingOrder[0]]?.properties["TEMPLATEFILENAME"]
        #expect(applied == "Templates\\ACME.SchDot")
        #expect(FileManager.default.fileExists(atPath: project.appending(path: "Templates/ACME.SchDot").path))
    }

    func manifestObject(_ url: URL) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url.appending(path: ProjectTemplate.manifestName))) as? [String: Any])
    }
    func applied(_ project: URL, _ file: String) throws -> String? {
        let sheet = try SchematicDocument(data: Data(contentsOf: project.appending(path: file))).schematic
        return sheet.nodes[sheet.drawingOrder[0]]?.properties["TEMPLATEFILENAME"]
    }

    @Test func aSingleEntryManifestKeepsItsFormAndAKindPicksAFurtherTemplate() async throws {
        let url = try template(); defer { remove(url) }
        try await ProjectTemplate.setSheetTemplate(.generate(.init(company: "ACME")), fileName: "Gen", in: url)
        try await ProjectTemplate.addSheet(name: "Mech", kind: "mechanical", in: url)
        // The single-entry form stays as written: no `sheetTemplates` key, and every sheet takes the default.
        var loaded = try ProjectTemplate.load(from: url)
        #expect((try manifestObject(url)["schematic"] as? [String: Any])?["sheetTemplates"] == nil && loaded.schematic.sheetTemplates == nil)
        #expect(loaded.schematic.sheets.allSatisfy { loaded.sheetTemplate(for: $0) == "Templates/Gen.SchDot" })
        // A second one is written as the list; creation gives it to the sheets of its kinds.
        #expect(try ProjectTemplate.duplicateSheetTemplate("Templates/Gen.SchDot", in: url) == "Templates/Gen copy.SchDot")
        try ProjectTemplate.setSheetTemplateUse("Templates/Gen copy.SchDot", usedBy: ["Mechanical"], include: nil, in: url)
        loaded = try ProjectTemplate.load(from: url)
        #expect(loaded.schematic.sheetTemplates == [.init(path: "Templates/Gen copy.SchDot", include: true, usedBy: ["Mechanical"])])
        #expect(loaded.entries.filter { $0.category == .sheetTemplate }.map(\.path) == ["Templates/Gen.SchDot", "Templates/Gen copy.SchDot"])
        let reports = ProjectTemplate.readSheetTemplates(loaded, issues: await loaded.check(in: url), in: url)
        #expect(reports.map(\.usedBy) == [1, 1] && reports.map(\.isDefault) == [true, false] && reports[1].kinds == ["Mechanical"] && reports[1].error == nil)
        let parent = url.deletingLastPathComponent().appending(path: "out")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        var project = try await ProjectTemplate.createProject(from: url, in: parent, options: loaded.defaultOptions(named: "A")).project.deletingLastPathComponent()
        #expect(try applied(project, "[0] Top.SchDoc") == "Templates\\Gen.SchDot" && applied(project, "[D] Mech.SchDoc") == "Templates\\Gen copy.SchDot")
        // Not included: the kind's sheets fall back to the default.
        try ProjectTemplate.setSheetTemplateUse("Templates/Gen copy.SchDot", usedBy: nil, include: false, in: url)
        project = try await ProjectTemplate.createProject(from: url, in: parent, options: loaded.defaultOptions(named: "B")).project.deletingLastPathComponent()
        #expect(try applied(project, "[D] Mech.SchDoc") == "Templates\\Gen.SchDot")
        // Removing the last further template drops the list again; the file stays.
        try ProjectTemplate.removeSheetTemplate("Templates/Gen copy.SchDot", in: url)
        #expect((try manifestObject(url)["schematic"] as? [String: Any])?["sheetTemplates"] == nil)
        #expect(FileManager.default.fileExists(atPath: url.appending(path: "Templates/Gen copy.SchDot").path))
    }

    @Test func duplicateFindsAFreeNameAndRefusesOtherPaths() throws {
        let url = try template(); defer { remove(url) }
        let document = try SchematicDocument.newSheet(size: .a4), picked = url.deletingLastPathComponent().appending(path: "Mine.SchDot")
        try document.preservingData(document.schematic).write(to: picked)
        #expect(try ProjectTemplate.addSheetTemplate(importing: picked, in: url) == "Templates/Mine.SchDot")
        #expect(throws: ProjectTemplate.Failure.self) { try ProjectTemplate.addSheetTemplate(importing: picked, in: url) }
        #expect(try ProjectTemplate.duplicateSheetTemplate("Templates/Mine.SchDot", in: url) == "Templates/Mine copy.SchDot")
        #expect(try ProjectTemplate.duplicateSheetTemplate("Templates/Mine.SchDot", in: url) == "Templates/Mine copy 2.SchDot")
        #expect(try Data(contentsOf: url.appending(path: "Templates/Mine copy 2.SchDot")) == Data(contentsOf: picked))
        #expect(throws: ProjectTemplate.Failure.self) { try ProjectTemplate.duplicateSheetTemplate("Templates/Other.SchDot", in: url) }
        let loaded = try ProjectTemplate.load(from: url)
        #expect(loaded.schematic.sheetTemplate == nil && loaded.schematic.sheetTemplates?.map(\.path) == ["Templates/Mine.SchDot", "Templates/Mine copy.SchDot", "Templates/Mine copy 2.SchDot"])
    }

    @Test func aMissingLinkedLogoIsReportedAndLocateCopiesItBesideTheTemplate() async throws {
        let url = try template(); defer { remove(url) }
        let document = try SchematicDocument.newSheet(size: .a4), picked = url.deletingLastPathComponent().appending(path: "Linked.SchDot")
        var sheet = document.schematic
        let image = try SheetImage(data: try png(), filename: "logo.png")
        try sheet.insert(image.fragment(try image.placed(image.template(embedded: false), through: [.init(x: 0, y: 0), .init(x: 1_000_000, y: 1_000_000)])))
        try document.preservingData(sheet).write(to: picked)
        try await ProjectTemplate.setSheetTemplate(.importFile(picked), fileName: nil, in: url)
        var loaded = try ProjectTemplate.load(from: url)
        var report = try #require(ProjectTemplate.readSheetTemplates(loaded, issues: await loaded.check(in: url), in: url).first)
        #expect(report.linkedImages == ["logo.png"] && report.missingImages == ["logo.png"] && !report.hasLogo)
        let logo = url.deletingLastPathComponent().appending(path: "found.png")
        try png().write(to: logo)
        #expect(throws: ProjectTemplate.Failure.self) { try ProjectTemplate.locateLinkedImage("logo.png", for: "Templates/Linked.SchDot", from: picked, in: url) }
        try ProjectTemplate.locateLinkedImage("logo.png", for: "Templates/Linked.SchDot", from: logo, in: url)
        #expect(try Data(contentsOf: url.appending(path: "Templates/logo.png")) == png())
        loaded = try ProjectTemplate.load(from: url)
        report = try #require(ProjectTemplate.readSheetTemplates(loaded, issues: await loaded.check(in: url), in: url).first)
        #expect(report.missingImages.isEmpty && report.sheet?.imageAssets["logo.png"] != nil)
        #expect(throws: ProjectTemplate.Failure.self) { try ProjectTemplate.locateLinkedImage("logo.png", for: "Templates/Linked.SchDot", from: logo, in: url) }
        // Creation carries the found image beside the template copy, so the created sheet finds it.
        let parent = url.deletingLastPathComponent().appending(path: "out")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let project = try await ProjectTemplate.createProject(from: url, in: parent, options: loaded.defaultOptions(named: "P")).project.deletingLastPathComponent()
        #expect(FileManager.default.fileExists(atPath: project.appending(path: "Templates/logo.png").path))
        #expect(try SchematicDocument(contentsOf: project.appending(path: "[0] Top.SchDoc")).schematic.imageProblems.isEmpty)
    }

    @Test func theReportListsTheFontsTheLabelsUse() async throws {
        let url = try template(); defer { remove(url) }
        try await ProjectTemplate.setSheetTemplate(.generate(.init(company: "ACME")), fileName: "Gen", in: url)
        let loaded = try ProjectTemplate.load(from: url)
        let report = try #require(ProjectTemplate.readSheetTemplates(loaded, issues: [], in: url).first)
        #expect(report.fonts.hasPrefix("Times New Roman ") && report.fonts.contains("10 bold") && report.fonts.contains("15 bold") && report.fonts.components(separatedBy: "Times").count == 2)
    }
}
