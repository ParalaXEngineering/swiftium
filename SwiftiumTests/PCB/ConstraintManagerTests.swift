import AltiumFormats
import SwiftiumEditorWorkspace
import SwiftiumEditorLibrary
import SwiftiumEditorPCB
import Foundation
import SwiftiumModel
import SwiftiumDerived
import SwiftiumSession
import SwiftiumTestSupport
import SwiftUI
import Testing
@testable import SwiftiumApp
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import SwiftiumEditor

private func fixtureBoard() -> [UInt8] { constraintFixtureBoard() }

/// A project of one board (`bytes`) with its Constraint Manager tab open and loaded.
@MainActor private func openConstraints(_ bytes: [UInt8]) async throws -> (model: BoardViewModel, folder: URL, pcb: DocumentTab, tab: DocumentTab, content: ConstraintsContent) {
    let (folder, _) = try pcbProject(bytes)
    let url = folder.appending(path: "P.PrjPcb")
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
    await model.openProject(url)
    let pcb = try #require(model.projects.first?.references.compactMap { DocumentTab(project: url, reference: $0) }.first { $0.kind == .pcb })
    let tab = DocumentTab(rulesOf: pcb)
    model.open(tab)
    let deadline = ContinuousClock.now + .seconds(60)
    while model.rules[tab].flatMap({ $0 }) == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    let content = try #require(model.rules[tab].flatMap { $0 }.flatMap { try? $0.get() }, "Constraints did not load: \(String(describing: model.rules[tab]))")
    return (model, folder, pcb, tab, content)
}

private func flat(_ rows: [PcbConstraintView.Row]) -> [PcbConstraintView.Row] { rows.flatMap { [$0] + flat($0.children) } }

@MainActor @Suite struct ConstraintManagerTests {
    /// The navigator shows the PCB's design rows, with the saved class and pair counts once loaded (the tab's loader facts: package
    /// `BoardViewModelConstraintManagerTests`).
    @Test(.isolatedSettings, .hostedWindow) func constraintTabLoadsAndNavigatorShowsDesignRows() async throws {
        let (folder, _) = try pcbProject(fixtureBoard())
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "P.PrjPcb")
        let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
        await model.openProject(url)
        let pcb = try #require(model.projects.first?.references.compactMap { DocumentTab(project: url, reference: $0) }.first { $0.kind == .pcb })
        let tab = DocumentTab(rulesOf: pcb)
        let (root, layout, close) = try host(EditorShell(model: model))
        defer { close() }
        try await until(layout) { model.navigatorBoardNets[pcb] != nil }
        try await until(layout) { bomElement("navigator-net-classes", in: root) != nil }
        for id in ["navigator-net-classes", "navigator-differential-pairs"] { #expect(bomElement(id, in: root) != nil, "\(id)") }
        model.open(tab)
        try await until(layout, seconds: 30) { model.rules[tab].flatMap { $0 } != nil }
        try await until(layout) { label(bomElement("navigator-net-classes", in: root)) == "Net Classes, 3" }
        #expect(label(bomElement("navigator-differential-pairs", in: root)) == "Differential Pairs, 1")
        #expect(bomElement("navigator-impedance-profiles", in: root) == nil)
        model.closeTab(tab)
    }

    /// Screenshots (SWIFTIUM_SHOTS=1): By Object (Physical) and By Rule (Width), each with the selection bar and its cluster,
    /// on Urukul when the corpus is present (else the fixture).
    @Test(.isolatedSettings, .hostedWindow) func screenshots() async throws {
        guard shotsEnabled else { return }
        // The test process's own settings store (never the user's): the views read it when they render.
        let previous = EditorSettings.store.string(forKey: EditorSettings.unitKey)
        EditorSettings.store.set(LengthUnit.mm.rawValue, forKey: EditorSettings.unitKey)
        defer { EditorSettings.store.set(previous, forKey: EditorSettings.unitKey) }
        let url = Corpus.root.appending(path: "urukul/design/PCB/Urukul.PcbDoc")
        let urukul = FileManager.default.fileExists(atPath: url.path)
        let (model, folder, _, _, content) = try await openConstraints(urukul ? Array(try Data(contentsOf: url)) : fixtureBoard())
        defer { try? FileManager.default.removeItem(at: folder) }
        let document = urukul ? url.lastPathComponent : "Fixture.PcbDoc"
        let f = ConstraintFacts(view: content.view, unit: .mm)
        try writeDump(f)
        // By Object: a profile cell when a row has one, else the first class row's own Width.
        let columns = f.columns(.physical)
        let rows = flat(content.view.rows)
        let profile = columns.first { $0.name == "Impedance Profile" }!, width = columns.first { $0.name == "Width" }!
        let pick = rows.first { f.cell($0, profile).text != "—" && f.cell($0, profile).source != nil && !isInherited(f.cell($0, profile).source) }.map { ($0, profile) }
            ?? rows.first { $0.kind == .netClass && f.cell($0, width).source == .overrides }.map { ($0, width) } ?? (rows[0], width)
        let byObject = ConstraintsTestSelection()
        byObject.state.cell = .init(row: pick.0.id, column: pick.1.id)
        let widthCategory = f.categories().flatMap(\.items).first { $0.title == "Width" }!
        let widthRules = f.entries(widthCategory)
        let rule = widthRules.first { f.chips($0).contains { $0.style == .netClass } } ?? widthRules.first
        let byRule = ConstraintsTestSelection()
        byRule.state.page = .byRule; byRule.state.category = "Width"; byRule.state.rule = rule?.id
        let shots: [(String, ConstraintsTestSelection, ObjectInfo?)] = [
            ("by-object", byObject, f.info(byObject.state.cell!)), ("by-rule", byRule, rule.flatMap { f.info(rule: $0.id) }),
        ]
        for (name, selection, info) in shots {
            let context = selection.context(model)
            #expect(!EditorCommand.cluster(context).isEmpty, "\(name)")
            let view = VStack(spacing: 0) {
                ConstraintsTestHost(content: content, document: document, selection: selection)
                Divider()
                SelectionBar(info: info, actions: EditorCommand.cluster(context), context: context).frame(height: SelectionBar.height)
            }
            try await shot(view, size: CGSize(width: 1240, height: 860), name: "Q7C-ui-\(shotPlatform)-\(name)", folder: "Q7C-ui-shots")
            if name == "by-object" { try await shot(view, size: CGSize(width: 1240, height: 860), name: "Q13b-\(shotPlatform)-constraints", folder: "Q13b-shots") }
        }
        #expect(await model.closeAll())
    }

