import Foundation
import SwiftiumEditor
import SwiftiumEditorLibrary
import AltiumFormats
import SwiftiumDerived
import SwiftiumModel
import SwiftiumEditorSchematic
@testable import SwiftiumSession
import SwiftiumTestSupport
import SwiftUI
import Testing
import SwiftiumEditor
@testable import SwiftiumApp
import SwiftiumEditorWorkspace
import ParalaXSwiftUI

private func pickerLibrary(_ name: String, description: String = "A distinct description", footprint: String = "FP", partCount: Int = 1) -> Data {
    func prop(_ value: String) -> [UInt8] {
        let bytes = Array((value + "\0").data(using: .windowsCP1252)!), count = UInt32(bytes.count)
        return (0..<4).map { UInt8(truncatingIfNeeded: count >> ($0 * 8)) } + bytes
    }
    return Data(TestCFB([
        ("FileHeader", prop("|HEADER=Protel for Windows - Schematic Library Editor Binary File Version 5.0|COMPCOUNT=1|LIBREF0=\(name)|COMPDESCR0=\(description)|")),
        ("\(name)/Data", prop("|RECORD=1|LIBREFERENCE=\(name)|COMPONENTDESCRIPTION=\(description)|PARTCOUNT=\(partCount + 1)|DISPLAYMODECOUNT=1|HELPURL=www.example.test/datasheet.pdf|")
            + prop("|RECORD=34|OWNERINDEX=0|TEXT=U?|")
            + prop("|RECORD=13|OWNERINDEX=0|LOCATION.X=0|LOCATION.Y=0|CORNER.X=10|CORNER.Y=0|")
            + prop("|RECORD=41|OWNERINDEX=0|NAME=Value|TEXT=original|")
            + prop("|RECORD=44|OWNERINDEX=0|")
            + prop("|RECORD=45|OWNERINDEX=4|MODELNAME=\(footprint)|MODELTYPE=PCBLIB|ISCURRENT=T|DATAFILECOUNT=1|MODELDATAFILEENTITY0=\(footprint)|MODELDATAFILEKIND0=PCBLib|USECOMPONENTLIBRARY=T|DATALINKSLOCKED=T|DATABASEDATALINKSLOCKED=T|")
            + prop("|RECORD=46|OWNERINDEX=5|") + prop("|RECORD=48|OWNERINDEX=5|")),
    ]).bytes)
}
@MainActor private func pickerWait(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    for _ in 0..<400 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
    #expect(condition(), sourceLocation: sourceLocation)
}
extension PartPicker {
    /// The loaded rows of the shown table, in tree order (folded groups included).
    var rows: [PartQueryRow] {
        func walk(_ group: PartQueryGroup) -> [PartQueryRow] { group.rows + group.groups.flatMap(walk) }
        return result.map { walk($0.tree) } ?? []
    }
    func table(_ name: String) -> PartCategoryID? { categories.first { $0.name == name }?.id }
}
@MainActor private func pickerWindow(project: Bool = true, store: DocumentStore = .shared) async throws -> (BoardViewModel, SheetViewer, URL) {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try binarySchematic("|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0\n|RECORD=31\n").write(to: folder.appending(path: "Sheet.SchDoc"))
    try pickerLibrary("First").write(to: folder.appending(path: "A.SchLib"))
    try pickerLibrary("Chosen", description: "Découpling component", footprint: "ChosenFootprint").write(to: folder.appending(path: "B.SchLib"))
    let settings = LibrarySettingsModel(url: folder.appending(path: "libraries.json"))
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: settings, store: store)
    if project {
        let url = folder.appending(path: "Project.PrjPcb")
        try Data("[Design]\n[Document1]\nDocumentPath=Sheet.SchDoc\n[Document2]\nDocumentPath=A.SchLib\n[Document3]\nDocumentPath=B.SchLib\n".utf8).write(to: url)
        await model.openProject(url)
        let p = try #require(model.projects.first)
        model.open(try #require(p.references.compactMap { DocumentTab(project: p.url, reference: $0) }.first { $0.kind == .schematic }))
    } else { await model.openDocument(folder.appending(path: "Sheet.SchDoc")) }
    let viewer = try #require(model.selectedTab.flatMap { model.viewers[$0] })
    try await pickerWait { viewer.document != nil && viewer.scene != nil }
    return (model, viewer, folder)
}

/// Q12: the Place Part sheet is 85 % x 88 % of its window; under 1000 pt it stacks (the owner's Mac sheet once opened narrow).
/// The Kit's column rule cannot import the package: its three-column width must stay the modal's stacking width.
@Test func placePartColumnsSwitchWhereTheModalStacks() {
    #expect(ModalLayout.placePart.stackedBelow == PartPickerLayout.threeColumnsFrom)
}

