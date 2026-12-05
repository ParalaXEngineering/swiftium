import AltiumFormats
import CoreGraphics
import Foundation
import ImageIO
import SwiftiumDerived
import SwiftiumEditorWorkspace
import SwiftiumModel
@testable import SwiftiumSession
import Testing
import SwiftiumEditor

/// A `.PrjTpl` folder as a workspace document (start-page S1b, plan D7): one tab, navigator pages, toolbar commands.
@MainActor private func templateFixture() throws -> (root: URL, template: URL) {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let template = root.appending(path: "Starter.PrjTpl")
    try ProjectTemplate.writeStarter(to: template)
    return (root, template)
}

@MainActor private func templateTab(_ url: URL) -> DocumentTab { DocumentTab(template: URL(filePath: DocumentStore.locator(url.path))) }

@MainActor private func templateWait(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(8)
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(condition())
}

@Suite @MainActor struct ProjectTemplateTabTests {
    @Test(.isolatedSettings) func aTemplateFolderOpensOneTabOnHomeHoldingItsGrantUntilClosed() async throws {
        let (root, url) = try templateFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let scopes = SecurityScopes(), model = BoardViewModel(scopes: scopes, store: DocumentStore())
        model.startAccess = { _ in true }
        await model.openFile(url)
        let tab = templateTab(url)
        let template = try #require(model.templates[tab])
        #expect(model.tabs == [tab] && model.selectedTab == tab && template.page == .home && template.error == nil)
        #expect(model.windowTitle == "Starter")
        #expect(template.name == "Starter" && template.count(.sheets) == 1 && template.count(.stackups) == 0 && template.issues?.isEmpty == true)
        #expect(scopes.owners(of: url).contains(template.owner))
        // A navigator page row opens the tab on its page; reopening the folder selects the same tab.
        model.selectedTab = nil
        model.open(tab); template.page = .stackups
        #expect(model.selectedTab == tab && model.navigatorSelection == .templatePage(tab, .stackups))
        model.navigatorSelection = .templatePage(tab, .vias)
        #expect(template.page == .vias && model.navigatorSelection == .templatePage(tab, .vias))
        model.navigatorSelection = .document(tab)
        #expect(template.page == .home)
        template.page = .stackups
        await model.openFile(url)
        #expect(model.tabs == [tab] && model.templates[tab] === template && template.page == .stackups)
        model.closeTab(tab)
        #expect(model.templates.isEmpty && model.tabs.isEmpty && scopes.owners(of: url).isEmpty)
    }

    @Test(.isolatedSettings) func homeSummaryHasEightCellsAndReadsTheManifestDate() async throws {
        let (root, url) = try templateFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let template = ProjectTemplateViewModel(url: url, pickedURL: url, scopes: SecurityScopes())
        #expect(template.homeSummary.isEmpty && template.modified == nil)
        await template.load()
        let cells = template.homeSummary
        #expect(cells.count == 8 && cells[0].value == "1 sheet · no board" && cells[1].value == "None" && cells[3].value == "None")
        #expect(cells[2].value == "0 from 0 files" && cells[7].value == "Valid" && cells[5].name == "Component database")
        #expect(template.modified != nil && cells[6].value != "—")
    }

