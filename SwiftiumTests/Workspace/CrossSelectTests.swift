import Foundation
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditorPCB
import SwiftiumEditorWorkspace
import SwiftiumEditorSchematic
@testable import SwiftiumApp

/// Writes the U1 project (A.SchDoc, B.SchDoc, P.PcbDoc, P.PrjPcb) into a new temporary folder.
func writeCrossSelectProject(bom: Bool = false) throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for (name, uid, part) in [("A", "U1AAAAAA", 1), ("B", "U1BBBBBB", 2)] {
        var records = ["|RECORD=31", "|RECORD=1|UNIQUEID=\(uid)|PARTCOUNT=3|CURRENTPARTID=\(part)|SOURCELIBRARYNAME=L.SchLib|DESIGNITEMID=DUAL", "|RECORD=34|OWNERINDEX=1|TEXT=U1"]
        if bom && name == "A" {
            records += ["|RECORD=1|UNIQUEID=R2AAAAAA|SOURCELIBRARYNAME=L.SchLib|DESIGNITEMID=R", "|RECORD=34|OWNERINDEX=3|TEXT=R2"]
        }
        let text = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=\(records.count - 1)\n" + records.joined(separator: "\n") + "\n"
        try Data(text.utf8).write(to: folder.appending(path: "\(name).SchDoc"))
    }
    func le(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
    func props(_ text: String) -> [UInt8] { le(text.utf8.count + 1) + Array(text.utf8) + [0] }
    let track = [UInt8(1), 0x0C, 0] + [UInt8](repeating: 0xFF, count: 10) + [100, 200, 300, 400, 50].flatMap(le)
    try Data(TestCFB([
        ("Board6/Data", props("|LAYER1NAME=Top")), ("Tracks6/Data", [4] + le(track.count) + track),
        ("Components6/Data", props("|LAYER=TOP|X=0mil|Y=0mil|PATTERN=SOIC|SOURCEDESIGNATOR=U1|UNIQUEID=PCBU1|SOURCEUNIQUEID=\\U1AAAAAA")
            + (bom ? props("|LAYER=TOP|X=100mil|Y=100mil|PATTERN=R|SOURCEDESIGNATOR=R2|UNIQUEID=PCBR2|SOURCEUNIQUEID=\\R2AAAAAA") : [])),
    ]).bytes).write(to: folder.appending(path: "P.PcbDoc"))
    try Data("""
        [Design]
        [Document1]
        DocumentPath=A.SchDoc
        [Document2]
        DocumentPath=B.SchDoc
        [Document3]
        DocumentPath=P.PcbDoc
        [ProjectVariant1]
        Description=Lite
        VariationCount=0

        """.utf8).write(to: folder.appending(path: "P.PrjPcb"))
    if bom {
        let project = folder.appending(path: "P.PrjPcb")
        var data = try Data(contentsOf: project)
        data.append(Data("[Document4]\nDocumentPath=P.BomDoc\n".utf8)); try data.write(to: project)
        try Data(("|RECORD=BOM|VERSION=2\n|RECORD=CatalogItem|UNIQUEID=L.SchLib\\DUAL\n"
            + "|RECORD=CatalogItem|UNIQUEID=L.SchLib\\R\n").utf8).write(to: folder.appending(path: "P.BomDoc"))
    }
    return folder
}

/// BOM commands open the first sheet, select every unit, retain the other sheets and mirror multi-row PCB targets.
@MainActor @Test(.isolatedSettings, .hostedWindow) func bomFindInDesignSelectsEverySheetAndMultiRowPCBTarget() async throws {
    let folder = try writeCrossSelectProject(bom: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
    await model.openProject(folder.appending(path: "P.PrjPcb"))
    let project = try #require(model.projects.first)
    func until(_ done: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !done(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(done(), sourceLocation: sourceLocation)
    }
    let tabs = project.references.compactMap { DocumentTab(project: project.url, reference: $0) }
    let bom = try #require(tabs.first { $0.kind == .bom })
    model.open(bom)
    try await until {
        guard case .success(let table)?? = model.boms[bom] else { return false }
        return table.totalQuantity == 2
    }
    guard case .success(let table)?? = model.boms[bom] else { Issue.record("Missing BOM"); return }
    let u1 = try #require(table.lines.first { $0.designators == ["U1"] })
    let actions = BomActions(selection: [u1.id], perform: { model.revealBOM($0, in: bom, action: $1) })
    #if os(macOS)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let host = NSHostingView(rootView: VStack { actions }.environment(\.accessibilityEnabled, true))
    window.contentView = host; window.orderFrontRegardless()
    defer { window.contentView = nil; window.close() }
    let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
    let previous = NSApp.legacyAccessibilityValue(enhanced) ?? false
    NSApp.setLegacyAccessibilityValue(true, forAttribute: enhanced)
    defer { NSApp.setLegacyAccessibilityValue(previous, forAttribute: enhanced) }
    let root: NSObject = host
    func layout() { host.layoutSubtreeIfNeeded() }
    #else
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive })
    let previous = scene.windows.first { $0.isKeyWindow }
    let window = UIWindow(windowScene: scene), host = UIHostingController(rootView: VStack { actions }.environment(\.accessibilityEnabled, true))
    window.frame = scene.coordinateSpace.bounds
    window.rootViewController = host; window.makeKeyAndVisible()
    defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
    let root: NSObject = host.view
    func layout() { window.layoutIfNeeded(); host.view.layoutIfNeeded() }
    #endif
    // The menus offer Show in Design… (the Design Probe) and Go to Design only.
    try await until { layout(); return bomElement("bom-action-Show in Design…", in: root) != nil }
    #expect(bomElement("bom-action-Find in Design", in: root) == nil && bomElement("bom-action-Show on PCB", in: root) == nil)
    let show = try #require(bomElement("bom-action-Show in Design…", in: root))
    #if os(macOS)
    let press = NSSelectorFromString("accessibilityPerformPress")
    try #require(show.responds(to: press)); _ = show.perform(press)
    #else
    #expect(show.accessibilityActivate())
    #endif
    try await until { model.probe != nil }
    #expect(model.probe?.probe.components == ["U1"] && model.probe?.probe.sheets == 2)
    model.probe = nil
    // Go to Design: the first unit on its sheet, selected and framed.
    model.revealBOM([u1.id], in: bom, action: .go)
    try await until { model.selectedTab?.kind == .schematic }
    let a = try #require(model.selectedTab)
    try await until { model.viewers[a]?.scene != nil }
    let compiled = try #require(model.projects[0].compiled)
    let expected = table.designSelection([u1.id], in: compiled, firstOnly: true)
    #expect(model.viewers[a]?.selection == Set(expected.sheets[0].parts))
    #expect(model.viewers[a]?.controls.focus == 1)
    #expect(model.crossSelections[model.projects[0].url]?.bom?.sheets.count == 1)

    let all = Set(table.lines.map(\.id))
    model.revealBOM(all, in: bom, action: .go)
    let first = try #require(model.selectedTab.flatMap { model.viewers[$0] })
    #expect(first.selection.count == 1)
    #expect(model.crossSelections[model.projects[0].url]?.bom?.sheets.count == 1)
    // The PCB mirrors the BOM selection's components.
    let pcbTab = try #require(tabs.first { $0.kind == .pcb })
    model.open(pcbTab)
    let pcb = try #require(model.pcbViewers[pcbTab])
    try await until { pcb.model != nil && !pcb.selection.isEmpty }
    #expect(pcb.selection.count == model.crossSelections[model.projects[0].url]?.bom?.components.count)
    #expect(await model.closeAll())
}