    private func isInherited(_ s: PcbConstraintView.Source?) -> Bool { if case .inherited? = s { true } else { false } }

    /// What the screenshot board holds, as text beside the shots (rows, Width cells, Width rules).
    private func writeDump(_ f: ConstraintFacts) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "Q7C-ui-shots", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var lines = f.visible(f.view.rows, collapsed: []).map { item in
            String(repeating: "  ", count: item.depth) + f.label(item.row).title + " | "
                + f.columns(.physical).map { "\($0.name)=\(f.cell(item.row, $0).text)" }.joined(separator: " | ")
        }
        lines += f.categories().flatMap { g in g.items.map { "\(g.group) › \($0.title): \(f.count($0))" } }
        lines += f.view.otherScopes.map { "other: \($0.rule.name) \($0.rule.scope1)" }
        try lines.joined(separator: "\n").write(to: folder.appending(path: "dump-\(shotPlatform).txt"), atomically: true, encoding: .utf8)
    }

}

@Observable @MainActor private final class ConstraintsTestSelection {
    let shell = ShellState()
    var state: ConstraintsState { get { shell.constraints } set { shell.constraints = newValue } }
    var page: StackupEditor.Page { get { shell.stackPage } set { shell.stackPage = newValue } }
    /// The shell's context for the cluster: this selection and Layer Stack page.
    func context(_ model: BoardViewModel) -> CommandContext { CommandContext(model: model, shell: shell) }
}

private struct ConstraintsTestHost: View {
    let content: ConstraintsContent
    var document = "B.PcbDoc"
    let selection: ConstraintsTestSelection
    var body: some View {
        ConstraintManager(state: .success(content), selection: Binding { selection.state } set: { selection.state = $0 })
    }
}

// MARK: Hosting

@MainActor func host(_ view: some View) throws -> (root: NSObject, layout: () -> Void, close: () -> Void) {
    #if os(macOS)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1300, height: 820), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let host = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true))
    window.contentView = host; window.orderFrontRegardless()
    let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
    let previous = NSApp.legacyAccessibilityValue(enhanced) ?? false
    NSApp.setLegacyAccessibilityValue(true, forAttribute: enhanced)
    return (host, { host.layoutSubtreeIfNeeded() }, { window.contentView = nil; window.close(); NSApp.setLegacyAccessibilityValue(previous, forAttribute: enhanced) })
    #else
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive })
    let previousKey = scene.windows.first { $0.isKeyWindow }
    let window = UIWindow(windowScene: scene), controller = UIHostingController(rootView: view.environment(\.accessibilityEnabled, true))
    window.frame = CGRect(x: 0, y: 0, width: 1180, height: 820)
    window.rootViewController = controller; window.makeKeyAndVisible()
    return (controller.view, { window.layoutIfNeeded(); controller.view.layoutIfNeeded() },
            { window.isHidden = true; window.rootViewController = nil; previousKey?.makeKey() })
    #endif
}

@MainActor func until(_ layout: () -> Void, seconds: Int = 10, sourceLocation: SourceLocation = #_sourceLocation, _ ready: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while !ready(), ContinuousClock.now < deadline { layout(); try await Task.sleep(for: .milliseconds(20)) }
    try #require(ready(), sourceLocation: sourceLocation)
}

@MainActor private func press(_ element: NSObject) throws {
    #if os(macOS)
    let press = NSSelectorFromString("accessibilityPerformPress")
    try #require(element.responds(to: press)); _ = element.perform(press)
    #else
    #expect(element.accessibilityActivate())
    #endif
}

@MainActor private func label(_ element: NSObject?) -> String? {
    guard let element else { return nil }
    let getter = NSSelectorFromString("accessibilityLabel")
    #if os(macOS)
    if element.responds(to: getter), let value = element.perform(getter)?.takeUnretainedValue() as? String { return value }
    return element.legacyAccessibilityValue(.title) as? String ?? element.legacyAccessibilityValue(.description) as? String
    #else
    return element.responds(to: getter) ? element.perform(getter)?.takeUnretainedValue() as? String : nil
    #endif
}

@MainActor private func frame(_ element: NSObject) -> CGRect {
    #if os(macOS)
    (element.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue ?? .zero
    #else
    element.accessibilityFrame
    #endif
}