    @Test(.isolatedSettings) func templateCommandsAreAvailableOnATemplateTabAndCheckRereadsTheFolder() async throws {
        let (root, url) = try templateFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        var manifest = try ProjectTemplate.load(from: url)
        manifest.stackups = [.init(path: "Stackups/4-layer.stackup", include: true, isDefault: true)]
        try manifest.encoded().write(to: url.appending(path: ProjectTemplate.manifestName))
        let scopes = SecurityScopes(), model = BoardViewModel(scopes: scopes, store: DocumentStore())
        model.startAccess = { _ in true }
        var duplicating = false
        let context = CommandContext(model: model, duplicateTemplate: { duplicating = true })
        func command(_ id: String) throws -> EditorCommand { try #require(EditorCommand.all.first { $0.id == id }) }
        let ids = ["template.check", "template.duplicate", "template.create-project"]
        for id in ids { #expect(try !command(id).isAvailable(context)) }
        let template = try #require(await model.openTemplate(url))
        for id in ids { let shown = try command(id); #expect(shown.isAvailable(context) && shown.isEnabled(context)) }
        #expect(template.status("Stackups/4-layer.stackup")?.ok == false && template.fileCheck == "1 missing or unreadable")
        // The file appears: Check re-reads and shows the result on Home.
        try FileManager.default.createDirectory(at: url.appending(path: "Stackups"), withIntermediateDirectories: true)
        try Data().write(to: url.appending(path: "Stackups/4-layer.stackup"))
        template.page = .stackups
        try command("template.check").run(context)
        #expect(template.page == .home)
        try await templateWait { template.status("Stackups/4-layer.stackup")?.ok == true && !template.busy }
        try command("template.duplicate").run(context)
        try command("template.create-project").run(context)
        #expect(duplicating && model.projectCreation?.folder == template.url)
        model.projectCreation = nil
        // Another tab (here none) hides them again.
        model.selectedTab = nil
        for id in ids { #expect(try !command(id).isAvailable(context)) }
        // Close All releases the grant itself, while the template model is still alive.
        #expect(await model.closeAll())
        #expect(model.templates.isEmpty && template.isClosed && scopes.owners(of: url).isEmpty)
    }

    @Test(.isolatedSettings) func aLoadSupersededByANewerLoadOrByClosingTheTabPublishesNothing() async throws {
        let (root, url) = try templateFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let scopes = SecurityScopes(), model = BoardViewModel(scopes: scopes, store: DocumentStore())
        model.startAccess = { _ in true }
        let template = try #require(await model.openTemplate(url))
        let real = template.reader
        // A gated read that fails once released: published, it would show its error.
        func gated() -> AsyncStream<Void>.Continuation {
            let (gate, release) = AsyncStream.makeStream(of: Void.self)
            template.reader = { _ in for await _ in gate { break }; throw CocoaError(.fileReadUnknown) }
            return release
        }
        let release = gated()
        let stale = Task { await template.load() }
        try await templateWait { template.busy }
        template.reader = real
        #expect(await template.load())
        release.yield()
        #expect(await stale.value == false && template.error == nil && template.template?.name == "Starter")
        let releaseAfterClose = gated()
        let closed = Task { await template.load() }
        try await templateWait { template.busy }
        model.closeTab(templateTab(url))
        // The gated read keeps its own lease on the folder until it finishes.
        #expect(!scopes.owners(of: url).isEmpty)
        releaseAfterClose.yield()
        #expect(await closed.value == false && template.error == nil && !template.busy && scopes.owners(of: url).isEmpty)
    }

    @Test(.isolatedSettings) func duplicateWritesTheCopyAndOpensItAndAFailedLoadKeepsAnError() async throws {
        let (root, url) = try templateFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore())
        model.startAccess = { _ in true }
        let source = try #require(await model.openTemplate(url))
        await model.duplicateTemplate(templateTab(url), into: root)
        let copy = templateTab(root.appending(path: "Starter Copy.PrjTpl"))
        #expect(model.tabs.count == 2 && model.selectedTab == copy && model.templates[copy]?.template?.name == "Starter Copy")
        // The copy exists now: a second duplicate is refused and says so on the source.
        await model.duplicateTemplate(templateTab(url), into: root)
        #expect(source.error?.hasPrefix("Cannot duplicate") == true && model.tabs.count == 2 && model.selectedTab == templateTab(url) && source.page == .home)
        let broken = root.appending(path: "Broken.PrjTpl")
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        let failed = try #require(await model.openTemplate(broken))
        #expect(failed.template == nil && failed.error != nil && model.selectedTab == templateTab(broken))
    }

    @Test(.isolatedSettings) func starterAndItsDuplicateShowDistinctNamesAndRepeatedOpensKeepOneTab() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "tpl-dup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore())
        model.startAccess = { _ in true }
        model.builtInTemplates = root.appending(path: "Templates")
        // New Project's Create Project on Empty, twice: one tab (the dialog is left open, not cancelled).
        for _ in 0..<2 {
            await model.beginNewProject()
            let chooser = try #require(model.templateChooser)
            chooser.selection = chooser.builtIns.first { $0.builtIn == .empty }?.url
            await model.createFromChooser()
        }
        #expect(model.tabs.count == 1)
        model.projectCreation = nil
        let starterTab = try #require(model.selectedTab)
        await model.duplicateTemplate(starterTab, into: root)
        let names = model.tabs.compactMap { model.templates[$0]?.name }
        #expect(names.count == 2 && Set(names).count == 2, "names: \(names)")
    }
}

/// The Sheet Template page's actions (start-page S4): generate, remove, and the read the page shows.
@Suite @MainActor struct ProjectTemplateSheetTemplatePageTests {
    @Test func generateReadsBackAndRemoveClearsIt() async throws {
        let (root, url) = try templateFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = ProjectTemplateViewModel(url: url, pickedURL: url, scopes: SecurityScopes())
        #expect(await model.load() && model.sheetTemplateReport == nil)
        await model.generateSheetTemplate(.init(company: "ACME", size: .a3), fileName: "ACME")
        let report = try #require(model.sheetTemplateReport)
        #expect(model.sheetTemplateError == nil && report.path == "Templates/ACME.SchDot" && report.generated && report.error == nil)
        #expect(report.size == .a3 && report.fields.contains("=Title") && report.fields.contains("=SheetNumber") && !report.hasLogo && report.usedBy == 1)
        // A refused edit shows its reason and changes nothing.
        await model.generateSheetTemplate(.init(), fileName: "bad|name")
        #expect(model.sheetTemplateError != nil && model.sheetTemplateReport?.path == report.path)
        await model.removeSheetTemplate()
        #expect(model.sheetTemplateError == nil && model.sheetTemplateReport == nil && model.template?.schematic.titleBlock == nil)
    }

    @Test func aSecondImportIsAFurtherOneSelectedAndReplacingChangesTheDefault() async throws {
        let (root, url) = try templateFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let document = try SchematicDocument.newSheet(size: .a4)
        func picked(_ name: String) throws -> URL {
            let file = root.appending(path: name + ".SchDot")
            try document.preservingData(document.schematic).write(to: file)
            return file
        }
        let model = ProjectTemplateViewModel(url: url, pickedURL: url, scopes: SecurityScopes())
        #expect(await model.load())
        await model.importSheetTemplate(try picked("One"))
        #expect(model.sheetTemplateError == nil && model.sheetTemplateReport?.path == "Templates/One.SchDot" && model.sheetTemplateReport?.isDefault == true)
        await model.importSheetTemplate(try picked("Two"))
        let second = try #require(model.sheetTemplateReport)
        #expect(model.sheetTemplateError == nil && second.path == "Templates/Two.SchDot" && !second.isDefault)
        #expect(model.sheetTemplateReports.first(where: \.isDefault)?.path == "Templates/One.SchDot")
        await model.importSheetTemplate(try picked("Three"), replacing: true)
        #expect(model.sheetTemplateError == nil && model.sheetTemplateReports.first(where: \.isDefault)?.path == "Templates/Three.SchDot")
    }

    @Test func locateChangesThePreviewKeyOfTheSheetTemplateItem() async throws {
        let (root, url) = try templateFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let pixels = Data(repeating: 200, count: 16)
        let cg = try #require(CGImage(width: 2, height: 2, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 8, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: CGDataProvider(data: pixels as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let output = NSMutableData(), destination = try #require(CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, cg, nil); #expect(CGImageDestinationFinalize(destination))
        let png = output as Data
        let document = try SchematicDocument.newSheet(size: .a4), linked = root.appending(path: "Linked.SchDot")
        var sheet = document.schematic
        let image = try SheetImage(data: png, filename: "logo.png")
        try sheet.insert(image.fragment(try image.placed(image.template(embedded: false), through: [.init(x: 0, y: 0), .init(x: 1_000_000, y: 1_000_000)])))
        try document.preservingData(sheet).write(to: linked)
        let model = ProjectTemplateViewModel(url: url, pickedURL: url, scopes: SecurityScopes())
        #expect(await model.load())
        await model.importSheetTemplate(linked)
        model.page = .sheetTemplate
        #expect(model.sheetTemplateReport?.missingImages == ["logo.png"])
        let before = try #require(model.previewKey)
        let found = root.appending(path: "found.png")
        try png.write(to: found)
        await model.locateLinkedImage("logo.png", picked: found)
        #expect(model.sheetTemplateError == nil && model.sheetTemplateReport?.missingImages.isEmpty == true)
        #expect(model.previewKey != before)
    }
}

/// The template-wide unit: one formatter both ways, Home's toggle through the manifest, the pages and the board form following it.
@Suite @MainActor struct ProjectTemplateUnitTests {
    @Test func theFormatterGoesBothWays() {
        typealias M = ProjectTemplateViewModel
        #expect(M.length(25.4, .mil) == "1000 mil" && M.length(2, .mm) == "2 mm" && M.number(0.254, .mil) == "10")
        #expect(M.millimetres("1000", .mil) == 25.4 && M.millimetres("10 mil", .mm) == 0.254 && M.millimetres("2mm", .mil) == 2)
        #expect(M.millimetres("wide", .mm) == nil)
    }

    @Test(.isolatedSettings) func theToggleWritesTheUnitAndThePagesAndTheFormFollow() async throws {
        let (root, url) = try templateFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await ProjectTemplate.addStackup(.starter("4-layer"), named: "Four", to: url)
        let model = ProjectTemplateViewModel(url: url, pickedURL: url, scopes: SecurityScopes())
        #expect(await model.load())
        #expect(model.unit == .mm && model.boardPage.form.unit == .mm && model.boardPage.form.width == "80")
        await model.setUnit(.mil)
        #expect(model.unitError == nil && model.unit == .mil)
        #expect(try ProjectTemplate.load(from: url).unit == .mil)
        let stack = try #require(model.stackupRows.first?.stack)
        #expect(model.stackupRows.first?.thickness == PropertyFormat.length(stack.totalThicknessTicks, .mil))
        // The typed lengths are converted, and read back as the typed mm (to 1 µm) after a round trip.
        #expect(model.boardPage.form.unit == .mil && model.boardPage.form.width == ProjectTemplateViewModel.number(80, .mil))
        #expect(try model.boardPage.form.options().width == 80 && model.boardPage.form.options().edgeMargin == 0.25)
        await model.setUnit(.mm)
        #expect(model.boardPage.form.width == "80" && model.boardPage.form.holeDiameter == ProjectTemplateViewModel.number(3.2, .mm))
        // A built-in refuses the toggle; the unit stays.
        let manifest = url.appending(path: ProjectTemplate.manifestName)
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
        object["builtIn"] = ["name": "empty", "revision": 1]
        try JSONSerialization.data(withJSONObject: object).write(to: manifest)
        #expect(await model.load())
        await model.setUnit(.mil)
        #expect(model.unitError?.contains("Built-in template") == true && model.unit == .mm)
    }
}

/// The real canvas of Sheet Template, Default Sheets and Board Templates (`loadPreview`): the scene a document tab draws of the page's item.
@Suite @MainActor struct ProjectTemplatePreviewTests {
    @Test(.isolatedSettings) func thePageItemIsDrawnAsItsDocumentTabDrawsIt() async throws {
        let (root, url) = try templateFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await ProjectTemplate.addBoard(.init(width: 80, height: 60, cornerRadius: 2, holeDiameter: 3.2, holeInset: 4), named: "Rect", to: url)
        let model = ProjectTemplateViewModel(url: url, pickedURL: url, scopes: SecurityScopes())
        #expect(await model.load())
        // Home has no canvas: nothing is drawn and the View menu's zoom has no target.
        await model.loadPreview()
        #expect(model.previewKey == nil && model.previewScene == nil && model.shownCanvasControls == nil)
        // A board: its PcbDoc's scene, the outline on Mechanical 4 `Board` and the guides on the Templates layer, named as in the file.
        model.page = .boards
        await model.loadPreview()
        let board = try #require(model.previewScene), outline = PcbLayer(0x0102_0004), templates = PcbLayer(0x0102_0007)
        #expect(model.previewError == nil && model.shownCanvasControls === model.previewControls)
        #expect(board.objects.contains { $0.layer.pcb == outline } && board.objects.contains { $0.layer.pcb == templates })
        #expect(model.previewLayerNames[outline] == "Board" && model.previewLayerNames[templates] == "Templates")
        // The root sheet as creation writes it; the generated sheet template adds its title block.
        model.page = .sheets
        await model.loadPreview()
        let bare = try #require(model.previewScene).objects.count
        #expect(bare > 0 && model.previewLayerNames.isEmpty)
        await model.generateSheetTemplate(.init(company: "ACME", size: .a3), fileName: "ACME")
        await model.loadPreview()
        #expect(try #require(model.previewScene).objects.count > bare)
        model.page = .sheetTemplate
        await model.loadPreview()
        #expect(model.previewScene?.objects.isEmpty == false && model.previewError == nil)
    }

    /// Every item of the three canvas pages is built ahead, so picking another item or page shows its own scene at once (each
    /// build its own canvas revision); after an edit an item shows its previous build until the rebuild publishes.
    @Test(.isolatedSettings) func everyItemIsBuiltAheadAndShownAtOnce() async throws {
        let (root, url) = try templateFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await ProjectTemplate.addBoard(.init(width: 80, height: 60, cornerRadius: 2, holeDiameter: 3.2, holeInset: 4), named: "Rect", to: url)
        let model = ProjectTemplateViewModel(url: url, pickedURL: url, scopes: SecurityScopes())
        #expect(await model.load())
        await model.addSheet(name: "Power", kind: nil, size: nil, template: nil, content: nil)
        // Nothing drawable (no sheet template): no key, nothing loading.
        model.page = .sheetTemplate
        #expect(model.previewKey == nil && model.previewScene == nil && !model.previewLoading)
        model.page = .sheets
        #expect(model.previewLoading && model.previewScene == nil)
        await model.loadPreview()
        let top = try #require(model.previewScene)
        #expect(!model.previewLoading && model.previewControls.fitAll)
        model.sheetSelection = 1
        let power = try #require(model.previewScene)
        #expect(power.document != top.document && !model.previewLoading && model.previewError == nil)
        model.page = .boards
        #expect(model.previewScene != nil && !model.previewLoading)
        #expect(Set(model.previews.values.map(\.revision)).count == model.previews.count)
        // An edit: the same item shows its previous build while it is built again.
        model.page = .sheets
        model.sheetSelection = 0
        await model.generateSheetTemplate(.init(company: "ACME", size: .a3), fileName: "ACME")
        #expect(model.previewLoading && model.previewScene?.document == top.document)
        await model.loadPreview()
        #expect(!model.previewLoading && model.previewScene?.document != top.document)
    }

    /// An item that failed to build shows its error; another item of the page never shows it.
    @Test(.isolatedSettings) func anotherItemDoesNotShowThePreviousItemsError() async throws {
        let (root, url) = try templateFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let form = BoardGenerator.Options(width: 80, height: 60, cornerRadius: 2, holeDiameter: 3.2, holeInset: 4)
        try await ProjectTemplate.addBoard(form, named: "A", to: url)
        try await ProjectTemplate.addBoard(form, named: "B", to: url)
        let model = ProjectTemplateViewModel(url: url, pickedURL: url, scopes: SecurityScopes())
        #expect(await model.load())
        model.page = .boards
        let rows = model.boardRows
        #expect(rows.count == 2)
        // Readable at load, unreadable by the time the preview builds.
        try Data("not a pcb".utf8).write(to: url.appending(path: rows[0].path))
        model.boardPage.selection = rows[0].index
        await model.loadPreview()
        #expect(model.previewScene == nil && model.previewError != nil)
        model.boardPage.selection = rows[1].index
        #expect(model.previewScene != nil && model.previewError == nil)
    }
}
