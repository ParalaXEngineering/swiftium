import AltiumFormats
import SwiftiumEditor
import SwiftiumEditorLibrary
import Dispatch
import Synchronization
import Foundation
import SwiftUI
import SwiftiumDerived
import SwiftiumModel
import SwiftiumRender
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditorSchematic
import SwiftiumEditorPCB
import SwiftiumEditorWorkspace
@testable import SwiftiumApp
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@MainActor private final class VariantCompileGate {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var released = false
    private(set) var reached = false
    func pause() async {
        guard !released else { return }
        reached = true
        await withCheckedContinuation { waiting.append($0) }
    }
    func resume() { released = true; let pending = waiting; waiting = []; pending.forEach { $0.resume() } }
}

/// Model-driven hosted checks run on Mac and iPad without the deferred accessibility discovery harness.
@MainActor @Suite(.serialized) struct VariantProjectRefreshTests {
    private func fixture(count: Int = 1, pcbData: Data? = nil) async throws -> (BoardViewModel, URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "qb3-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = try writeVariantEditorFixture(in: folder, count: count)
        let file = folder.appending(path: "P.PrjPcb"), pcb = folder.appending(path: "B.PcbDoc"), library = folder.appending(path: "L.SchLib")
        try (pcbData ?? PCBViewerFixture.board()).write(to: pcb)
        try LibraryFixture.schematic(unknown: false).write(to: library)
        let project = try await ProjectSession.open(file, store: DocumentStore())
        let document = try await ProjectFile.add(pcb, to: file, document: project.document)
        _ = try await ProjectFile.add(library, to: file, document: document)
        await project.close()
        let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
        await model.openProject(file)
        for reference in try #require(model.projects.first).references {
            if let tab = DocumentTab(project: file, reference: reference) { model.open(tab) }
        }
        model.selectVariant("Lite", of: file)
        model.open(DocumentTab(variantsOf: file))
        try await wait {
            model.projects.first?.compiled?.variant == "Lite" && model.projects.first?.variantMatrix != nil &&
                model.viewers.values.allSatisfy { $0.scene != nil && !$0.isLoading } &&
                model.pcbViewers.values.allSatisfy { $0.board != nil && !$0.isLoading } &&
                model.libraryViewers.values.allSatisfy { !$0.isLoading }
        }
        return (model, file)
    }
    private func wait(_ done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while !done(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(done())
    }

    @Test(.isolatedSettings, .hostedWindow) func parameterAndERCSavesKeepViewersButMembershipRebuildsPCB() async throws {
        let (model, file) = try await fixture()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let sheet = try #require(model.viewers.values.first), pcb = try #require(model.pcbViewers.values.first)
        let library = try #require(model.libraryViewers.values.first)
        let canonical = try await model.projects[0].session.pcb(at: pcb.tab.path)
        await pcb.build3D()
        try #require(pcb.board3D.scene != nil)
        pcb.board3D.view.orbit(dx: 0.8, dy: 0.2)
        pcb.board3D.view.zoom(factor: 1.7); pcb.board3D.view.pan(dx: 4, dy: -3)
        pcb.board3D.explode = 0.65; pcb.board3D.cameraInitialized = true
        let camera3D = pcb.board3D.view
        let pane = Board3DPane(build: pcb.board3D, hiddenLayers: [])
        #if os(macOS)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: pane)
        window.contentView = host; window.orderFrontRegardless()
        defer { window.contentView = nil; window.close() }
        func layout() { host.layoutSubtreeIfNeeded() }
        #else
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene), host = UIHostingController(rootView: pane)
        window.frame = scene.coordinateSpace.bounds
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        func layout() { window.layoutIfNeeded(); host.view.layoutIfNeeded() }
        #endif
        try await wait { layout(); return pcb.board3D.host.frame.view == camera3D && pcb.board3D.host.frame.explode == 0.65 }
        let editor = try #require(await model.projectParameterEditor(for: file))
        let gate = VariantCompileGate()
        model.beforeProjectCompile = { await gate.pause() }
        defer { gate.resume(); model.beforeProjectCompile = nil }
        let snapshot = model.projects[0].snapshot?.id, matrix = model.projects[0].variantMatrix
        var options = await editor.current.document.ercOptions
        options.levels["Type14"] = 2
        #expect(await model.saveProjectParameters(file, editor: editor, rows: [.init(name: "Revision", value: "B")], base: await editor.current.token, options: options))
        try await wait { gate.reached }
        #expect(!model.isLoading && model.projects[0].variantMatrix == matrix && model.projects[0].snapshot?.id == snapshot)
        #expect(model.viewers[sheet.tab] === sheet && model.pcbViewers[pcb.tab] === pcb && model.libraryViewers[library.tab] === library)
        #expect(try await model.projects[0].session.pcb(at: pcb.tab.path) === canonical)
        gate.resume(); model.beforeProjectCompile = nil
        try await wait { model.projects[0].snapshot?.id != snapshot && !pcb.isLoading }
        #expect(pcb.board?.scene.textContext.parameters["REVISION"] == "B")
        #expect(pcb.board3D.scene != nil && pcb.board3D.view == camera3D && pcb.board3D.explode == 0.65)
        let replacementGate = VariantCompileGate()
        let rebuilding = Task { await pcb.board3D.build {
            await replacementGate.pause()
            return try await pcb.project.input3D(at: pcb.tab.path).input
        } }
        defer { replacementGate.resume() }
        try await wait { replacementGate.reached }
        #expect(pcb.board3D.scene != nil && pcb.board3D.view == camera3D)
        replacementGate.resume(); await rebuilding.value
        #expect(pcb.board3D.scene != nil && pcb.board3D.error == nil)
        #expect(pcb.board3D.view == camera3D && pcb.board3D.explode == 0.65 && pcb.board3D.cameraInitialized)
        try await wait { layout(); return pcb.board3D.host.frame.view == camera3D && pcb.board3D.host.frame.explode == 0.65 }
        // A real membership edit still takes the existing full rebuild path.
        let job = file.deletingLastPathComponent().appending(path: "New.OutJob")
        try Data("[OutputGroup1]\nName=Fab\n".utf8).write(to: job)
        await model.changeProject(file, adding: job)
        #expect(model.error == nil)
        #expect(model.pcbViewers[pcb.tab] !== pcb)
        #expect(model.projects[0].references.contains { $0.path == "New.OutJob" })
        #expect(await model.closeAll())
    }
}

