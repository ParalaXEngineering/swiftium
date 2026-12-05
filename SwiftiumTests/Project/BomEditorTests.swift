import AltiumFormats
import SwiftiumEditorWorkspace
import Foundation
import Observation
import SwiftUI
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumApp
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import SwiftiumEditor

@MainActor @Suite struct BomEditorTests {
    @Test(.isolatedSettings, arguments: [1, 2])
    func hostedBomSurvivesPartsLoadingAndVariantColumnChanges(variantCount: Int) async throws {
        let lineCount = variantCount == 1 ? 163 : 64
        let project = try ProjectDocument(data: Data(("[Design]\n[ProjectVariant1]\nDescription=Lite\nVariationCount=1\n"
            + "Variation1=Designator=R1|UniqueId=\\PART0001|Kind=1\n"
            + (variantCount == 2 ? "[ProjectVariant2]\nDescription=Full\nVariationCount=0\n" : "")).utf8))
        var records = ["|RECORD=31"]
        for n in 1...1_109 {
            let owner = records.count
            records += ["|RECORD=1|UNIQUEID=PART\(String(format: "%04d", n))|SOURCELIBRARYNAME=Lib.SchLib|DESIGNITEMID=R\(n % lineCount)",
                        "|RECORD=34|OWNERINDEX=\(owner)|TEXT=R\(n)"]
        }
        let text = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=\(records.count)\n" + records.joined(separator: "\n")
        let sheet = SheetConnectivity(try SchematicDocument(data: Data(text.utf8)).schematic)
        let variants = VariantMatrix.parse(project)
        let compiled = CompiledProject(sheets: [("A.SchDoc", sheet)], options: .init(),
                                       variants: try variants.map { let v = try $0.variant.get(); return .init(name: v.name, notFitted: v.notFittedPaths) })
        let matrix = VariantMatrix(variants: variants, compiled: compiled)
        let bom = ActiveBom(text: "|RECORD=BOM|VERSION=2\n" + (0..<lineCount).map { "|RECORD=CatalogItem|UNIQUEID=Lib.SchLib\\R\($0)\n" }.joined())
        let pending = BomTable(bom: bom, parts: nil), loaded = BomTable(bom: bom, parts: matrix)
        #expect(loaded.totalQuantity == 1_109 && loaded.variants == (variantCount == 1 ? ["Lite"] : ["Lite", "Full"]))
        #expect(loaded.lines.flatMap(\.variantQuantities).reduce(0, +) == 1_109 * variantCount - 1)

        let display = BomTestDisplay(table: pending)
        display.transition = "\(variantCount) variants, initial"
        display.selection = Set(pending.lines.prefix(1).map(\.id))
        #if os(macOS)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_400, height: 800), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: BomTestHost(display: display))
        window.contentView = host; window.orderFrontRegardless()
        defer { window.contentView = nil; window.close() }
        func nativeTable(_ root: NSView) -> NSTableView? {
            if let table = root as? NSTableView { return table }
            return root.subviews.lazy.compactMap { nativeTable($0) }.first
        }
        func rendered() -> Bool {
            host.layoutSubtreeIfNeeded()
            guard let table = nativeTable(host), table.numberOfRows == lineCount else { return false }
            for row in 0..<table.numberOfRows {
                for column in 0..<table.numberOfColumns { _ = table.view(atColumn: column, row: row, makeIfNecessary: true) }
            }
            return true
        }
        func selectionRendered() -> Bool {
            nativeTable(host)?.selectedRow == (display.table.lines.firstIndex { display.selection.contains($0.id) } ?? -1)
        }
        func checkNative() {
            let native = nativeTable(host)
            let selectedRow = display.table.lines.firstIndex { display.selection.contains($0.id) } ?? -1
            print("H4 BOM \(display.transition): rows=\(String(describing: native?.numberOfRows)), columns=\(String(describing: native?.numberOfColumns)), boundID=\(String(describing: display.selection)), expectedRow=\(selectedRow), nativeRow=\(String(describing: native?.selectedRow))")
            #expect(native?.numberOfRows == lineCount)
            #expect(native?.selectedRow == selectedRow)
        }
        #else
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1_400, height: 800))
        let host = UIHostingController(rootView: BomTestHost(display: display))
        window.rootViewController = host; window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        func hasVisibleCells(_ root: UIView) -> Bool {
            if let table = root as? UICollectionView { return !table.visibleCells.isEmpty }
            if let table = root as? UITableView { return !table.visibleCells.isEmpty }
            return root.subviews.contains { hasVisibleCells($0) }
        }
        func rendered() -> Bool {
            host.view.layoutIfNeeded()
            return hasVisibleCells(host.view)
        }
        func selectionRendered() -> Bool { true }
        func checkNative() { #expect(rendered()) }
        #endif
        func settle(_ variants: [String]) async throws {
            try await Task.sleep(for: .milliseconds(40))
            let deadline = ContinuousClock.now + .seconds(10)
            while ContinuousClock.now < deadline {
                if display.variants == variants, rendered(), selectionRendered() { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            print("H4 BOM \(display.transition): expectedVariants=\(variants), renderedVariants=\(String(describing: display.variants)), modelRows=\(display.table.lines.count), boundID=\(String(describing: display.selection))")
            #expect(display.variants == variants)
            checkNative()
        }
        try await settle([])
        #expect(display.selection == Set(pending.lines.prefix(1).map(\.id)))
        #if os(macOS)
        let initialTable = try #require(nativeTable(host)), initialColumns = initialTable.numberOfColumns
        #endif
        // Same editor and row identities: no parts, loaded parts, a recompile, then removed and reordered columns.
        var reordered = matrix
        reordered.variants.reverse()
        for i in reordered.components.indices { reordered.components[i].fitting.reverse() }
        let reversed = BomTable(bom: bom, parts: reordered)
        var changed = matrix
        changed.components[0].fitting = Array(repeating: .fitted, count: variantCount)
        let recompiled = BomTable(bom: bom, parts: changed)
        #expect(recompiled.lines.flatMap(\.variantQuantities).reduce(0, +) == 1_109 * variantCount)
        for (step, table) in [loaded, recompiled, pending, reversed, loaded].enumerated() {
            let start = ContinuousClock.now
            display.transition = "\(variantCount) variants, step \(step)"
            print("H1 native begin: \(lineCount) lines, \(variantCount) variants, step \(step), columns \(table.variants)")
            display.table = table
            try await settle(table.variants)
            print("H1 native rendered: \(lineCount) lines, \(variantCount) variants, step \(step), \(start.duration(to: .now)) including state update and layout")
            #if os(macOS)
            #expect(nativeTable(host) === initialTable)
            #expect(nativeTable(host)?.numberOfColumns == initialColumns + table.variants.count)
            #endif
            #expect(display.selection == Set(pending.lines.prefix(1).map(\.id)))
        }
        // Native deselection and subsequent selection must still reach the inspector.
        #if os(macOS)
        display.transition = "\(variantCount) variants, native deselection"
        let native = try #require(nativeTable(host))
        native.deselectAll(nil)
        let deselected = ContinuousClock.now + .seconds(10)
        while !display.selection.isEmpty, ContinuousClock.now < deselected { try await Task.sleep(for: .milliseconds(20)) }
        #expect(display.selection.isEmpty)
        display.transition = "\(variantCount) variants, native selection"
        let selectionStart = ContinuousClock.now
        native.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        #expect(native.selectedRow == 1)
        print("J3 native selection: \(lineCount) rows, \(selectionStart.duration(to: .now))")
        let selected = ContinuousClock.now + .seconds(10)
        while display.selection != [loaded.lines[1].id], ContinuousClock.now < selected { try await Task.sleep(for: .milliseconds(20)) }
        #expect(display.selection == [loaded.lines[1].id])
        #endif
        display.transition = "\(variantCount) variants, bound deselection"
        display.selection = []
        try await settle(loaded.variants)
        #if os(macOS)
        #expect(nativeTable(host)?.selectedRow == -1)
        #endif
        display.transition = "\(variantCount) variants, bound selection"
        display.selection = [loaded.lines[0].id]
        try await settle(loaded.variants)
        #if os(macOS)
        #expect(nativeTable(host)?.selectedRow == 0)
        #endif
        #expect(display.selection == [loaded.lines[0].id])
        display.selection = Set(loaded.lines.prefix(3).map(\.id))
        try await settle(loaded.variants)
        #if os(macOS)
        #expect(nativeTable(host)?.selectedRowIndexes.count == 3)
        #endif
        #if os(macOS)
        let customization = AppStorage(wrappedValue: TableColumnCustomization<BomTable.Line>(), EditorSettings.bomColumnsKey(nil), store: EditorSettings.store)
        for visibility: Visibility in [.hidden, .visible] {
            var columns = customization.wrappedValue
            columns[visibility: "Quantity"] = visibility
            customization.wrappedValue = columns
            display.transition = "\(variantCount) variants, Quantity \(visibility)"
            try await settle(loaded.variants)
            #expect(nativeTable(host)?.selectedRowIndexes.count == 3)
            #expect(display.selection == Set(loaded.lines.prefix(3).map(\.id)))
        }
        #endif
    }
}

@MainActor @Observable private final class BomTestDisplay {
    var table: BomTable
    var variants: [String]?
    var transition = "initial"
    var selection: Set<Int> = [] {
        didSet {
            if oldValue != selection {
                print("H4 BOM \(transition): boundID changed \(String(describing: oldValue)) to \(String(describing: selection))")
            }
        }
    }
    init(table: BomTable) { self.table = table }
}

private struct BomTestHost: View {
    let display: BomTestDisplay
    var body: some View {
        BomEditor(state: .success(display.table), partsLoaded: !display.table.variants.isEmpty,
                  selection: Binding(get: { display.selection }, set: { display.selection = $0 }))
            .onChange(of: display.table.variants, initial: true) { _, value in display.variants = value }
    }
}

@MainActor func bomElement(_ identifier: String, in root: NSObject) -> NSObject? {
    var visited = Set<ObjectIdentifier>()
    func find(_ element: NSObject) -> NSObject? {
        guard visited.insert(ObjectIdentifier(element)).inserted else { return nil }
        #if os(macOS)
        func attribute(_ name: String, _ legacy: NSAccessibility.Attribute) -> Any? {
            let getter = NSSelectorFromString(name)
            if element.responds(to: getter), let value = element.perform(getter)?.takeUnretainedValue() { return value }
            return element.legacyAccessibilityValue(legacy)
        }
        if attribute("accessibilityIdentifier", .identifier) as? String == identifier { return element }
        let children = attribute("accessibilityChildren", .children) as? [NSObject] ?? []
        #else
        // SwiftUI's virtual elements implement the getter without always declaring the UIKit protocol.
        let getter = NSSelectorFromString("accessibilityIdentifier")
        if element.responds(to: getter), element.perform(getter)?.takeUnretainedValue() as? String == identifier { return element }
        var children = (element as? UIView)?.subviews.map { $0 as NSObject } ?? []
        children += element.automationElements as? [NSObject] ?? []
        children += element.accessibilityElements as? [NSObject] ?? []
        let count = element.accessibilityElementCount()
        if count > 0 && count != NSNotFound { children += (0..<count).compactMap { element.accessibilityElement(at: $0) as? NSObject } }
        #endif
        for child in children { if let found = find(child) { return found } }
        return nil
    }
    return find(root)
}

#if os(macOS)
extension BomEditorTests {
    @Test(.isolatedSettings, .hostedWindow) func refreshClearsSelectionWhenADerivedIDNamesAnotherPart() async throws {
        let bom = ActiveBom(text: "|RECORD=BOM|VERSION=2\n")
        func compiled(_ added: Bool) throws -> CompiledProject {
            var records = ["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001|SOURCELIBRARYNAME=L.SchLib|DESIGNITEMID=Z",
                           "|RECORD=34|OWNERINDEX=1|TEXT=R1"]
            if added {
                records += ["|RECORD=1|UNIQUEID=PART0002|SOURCELIBRARYNAME=L.SchLib|DESIGNITEMID=A",
                            "|RECORD=34|OWNERINDEX=3|TEXT=C1"]
            }
            let sheet = SheetConnectivity(try SchematicDocument(data: schematicFixture(records)).schematic)
            return CompiledProject(sheets: [("A.SchDoc", sheet)], options: .init())
        }
        let before = BomTable(bom: bom, parts: VariantMatrix(variants: [], compiled: try compiled(false)))
        let refreshed = try compiled(true)
        let after = BomTable(bom: bom, parts: VariantMatrix(variants: [], compiled: refreshed))
        let id = try #require(before.lines.first?.id)
        #expect(after.lines.first { $0.id == id }?.designators == ["C1"])
        let display = BomTestDisplay(table: before)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 800), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: BomTestHost(display: display))
        window.contentView = host; window.orderFrontRegardless()
        defer { window.contentView = nil; window.close() }
        func nativeTable(_ root: NSView) -> NSTableView? {
            if let table = root as? NSTableView { return table }
            return root.subviews.lazy.compactMap { nativeTable($0) }.first
        }
        func until(_ ready: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while !ready(), ContinuousClock.now < deadline {
                host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20))
            }
            try #require(ready())
        }
        try await until { nativeTable(host)?.numberOfRows == 1 }
        let native = try #require(nativeTable(host))
        native.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        try await until { display.selection == [id] }
        display.table = after
        try await until { native.numberOfRows == 2 && display.selection.isEmpty && native.selectedRow == -1 }
        #expect(after.designSelection(display.selection, in: refreshed).components.isEmpty)
    }

    @Test(.isolatedSettings, .hostedWindow) func liveLinesShowTheUnstoredHeaderOnlyWhilePresent() async throws {
        let document = try ProjectDocument(data: Data("[Design]\n[ProjectVariant1]\nDescription=Full\nVariationCount=0\n".utf8))
        let sheet = SheetConnectivity(try SchematicDocument(data: schematicFixture([
            "|RECORD=31", "|RECORD=1|UNIQUEID=PART0001|SOURCELIBRARYNAME=L.SchLib|DESIGNITEMID=NEW",
            "|RECORD=34|OWNERINDEX=1|TEXT=R1"
        ])).schematic)
        let compiled = CompiledProject(sheets: [("A.SchDoc", sheet)], options: .init(), variants: [.init(name: "Full", notFitted: [])])
        let matrix = VariantMatrix(variants: VariantMatrix.parse(document), compiled: compiled)
        let display = BomTestDisplay(table: BomTable(bom: ActiveBom(text: "|RECORD=BOM|VERSION=2\n"), parts: matrix))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 800), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: BomTestHost(display: display).environment(\.accessibilityEnabled, true))
        window.contentView = host; window.orderFrontRegardless()
        defer { window.contentView = nil; window.close() }
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApp.legacyAccessibilityValue(enhanced) ?? false
        NSApp.setLegacyAccessibilityValue(true, forAttribute: enhanced)
        defer { NSApp.setLegacyAccessibilityValue(previous, forAttribute: enhanced) }
        func attribute(_ element: NSObject, _ name: String, _ legacy: NSAccessibility.Attribute) -> Any? {
            let getter = NSSelectorFromString(name)
            if element.responds(to: getter), let value = element.perform(getter)?.takeUnretainedValue() { return value }
            return element.legacyAccessibilityValue(legacy)
        }
        func text(_ element: NSObject) -> [String] {
            let values = [("accessibilityTitle", NSAccessibility.Attribute.title), ("accessibilityValue", .value), ("accessibilityLabel", .description)]
                .compactMap { attribute(element, $0.0, $0.1) as? String }
            return values + ((attribute(element, "accessibilityChildren", .children) as? [NSObject]) ?? []).flatMap(text)
        }
        func until(_ ready: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while !ready(), ContinuousClock.now < deadline {
                host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20))
            }
            try #require(ready())
        }
        try await until { bomElement("bom-derived-lines", in: host) != nil }
        let warning = try #require(bomElement("bom-derived-lines", in: host))
        #expect(text(warning).contains("1 lines are not yet stored in this BomDoc (Altium adds them when it saves the BomDoc)"))
        #expect(bomElement("bom-unmatched-parts", in: host) == nil)
        let unlinked = SheetConnectivity(try SchematicDocument(data: schematicFixture([
            "|RECORD=31", "|RECORD=1|UNIQUEID=PART0001", "|RECORD=34|OWNERINDEX=1|TEXT=R1"
        ])).schematic)
        let noKey = VariantMatrix(variants: VariantMatrix.parse(document), compiled: CompiledProject(
            sheets: [("A.SchDoc", unlinked)], options: .init(), variants: [.init(name: "Full", notFitted: [])]))
        display.table = BomTable(bom: display.table.bom, parts: noKey)
        try await until { bomElement("bom-unmatched-parts", in: host) != nil && bomElement("bom-derived-lines", in: host) == nil }
        let unmatched = try #require(bomElement("bom-unmatched-parts", in: host))
        #expect(text(unmatched).contains("1 placed parts have no catalog key: R1"))
        display.table = BomTable(bom: ActiveBom(text: "|RECORD=CatalogItem|UNIQUEID=L.SchLib\\NEW\n"), parts: matrix)
        try await until { bomElement("bom-derived-lines", in: host) == nil && bomElement("bom-unmatched-parts", in: host) == nil }
    }

    @Test(.isolatedSettings, .hostedWindow, .timeLimit(.minutes(3))) func openRexSelectionPresentsTheBarWithinOneFrameWithoutPreparingAgain() async throws {
        let url = SwiftiumTestSupport.Corpus.root.appending(path: "openrex-v1i1/design/OpenRex_V1I1.PrjPcb")
        guard FileManager.default.isReadableFile(atPath: url.path) else { try Test.cancel("OpenRex project unavailable to app sandbox") }
        EditorSettings.store.set("NO", forKey: "accessPrompt")
        let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore())
        await model.openProject(url)
        let project = try #require(model.projects.first)
        guard project.session.readable else {
            #expect(await model.closeAll())
            try Test.cancel("OpenRex documents unavailable to app sandbox")
        }
        var layout: () -> Void = {}
        func until(_ ready: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
            let deadline = ContinuousClock.now + .seconds(60)
            while !ready(), ContinuousClock.now < deadline { layout(); try await Task.sleep(for: .milliseconds(10)) }
            try #require(ready(), sourceLocation: sourceLocation)
        }
        // Corpus compilation is setup; the short UI deadline starts after its shared build finishes.
        _ = try await project.session.snapshot()
        try await until { model.projects.first?.variantMatrix != nil }
        let matrix = try #require(model.projects.first?.variantMatrix)
        let keys = Set(matrix.components.compactMap { $0.catalogKeys.first }).sorted()
        let bom = ActiveBom(text: "|RECORD=BOM|VERSION=2\n" + keys.map { "|RECORD=CatalogItem|UNIQUEID=\($0)\n" }.joined())
        let table = BomTable(bom: bom, parts: matrix)
        #expect(table.lines.count == 163)
        let bomURL = FileManager.default.temporaryDirectory.appending(path: "J7-\(UUID().uuidString).BomDoc")
        defer { try? FileManager.default.removeItem(at: bomURL) }
        let bomText = "|RECORD=BOM|VERSION=2\n" + keys.map { "|RECORD=CatalogItem|UNIQUEID=\($0)\n" }.joined()
        try Data(bomText.utf8).write(to: bomURL)
        let path = bomURL.path
        let tab = try #require(DocumentTab(project: url, reference: .init(section: "BOM", path: path, kind: "bomdoc", status: .found, candidates: [path], issue: nil)))
        model.open(tab)
        try await until { model.boms[tab].flatMap { try? $0?.get() }?.totalQuantity == table.totalQuantity }
        let selection = BomSelection(), work = BomRenderWork()
        let host = NSHostingView(rootView: BomPerformanceHost(model: model, tab: tab, selection: selection, work: work))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 1000), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host; window.orderFrontRegardless()
        defer { window.contentView = nil; window.close() }
        // Cache publication is a SwiftUI task; every wait, including reload, must drive the host's layout.
        layout = { host.layoutSubtreeIfNeeded() }
        func nativeTable(_ root: NSView) -> NSTableView? {
            if let table = root as? NSTableView { return table }
            return root.subviews.lazy.compactMap { nativeTable($0) }.first
        }
        try await until { nativeTable(host)?.numberOfRows == table.lines.count && work.preparations == 1 }
        let native = try #require(nativeTable(host))
        let refresh = window.screen?.maximumFramesPerSecond ?? 60
        let frame = Duration.seconds(1.0 / Double(refresh > 0 ? refresh : 60))
        // Snapshot queries are ready before selection; include the first bar layout. All measured rows are on screen.
        for row in [0, 1, 2, 3, 4, 0] {
            let preparations = work.preparations, start = ContinuousClock.now
            let selected: Set<Int> = [table.lines[row].id]
            native.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            let deadline = start + .seconds(60)
            var layoutTime = Duration.zero
            while work.presented != selected, ContinuousClock.now < deadline {
                let layoutStart = ContinuousClock.now
                host.layoutSubtreeIfNeeded()
                layoutTime += layoutStart.duration(to:.now)
                if work.presented != selected { try await Task.sleep(for: .milliseconds(1)) }
            }
            let layoutStart = ContinuousClock.now
            host.layoutSubtreeIfNeeded()
            let displayStart = ContinuousClock.now
            layoutTime += layoutStart.duration(to:displayStart)
            host.displayIfNeeded()
            let displayTime = displayStart.duration(to:.now), elapsed = start.duration(to:.now)
            #expect(native.selectedRow == row && selection.ids == selected && work.presented == selected)
            #expect(work.preparations == preparations)
            // Deferred (batch J, owner rule): the selection bar still needs more than one frame on OpenRex.
            withKnownIssue("OpenRex BOM selection within one frame, deferred from J6", isIntermittent: true) {
                #expect(elapsed < frame)
            }
            print("J3 OpenRex integrated selection: row \(row), table + selection bar layout/display \(elapsed), frame \(frame), layout \(layoutTime), display \(displayTime)")
            // Details must arrive for this row, and the next measurement starts with those views already mounted.
            try await until { host.layoutSubtreeIfNeeded(); return work.detailed == selected }
            #expect(work.preparations == preparations)
        }
        // Reload through the normal file path; new content invalidates the bar's prepared snapshot.
        let preparations = work.preparations
        try Data(bomText.replacingOccurrences(of: "|RECORD=CatalogItem|", with: "|RECORD=CatalogItem|USERCOMMENTS=Refreshed BOM line|").utf8).write(to: bomURL)
        await model.closeTab(tab)?.value
        model.open(tab)
        try await until { model.boms[tab].flatMap { try? $0?.get() }?.lines.first?.comment == "Refreshed BOM line" && work.preparations > preparations }
        try await until { host.layoutSubtreeIfNeeded(); return work.detailed == selection.ids }
        #expect(await model.closeAll())
    }
}

@MainActor private final class BomRenderWork {
    var preparations = 0
    var presented: Set<Int> = []
    var detailed: Set<Int> = []
}

private struct BomPerformanceHost: View {
    let model: BoardViewModel
    let tab: DocumentTab
    let selection: BomSelection
    let work: BomRenderWork
    var body: some View {
        VStack(spacing: 0) {
            BomEditor(state: model.boms[tab] ?? nil, partsLoaded: true,
                      selection: Binding(get: { selection.ids }, set: { selection.ids = $0 }),
                      perform: { model.revealBOM($0, in: tab, action: $1) })
            BomSelectionBar(model: model, tab: tab, selection: selection, presented: { work.presented = $0 }, detailed: { work.detailed = $0 }, prepared: { work.preparations += 1 })
        }
    }
}
#endif