@MainActor @Test(.hostedWindow) func placePartModalFollowsThePresentingWindow() async throws {
    let (model, _, folder) = try await pickerWindow()
    defer { try? FileManager.default.removeItem(at: folder) }
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model)
    try await pickerWait { !picker.busy && picker.result != nil }
    let modal = PartPickerView(picker: picker, model: model)
    func near(_ a: CGSize, _ b: CGSize) -> Bool { abs(a.width - b.width) < 1 && abs(a.height - b.height) < 1 }
    #if os(macOS)
    let window = try await modalWindow(modal, size: CGSize(width: 1200, height: 800))
    defer { closeModalWindow(window) }
    #expect(near(modalSize(window), CGSize(width: 1020, height: 704)), "\(modalSize(window))")
    #expect(PartPickerLayout.columns(for: modalSize(window).width) == .threeColumns)
    try modalShot(window, name: "Q12-ui-mac-placepart-1200x800")
    let expected = ModalLayout.placePart.size(in: CGSize(width: 1000, height: 700))
    try await resizeModalWindow(window, to: CGSize(width: 1000, height: 700), expecting: expected)
    #expect(near(modalSize(window), expected), "\(modalSize(window)) vs \(expected)")
    #expect(PartPickerLayout.columns(for: modalSize(window).width) == .detailBelow)
    try modalShot(window, name: "Q12-ui-mac-placepart-1000x700")
    // A short window: the detail pane shares the 440 pt modal with the results.
    let short = ModalLayout.placePart.size(in: CGSize(width: 1000, height: 500))
    try await resizeModalWindow(window, to: CGSize(width: 1000, height: 500), expecting: short)
    #expect(near(modalSize(window), CGSize(width: 850, height: 440)), "\(modalSize(window))")
    try modalShot(window, name: "Q12-ui-mac-placepart-1000x500")
    #else
    let window = try await modalWindow(modal)
    try await rotate(window, landscape: false)
    let portrait = modalSize(window)
    #expect(near(portrait, ModalLayout.placePart.size(in: window.bounds.size)), "\(portrait) in \(window.bounds.size)")
    #expect(PartPickerLayout.columns(for: portrait.width) != .threeColumns)
    try modalShot(window, name: "Q12-ui-ipad-placepart-portrait")
    try await rotate(window, landscape: true)
    let landscape = modalSize(window)
    #expect(near(landscape, ModalLayout.placePart.size(in: window.bounds.size)) && !near(landscape, portrait), "\(landscape) in \(window.bounds.size)")
    #expect(PartPickerLayout.columns(for: landscape.width) == .threeColumns)
    try modalShot(window, name: "Q12-ui-ipad-placepart-landscape")
    // Back to portrait: a growing window is followed too.
    try await rotate(window, landscape: false)
    #expect(near(modalSize(window), portrait), "\(modalSize(window))")
    await closeModalWindow(window)
    #endif
    model.cancelPartPicker(picker); await picker.close()
    #expect(await model.closeAll())
}

/// N3's query fixture (Parts with mapped Description/Value, keyless BOM_CON) as an enabled offline DbLib with its symbol.
@MainActor private func pickerQueryLibrary(_ model: BoardViewModel, extraRows: Int = 0, sql: String = "") async throws -> URL {
    let catalog = try CatalogFixture.makePartQuery(extraRows: extraRows), root = catalog.deletingLastPathComponent()
    try CatalogFixture.execute(catalog, sql: "UPDATE Parts SET MPN='PART-' || __swiftium_id WHERE __swiftium_id IN (7,11);" + sql)
    try pickerLibrary("S").write(to: root.appending(path: "part.SchLib"))
    let source = try CatalogFixture.makeDbLib(for: catalog)
    await model.librarySettings.add([source])
    let entry = try #require(model.librarySettings.libraries.first)
    await model.librarySettings.setLocation(entry.library.id, role: .catalog, url: catalog)
    await model.librarySettings.setLocation(entry.library.id, role: .libraryRoot, url: root)
    return root
}

@MainActor @Test(.hostedWindow, .enabled(if: shotsEnabled)) func placePartManyUnitsWrapInDetailColumn() async throws {
    let (model, _, folder) = try await pickerWindow(project: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "A.SchLib")
    try pickerLibrary("First", partCount: 16).write(to: file)
    await model.librarySettings.add([file])
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model)
    try await pickerWait { !picker.busy && picker.partCount == 16 }
    try await shot(PartPickerView(picker: picker, model: model), size: .init(width: 1180, height: 760), name: "picker-unit-flow")
    model.cancelPartPicker(picker); await picker.close()
    #expect(await model.closeAll())
}

#if os(iOS)
import UIKit
import SwiftUI