extension VariantProjectRefreshTests {
    @Test(.isolatedSettings, .hostedWindow) func mountedManagerKeepsControlsAndScrollAfterFittingEdit() async throws {
        let (model, file) = try await fixture(count: 160)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let pcb = try #require(model.pcbViewers.values.first), sheet = try #require(model.viewers.values.first)
        let binding = Binding(get: { model.variantViewStates[file] ?? .init() }, set: { model.variantViewStates[file] = $0 })
        // iPad Table offers sorting through a menu; seed its order, then verify native row selection uses that order.
        binding.wrappedValue.order[0].order = .reverse
        let content = VariantRefreshHost(model: model, file: file, state: binding)
        #if os(macOS)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1600, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: content)
        window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.contentView = nil; window.close() }
        let root = host
        func layout() { host.layoutSubtreeIfNeeded() }
        #else
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene), host = UIHostingController(rootView: content)
        window.frame = scene.coordinateSpace.bounds
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        let root = try #require(host.view)
        func layout() { window.layoutIfNeeded(); root.layoutIfNeeded() }
        #endif
        func until(_ ready: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
            let deadline = ContinuousClock.now + .seconds(60)
            while !ready(), ContinuousClock.now < deadline { layout(); try await Task.sleep(for: .milliseconds(10)) }
            try #require(ready(), sourceLocation: sourceLocation)
        }
        #if os(macOS)
        try await until { nativeVariantViews(root, NSTableView.self).first?.numberOfRows == 160 }
        let table = try #require(nativeVariantViews(root, NSTableView.self).first)
        // Change sorting through the table's native header binding.
        let descriptor = try #require(table.sortDescriptors.first ?? table.tableColumns[0].sortDescriptorPrototype)
        if descriptor.ascending { table.sortDescriptors = [descriptor] }
        else { table.sortDescriptors = [try #require(descriptor.reversedSortDescriptor as? NSSortDescriptor)] }
        try await until { binding.wrappedValue.order[0].order == .forward }
        let field = try #require(nativeVariantViews(root, NSTextField.self).first { $0.placeholderString == "Filter designator or comment" })
        field.stringValue = "R"
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: field)
        #else
        try await until { nativeVariantViews(root, UICollectionView.self).contains { $0.numberOfSections > 0 && $0.numberOfItems(inSection: 0) == 160 } }
        let table = try #require(nativeVariantViews(root, UICollectionView.self).first { $0.numberOfSections > 0 && $0.numberOfItems(inSection: 0) == 160 })
        let field = try #require(nativeVariantViews(root, UITextField.self).first { $0.placeholder == "Filter designator or comment" })
        field.becomeFirstResponder(); field.insertText("R"); field.resignFirstResponder()
        #endif
        try await until { binding.wrappedValue.filter == "R" }
        let differences = try #require(nativeVariantViews(root, VariantTestButton.self).first { $0.name == "differences" })
        differences.press()
        try await until { binding.wrappedValue.differencesOnly }
        let matrix = try #require(model.projects[0].variantMatrix), order = binding.wrappedValue.order
        let rows = binding.wrappedValue.rows(matrix), index = 110, row = rows[index]
        #if os(macOS)
        table.scrollRowToVisible(index)
        table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        func visible() -> Bool { table.visibleRect.intersects(table.rect(ofRow: index)) }
        func atStart() -> Bool { table.visibleRect.intersects(table.rect(ofRow: 0)) }
        func scrollAway() { table.scrollRowToVisible(0) }
        #else
        let path = IndexPath(item: index, section: 0)
        // On screen by geometry: UIKit keeps the selected row's cell in `indexPathsForVisibleItems` once scrolled off.
        func shown(_ path: IndexPath) -> Bool { table.layoutAttributesForItem(at: path)?.frame.intersects(table.bounds) == true }
        try await until {
            layout(); table.layoutIfNeeded()
            table.scrollToItem(at: path, at: .centeredVertically, animated: false)
            table.layoutIfNeeded()
            return shown(path)
        }
        // Match UIKit's row-tap order, including SwiftUI's selection approval and primary action.
        if table.delegate?.collectionView?(table, shouldSelectItemAt: path) ?? true {
            table.selectItem(at: path, animated: false, scrollPosition: [])
            table.delegate?.collectionView?(table, didSelectItemAt: path)
        }
        if table.delegate?.collectionView?(table, canPerformPrimaryActionForItemAt: path) ?? !table.isEditing {
            table.delegate?.collectionView?(table, performPrimaryActionForItemAt: path)
        }
        func visible() -> Bool { shown(path) }
        func atStart() -> Bool { shown(IndexPath(item: 0, section: 0)) }
        func scrollAway() {
            table.layoutIfNeeded()
            table.scrollToItem(at: IndexPath(item: 0, section: 0), at: .top, animated: false)
            table.layoutIfNeeded()
        }
        #endif
        try await until { binding.wrappedValue.selection == row.id }
        #if os(iOS)
        try await until { table.indexPathsForSelectedItems?.contains(path) == true }
        #endif
        try await until { visible() }
        let snapshot = model.projects[0].snapshot?.id, gate = VariantCompileGate()
        model.beforeProjectCompile = { await gate.pause() }
        defer { gate.resume(); model.beforeProjectCompile = nil }
        // The host expands Selected Part's actual menu content and forwards its Button triggers through native controls.
        try await until { nativeVariantViews(root, VariantTestButton.self).filter { $0.name == "action" }.count == 7 }
        let buttons = nativeVariantViews(root, VariantTestButton.self).filter { $0.name == "action" }.sorted {
            $0.convert($0.bounds, to: root).minX < $1.convert($1.bounds, to: root).minX
        }
        buttons[0].press() // Fitted
        try await until { gate.reached && !model.isLoading }
        // Move the bound anchor too, so SwiftUI does not keep requesting the selected row during native scrolling.
        binding.wrappedValue.scrollAnchor = rows[0].id
        try await until {
            layout()
            scrollAway()
            return atStart() && !visible()
        }
        #expect(model.projects[0].snapshot?.id == snapshot)
        gate.resume(); model.beforeProjectCompile = nil
        try await until { model.projects[0].snapshot?.id != snapshot && visible() }
        #expect(model.projects[0].variantMatrix?.components.first { $0.id == row.id }?.fitting[0] == .fitted)
        #expect(binding.wrappedValue.selection == row.id && binding.wrappedValue.filter == "R")
        #expect(binding.wrappedValue.differencesOnly && binding.wrappedValue.order == order)
        #expect(model.projects[0].selectedVariant == "Lite")
        #expect(model.pcbViewers[pcb.tab] === pcb && model.viewers[sheet.tab] === sheet)
        #if os(macOS)
        #expect(table.selectedRow == index && field.stringValue == "R")
        #else
        #expect(table.indexPathsForSelectedItems?.contains(path) == true && field.text == "R")
        #endif
        buttons[1].press() // Not Fitted
        try await until { model.projects[0].variantMatrix?.components.first { $0.id == row.id }?.fitting[0] == .notFitted && visible() }
        #expect(binding.wrappedValue.selection == row.id && binding.wrappedValue.filter == "R" && binding.wrappedValue.order == order)
        #expect(await model.saveVariants(file))
        #expect(await model.closeAll())
    }
}

