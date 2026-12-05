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

@Suite struct SheetTemplateGeneratorTests {
    /// A generated PNG of `width` x `height` red pixels.
    private func png(width: Int = 4, height: Int = 4) throws -> Data {
        let pixels = Data([UInt8](repeating: 0, count: width * height * 4).enumerated().map { $0.offset % 4 == 0 || $0.offset % 4 == 3 ? 255 : 0 })
        let image = try #require(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: CGDataProvider(data: pixels as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let output = NSMutableData(), destination = try #require(CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil); #expect(CGImageDestinationFinalize(destination))
        return output as Data
    }
    private func folder() throws -> URL {
        let url = Corpus.package.appending(path: ".build/sheet-template/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true); return url
    }
    private func texts(_ sheet: Schematic) -> [String] { sheet.drawingOrder.compactMap { sheet.nodes[$0] }.filter { $0.record == .label }.map(text) }
    private func text(_ node: SchematicNode) -> String { if case let .text(value) = node.content { value } else { "" } }
    private func root(_ sheet: Schematic) -> SchematicNode { sheet.nodes[sheet.drawingOrder[0]]! }

    @Test func logoReplacesCompanyText() throws {
        #expect(!texts(try SheetTemplateGenerator.schematic(.init(company: "ACME", logo: try png()))).contains("ACME"))
        #expect(texts(try SheetTemplateGenerator.schematic(.init(company: "ACME"))).contains("ACME"))
    }

    @Test func writtenTemplateReopensWithBlockFontsLogoAndParameters() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "ACME.SchDot")
        let logo = try png()
        try await SheetTemplateGenerator.write(.init(company: "ACME", logo: logo, size: .a3), to: url)
        let document = try SchematicDocument(contentsOf: url), sheet = document.schematic
        #expect(document.problems.isEmpty)
        let node = root(sheet)
        guard case let .sheet(w, h, fonts) = node.content else { Issue.record("Missing sheet"); return }
        #expect(w == SchematicSheetSize.a3.dimensions.width && h == SchematicSheetSize.a3.dimensions.height)
        #expect(node.properties["SHEETSTYLE"] == "1" && node.properties["WORKSPACEORIENTATION"] == "0" && node.properties["BORDERON"] == "T" && node.properties["TITLEBLOCKON"] == "F")
        #expect(fonts == [SchematicFont(), SchematicFont(bold: true), SchematicFont(size: 15, bold: true)])
        let labels = texts(sheet)
        for special in SheetTemplateGenerator.specialString.values + ["=SheetTotal"] { #expect(labels.contains(special), "\(special)") }
        for label in ["Project:", "Author:", "Date:", "Revision:", "Status:", "Variant:", "Checked:", "Sheet", "of"] { #expect(labels.contains(label), "\(label)") }
        let title = try #require(sheet.drawingOrder.compactMap { sheet.nodes[$0] }.first { text($0) == "=Title" })
        #expect(title.font == 3 && title.justification == 3)
        #expect(sheet.drawingOrder.filter { sheet.nodes[$0]?.record == .line }.count == 7)
        // Every record lies inside the sheet; the block ends on the A3 border (20 units) at the bottom right.
        let unit: Int64 = 100_000, margin: Int64 = 20
        var maxX: Int64 = 0, minY = h
        for id in sheet.drawingOrder.dropFirst() {
            let n = sheet.nodes[id]!
            #expect((0...w).contains(n.location.x) && (0...h).contains(n.location.y))
            if case let .path(points, _) = n.content { for p in points { maxX = max(maxX, p.x); minY = min(minY, p.y) } }
        }
        #expect(maxX == w - margin * unit && minY == margin * unit)
        let images = sheet.drawingOrder.compactMap { sheet.nodes[$0] }.filter { $0.record == .image }
        #expect(images.count == 1 && images.first?.properties["EMBEDIMAGE"] == "T" && images.first?.properties["FILENAME"] == "TitleBlockLogo.png")
        let bytes = try #require(sheet.embeddedImages["TitleBlockLogo.png"])
        let decoded = try SchematicImageData(bytes)
        #expect(bytes.starts(with: [0x42, 0x4D]) && decoded.width == 4)
        if case let .image(corner) = images[0].content {
            #expect(images[0].location.x > (w / unit - margin - 230) * unit && corner.x < (w / unit - margin) * unit && corner.y < (margin + 60) * unit)
        } else { Issue.record("Image has no corner") }
        let parameters = SchematicObjects(sheet).parameters(of: sheet.drawingOrder[0])
        #expect(Dictionary(uniqueKeysWithValues: parameters.map { ($0.name, $0.value) }) == ["Title": "", "Author": "*", "CheckedBy": "*"])
        #expect(sheet.drawingOrder.compactMap { sheet.nodes[$0] }.filter { $0.record == .parameter }.allSatisfy { $0.hidden })
        // Portrait swaps the sheet and keeps the block inside it.
        let portrait = folder.appending(path: "Portrait.SchDot")
        try await SheetTemplateGenerator.write(.init(size: .a4, landscape: false), to: portrait)
        let p = try SchematicDocument(contentsOf: portrait).schematic
        guard case let .sheet(pw, ph, _) = root(p).content else { Issue.record("Missing sheet"); return }
        #expect(root(p).properties["WORKSPACEORIENTATION"] == "1" && pw == SchematicSheetSize.a4.dimensions.height && ph == SchematicSheetSize.a4.dimensions.width)
        #expect(p.drawingOrder.dropFirst().allSatisfy { (0...pw).contains(p.nodes[$0]!.location.x) && (0...ph).contains(p.nodes[$0]!.location.y) })
    }

    @Test func appliedToANewSheetLikeAnAltiumTemplate() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let template = folder.appending(path: "T.SchDot"), sheetURL = folder.appending(path: "Top.SchDoc")
        try await SheetTemplateGenerator.write(.init(company: "ACME", logo: try png(), size: .a4), to: template)
        try await SheetFile.create(at: sheetURL, size: .a4, template: template, parameters: ["SwiftiumSheetKind": "top"])
        let sheet = try SchematicDocument(contentsOf: sheetURL).schematic, node = root(sheet)
        #expect(node.properties["TEMPLATEFILENAME"] == "T.SchDot" && node.properties["SHOWTEMPLATEGRAPHICS"] == "T" && node.properties["TITLEBLOCKON"] == "F")
        let anchors = sheet.drawingOrder.filter { sheet.nodes[$0]?.record == .template }
        #expect(anchors.count == 1)
        let owned = sheet.drawingOrder.filter { sheet.nodes[$0]?.parent == anchors.first }
        #expect(owned.filter { sheet.nodes[$0]?.record == .line }.count == 7 && owned.filter { sheet.nodes[$0]?.record == .image }.count == 1)
        #expect(texts(sheet).contains("=Title") && !texts(sheet).contains("ACME"))
        #expect(sheet.embeddedImages["TitleBlockLogo.png"] != nil)
        guard case let .sheet(_, _, fonts) = node.content else { Issue.record("Missing sheet"); return }
        #expect(fonts.contains(SchematicFont(size: 15, bold: true)))
        let names = Set(SchematicObjects(sheet).parameters(of: sheet.drawingOrder[0]).map(\.name))
        #expect(names.isSuperset(of: ["Title", "Author", "CheckedBy", "SwiftiumSheetKind"]))
        // Author and CheckedBy are `*` on the sheet: the project's values show.
        let resolver = TextResolver(projectParameters: ["Author": "Ada", "CheckedBy": "Bob"]), objects = SchematicObjects(sheet)
        #expect(resolver.resolve("=Author", owner: nil, in: objects) == "Ada" && resolver.resolve("=CheckedBy", owner: nil, in: objects) == "Bob")
        #expect(SchematicSceneBuilder.build(sheet).objects.contains { if case let .text(t) = $0.geometry { return t.text == "Project:" }; return false })
    }