@MainActor @Test(.hostedWindow) func placePartPreviewKeepsSearchKeyboardFocusWhileTyping() async throws {
    let (model, _, folder) = try await pickerWindow()
    defer { try? FileManager.default.removeItem(at: folder) }
    model.choosePart(); let picker = try #require(model.partPicker)
    func activeScene() -> UIWindowScene? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
    }
    try await pickerWait { activeScene() != nil }
    let scene = try #require(activeScene())
    let previousKeyWindow = scene.windows.first { $0.isKeyWindow }
    let window = UIWindow(windowScene: scene)
    let host = UIViewController()
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
        host.dismiss(animated: false)
        window.isHidden = true; window.rootViewController = nil
        previousKeyWindow?.makeKey()
    }
    try await pickerWait { host.view.window === window }
    let sheet = UIHostingController(rootView: PartPickerView(picker: picker, model: model))
    sheet.modalPresentationStyle = .pageSheet
    host.present(sheet, animated: false)
    try await pickerWait { sheet.view.window === window }
    func searchField(_ view: UIView) -> UITextField? {
        if let field = view as? UITextField { return field }
        return view.subviews.lazy.compactMap { searchField($0) }.first
    }
    func canvas(_ view: UIView) -> BoardCanvasView? {
        if let canvas = view as? BoardCanvasView, canvas.window != nil { return canvas }
        return view.subviews.lazy.compactMap { canvas($0) }.first
    }
    try await pickerWait { searchField(window)?.isFirstResponder == true }
    let field = try #require(searchField(window))
    field.insertText("Fir")
    try await pickerWait { !picker.busy && picker.choice?.item.name == "First" && picker.scene != nil }
    try await pickerWait { canvas(window) != nil }
    let firstCanvas = try #require(canvas(window))
    #expect(field.isFirstResponder)
    // Text only the other table matches shows that table and its first part's symbol.
    for _ in 0..<3 { field.deleteBackward() }
    field.insertText("Cho")
    try await pickerWait { picker.query == "Cho" && !picker.busy && picker.choice?.item.name == "Chosen" && picker.scene != nil }
    try await pickerWait { canvas(window) != nil && canvas(window) !== firstCanvas }
    #expect(field.isFirstResponder)
    field.insertText("sen")
    #expect(picker.query == "Chosen")
    model.cancelPartPicker(picker); await picker.close()
    #expect(await model.closeAll())
}
#endif

/// L3: Place Part on a live DbLib over the stub backend (`DocumentStore(connectLive:)`): it searches the table, Refresh keeps text,
/// table and selection, and a failed refresh shows the failed status (no cached copy).
@MainActor @Test func placePartSearchesAndRefreshesALiveDbLibOnTheStubBackend() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "live-" + UUID().uuidString, directoryHint: .isDirectory)
    let live = try stubLiveDbLib(in: root)
    let (model, _, folder) = try await pickerWindow(project: false, store: live.store)
    defer { try? FileManager.default.removeItem(at: folder); try? FileManager.default.removeItem(at: root) }
    await model.librarySettings.add([live.source])
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model)
    picker.query = "café"  // the stub's SQLite LIKE folds ASCII case only, not the accent (owner Q5)
    try await pickerWait { !picker.busy && picker.result?.total == 1 && picker.selection != nil }
    let table = picker.category, selected = picker.selection
    guard case .connected? = picker.liveStatus else { Issue.record("Missing live status: \(picker.issues)"); return }
    picker.refreshLive()
    try await pickerWait { !picker.refreshingLive && !picker.busy }
    #expect(picker.query == "café" && picker.category == table && picker.selection == selected && picker.result?.total == 1 && picker.liveIssue == nil)
    live.stub.failNext(DatabaseConnectionError(status: unreachable))
    picker.refreshLive()
    try await pickerWait { !picker.refreshingLive && !picker.busy }
    #expect(picker.liveStatus == unreachable && picker.liveIssue != nil && picker.query == "café" && picker.category == table)
    model.cancelPartPicker(picker); await picker.close()
    #expect(await model.closeAll())
}

@MainActor @Test(.hostedWindow, .enabled(if: shotsEnabled)) func placePartLiveRefreshScreenshot() async throws {
    // A live DbLib over the stub backend on both platforms (the sandboxed Mac host cannot listen for the fake server).
    let root = FileManager.default.temporaryDirectory.appending(path: "live-" + UUID().uuidString, directoryHint: .isDirectory)
    let live = try stubLiveDbLib(in: root)
    let (model, _, folder) = try await pickerWindow(project: false, store: live.store)
    #if os(macOS)
    let size = ModalLayout.placePart.size(in: CGSize(width: 1440, height: 900))
    #else
    let size = CGSize(width: 1180, height: 760)
    #endif
    defer { try? FileManager.default.removeItem(at: folder); try? FileManager.default.removeItem(at: root) }
    await model.librarySettings.add([live.source])
    model.choosePart(); let picker = try #require(model.partPicker)
    await picker.load(model: model)
    try await pickerWait { !picker.busy && picker.liveStatus != nil }
    try await shot(PartPickerView(picker: picker, model: model), size: size, name: "N6-ui-\(shotPlatform)-placepart-refresh")
    model.cancelPartPicker(picker); await picker.close()
    #expect(await model.closeAll())
}

@Test func placePartArrowKeysIgnoreModifiedArrows() {
    #expect(PartPickerView.isPlain([]) && PartPickerView.isPlain([.numericPad, EventModifiers(rawValue: 1 << 6)]) && PartPickerView.isPlain(.capsLock))
    #expect(!PartPickerView.isPlain(.command) && !PartPickerView.isPlain(.shift) && !PartPickerView.isPlain([.option, .numericPad]))
}