private struct VariantRefreshHost: View {
    let model: BoardViewModel
    let file: URL
    @Binding var state: VariantViewState
    var body: some View {
        if let project = model.projects.first {
            VStack(spacing: 0) {
                // The selected row's part actions, as the removed Selected Part menu computed them, inline and as tall as its
                // button: the actions' Divider would otherwise grow the row and shrink the table under the selected row.
                if let row = project.variantMatrix?.components.first(where: { $0.id == state.selection }), let variant = project.selectedVariant {
                    HStack { VariantPartActions(model: model, project: file, variant: variant, component: row) }
                        .buttonStyle(VariantTestButtonStyle()).frame(height: 32)
                }
                VariantEditor(project: project, model: model, selectVariant: { model.selectVariant($0, of: file) }, state: $state)
            }
            .toggleStyle(VariantTestToggleStyle())
        }
    }
}

// Test styles preserve the view's own bindings and button actions; no accessibility tree or model edit shortcut.
private struct VariantTestButtonStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        VariantNativeButton(name: "action", action: configuration.trigger)
            .overlay { configuration.label.allowsHitTesting(false) }.frame(width: 70, height: 32)
    }
}
private struct VariantTestToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        VariantNativeButton(name: "differences", action: { configuration.isOn.toggle() })
            .overlay { configuration.label.allowsHitTesting(false) }.frame(width: 180, height: 32)
    }
}