    @Test func defaultCompanySystemFontAndFieldSubset() throws {
        let sheet = try SheetTemplateGenerator.schematic(.init(fields: [.project], font: .system))
        let labels = texts(sheet)
        #expect(labels.contains("=ProjectName") && labels.contains("=SheetNumber") && labels.contains("=SheetTotal"))
        for gone in ["=Title", "=Author", "=CheckedBy", "=CurrentDate", "=PRJ_Revision", "=PRJ_Status", "=VariantName", "Date:"] { #expect(!labels.contains(gone), "\(gone)") }
        guard case let .sheet(_, _, fonts) = root(sheet).content else { Issue.record("Missing sheet"); return }
        #expect(fonts == [SchematicFont()])
        #expect(sheet.drawingOrder.compactMap { sheet.nodes[$0] }.filter { $0.record == .label }.allSatisfy { $0.font == 1 })
        #expect(!sheet.drawingOrder.contains { [.image, .parameter].contains(sheet.nodes[$0]?.record) })
        #expect(sheet.drawingOrder.filter { sheet.nodes[$0]?.record == .line }.count == 7)
        // Every standard size holds the block.
        for size in SchematicSheetSize.allCases { _ = try SheetTemplateGenerator.schematic(.init(size: size)); _ = try SheetTemplateGenerator.schematic(.init(size: size, landscape: false)) }
    }

    @Test func refusals() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        #expect(throws: CommandError.self) { try SheetTemplateGenerator.schematic(.init(logo: Data(count: SheetTemplateGenerator.logoByteLimit + 1))) }
        #expect(throws: CommandError.self) { try SheetTemplateGenerator.schematic(.init(logo: try png(width: 2001, height: 1))) }
        #expect(throws: CommandError.self) { try SheetTemplateGenerator.schematic(.init(logo: Data("not an image".utf8))) }
        let url = folder.appending(path: "T.SchDot")
        await #expect(throws: CommandError.self) { try await SheetTemplateGenerator.write(.init(), to: folder.appending(path: "T.SchDoc")) }
        for bad in ["CON.SchDot", "com1.SchDot", "a|b.SchDot"] { await #expect(throws: CommandError.self) { try await SheetTemplateGenerator.write(.init(), to: folder.appending(path: bad)) } }
        try await SheetTemplateGenerator.write(.init(), to: url)
        let first = try Data(contentsOf: url)
        await #expect(throws: CommandError.self) { try await SheetTemplateGenerator.write(.init(company: "Other"), to: url) }
        #expect(try Data(contentsOf: url) == first)
        try await SheetTemplateGenerator.write(.init(company: "Other"), to: url, replacing: true)
        #expect(texts(try SchematicDocument(contentsOf: url).schematic).contains("Other"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["T.SchDot"])
    }
}