#if os(macOS)
private final class VariantTestButton: NSButton {
    var name = ""
    var trigger: () -> Void = {}
    @objc func invoke() { trigger() }
    func press() { performClick(nil) }
}
private struct VariantNativeButton: NSViewRepresentable {
    let name: String
    let action: () -> Void
    func makeNSView(context: Context) -> VariantTestButton {
        let button = VariantTestButton(); button.target = button; button.action = #selector(VariantTestButton.invoke)
        return button
    }
    func updateNSView(_ button: VariantTestButton, context: Context) { button.name = name; button.trigger = action }
}
@MainActor private func nativeVariantViews<T: NSView>(_ root: NSView, _ type: T.Type) -> [T] {
    (root as? T).map { [$0] } ?? root.subviews.flatMap { nativeVariantViews($0, type) }
}
#else
private final class VariantTestButton: UIButton {
    var name = ""
    var trigger: () -> Void = {}
    @objc func invoke() { trigger() }
    func press() { sendActions(for: .touchUpInside) }
}
private struct VariantNativeButton: UIViewRepresentable {
    let name: String
    let action: () -> Void
    func makeUIView(context: Context) -> VariantTestButton {
        let button = VariantTestButton(); button.addTarget(button, action: #selector(VariantTestButton.invoke), for: .touchUpInside)
        return button
    }
    func updateUIView(_ button: VariantTestButton, context: Context) { button.name = name; button.trigger = action }
}
@MainActor private func nativeVariantViews<T: UIView>(_ root: UIView, _ type: T.Type) -> [T] {
    (root as? T).map { [$0] } ?? root.subviews.flatMap { nativeVariantViews($0, type) }
}
#endif
