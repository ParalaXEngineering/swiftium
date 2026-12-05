import Foundation
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftUI
import Testing
import SwiftiumSession
import SwiftiumTestSupport
@testable import SwiftiumApp
import SwiftiumEditorWorkspace
#if os(macOS)
import AppKit
#endif

// Editor-ux F1 (one search field) and F9 (navigator rows after lone libraries and a project).

/// A project folder (P.PrjPcb with B.PcbDoc) holding a generated PcbLib and SchLib the project does not reference.
private func folderWithLibraries() throws -> (folder: URL, project: URL, pcbLib: URL, schLib: URL) {
    let (folder, _) = try pcbProject(oneTrackBoard())
    let pcbLib = folder.appending(path: "Generated.PcbLib"), schLib = folder.appending(path: "Generated.SchLib")
    try LibraryFixture.pcb().write(to: pcbLib); try LibraryFixture.schematic().write(to: schLib)
    return (folder, folder.appending(path: "P.PrjPcb"), pcbLib, schLib)
}

/// Closes the model's projects once its libraries finished loading (a loading library refuses to close).
@MainActor private func close(_ model: BoardViewModel) async -> Bool {
    for library in model.libraryViewers.values { await library.waitUntilLoaded() }
    return await model.closeAll()
}

@MainActor private func makeModel(_ folder: URL) -> BoardViewModel {
    BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")))
}

#if os(macOS)
@MainActor private func outline(in view: NSView) -> NSOutlineView? {
    if let outline = view as? NSOutlineView { return outline }
    return view.subviews.lazy.compactMap { outline(in: $0) }.first
}

/// F9: a lone PcbLib, a lone SchLib, then a .PrjPcb whose folder is not granted (its Grant Folder Access row): every navigator
/// row keeps one line's height, so none overlaps (and takes the clicks of) the project rows around it, and each row is hit
/// at its own place.
@MainActor @Test func navigatorRowsStayDistinctAfterLoneLibrariesAndAProject() async throws {
    let (folder, project, pcbLib, schLib) = try folderWithLibraries()
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path); try? FileManager.default.removeItem(at: folder) }
    let model = makeModel(folder)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1300, height: 900), styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(rootView: EditorShell(model: model))
    defer { window.contentView = nil; window.close() }
    func settle() async throws { for _ in 0..<5 { try await Task.sleep(for: .milliseconds(40)); window.contentView?.layoutSubtreeIfNeeded() } }
    await model.openFile(pcbLib); try await settle()
    await model.openFile(schLib); try await settle()
    // A folder that cannot be listed: the project's documents need a folder grant.
    try FileManager.default.setAttributes([.posixPermissions: 0o311], ofItemAtPath: folder.path)
    await model.openFile(project); try await settle()
    #expect(model.projects.count == 3 && model.accessNeeded.count == 1)
    let content = try #require(window.contentView)
    let rows = try #require(outline(in: content))
    let frames = (0..<rows.numberOfRows).map { rows.rect(ofRow: $0) }
    #expect(frames.count > 10)
    // Row 0 is the Projects section header. The height is what fails with the old notice: its cell hosting view stays
    // sized to the row while the SwiftUI content spills over, so AppKit hit-testing cannot see the overlap.
    #expect(Set(frames.dropFirst().map(\.height)).count == 1)
    for (row, frame) in frames.enumerated() { #expect(rows.row(at: NSPoint(x: frame.midX, y: frame.midY)) == row) }
    model.accessTarget = nil; model.choosingAccess = false
    #expect(await close(model))
}
#endif

/// Q2: two expanded projects; each child row starts right of its project row, each document right of its group.
@MainActor @Test(.hostedWindow) func navigatorRowsIndentByTreeDepth() async throws {
    let folders = try (0..<2).map { _ in try pcbProject(oneTrackBoard()).folder }
    defer { for folder in folders { try? FileManager.default.removeItem(at: folder) } }
    let model = makeModel(folders[0])
    for folder in folders { await model.openProject(folder.appending(path: "P.PrjPcb")) }
    #if os(macOS)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1300, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let host = NSHostingView(rootView: EditorShell(model: model))
    window.contentView = host; window.orderFrontRegardless()
    let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
    let previous = NSApp.legacyAccessibilityValue(enhanced) ?? false
    NSApp.setLegacyAccessibilityValue(true, forAttribute: enhanced)
    defer { window.contentView = nil; window.close(); NSApp.setLegacyAccessibilityValue(previous, forAttribute: enhanced) }
    func layout() { host.layoutSubtreeIfNeeded() }
    func attribute(_ element: NSObject, _ name: String, _ legacy: NSAccessibility.Attribute) -> Any? {
        let getter = NSSelectorFromString(name)
        if element.responds(to: getter), let value = element.perform(getter)?.takeUnretainedValue() { return value }
        return element.legacyAccessibilityValue(legacy)
    }
    func elements() -> [(id: String, label: String, frame: CGRect)] {
        var visited = Set<ObjectIdentifier>()
        func visit(_ element: NSObject) -> [(id: String, label: String, frame: CGRect)] {
            guard visited.insert(ObjectIdentifier(element)).inserted else { return [] }
            let children = (attribute(element, "accessibilityChildren", .children) as? [NSObject] ?? [])
                + ((element as? NSView)?.subviews.map { $0 as NSObject } ?? [])
            // Static text reports its string as the value.
            let label = attribute(element, "accessibilityLabel", .description) as? String ?? attribute(element, "accessibilityValue", .value) as? String ?? ""
            let id = attribute(element, "accessibilityIdentifier", .identifier) as? String ?? ""
            let frame = element.responds(to: NSSelectorFromString("accessibilityFrame")) ? (element.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue ?? .zero : .zero
            return [(id, label, frame)] + children.flatMap(visit)
        }
        return visit(host)
    }
    #else
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive })
    let previousKey = scene.windows.first { $0.isKeyWindow }
    let window = UIWindow(windowScene: scene), host = UIHostingController(rootView: EditorShell(model: model).environment(\.accessibilityEnabled, true))
    // Landscape-wide, so the split view shows its sidebar.
    window.frame = CGRect(x: 0, y: 0, width: 1180, height: 820)
    window.rootViewController = host; window.makeKeyAndVisible()
    defer { window.isHidden = true; window.rootViewController = nil; previousKey?.makeKey() }
    func layout() { window.layoutIfNeeded(); host.view.layoutIfNeeded() }
    func elements() -> [(id: String, label: String, frame: CGRect)] {
        var visited = Set<ObjectIdentifier>()
        func visit(_ element: NSObject) -> [(id: String, label: String, frame: CGRect)] {
            guard visited.insert(ObjectIdentifier(element)).inserted else { return [] }
            // SwiftUI's virtual elements implement the getters without always declaring the UIKit protocol.
            func string(_ name: String) -> String {
                let getter = NSSelectorFromString(name)
                return element.responds(to: getter) ? element.perform(getter)?.takeUnretainedValue() as? String ?? "" : ""
            }
            var children = (element as? UIView)?.subviews.map { $0 as NSObject } ?? []
            children += element.accessibilityElements as? [NSObject] ?? []
            let count = element.accessibilityElementCount()
            if count > 0 && count != NSNotFound { children += (0..<count).compactMap { element.accessibilityElement(at: $0) as? NSObject } }
            return [(string("accessibilityIdentifier"), string("accessibilityLabel"), element.accessibilityFrame)] + children.flatMap(visit)
        }
        return visit(host.view)
    }
    #endif
    func minX(_ label: String) -> [CGFloat] { elements().filter { $0.label == label && $0.frame.width > 0 }.map(\.frame.minX) }
    let deadline = ContinuousClock.now + .seconds(5)
    while minX("Layer Stack").count < 2, ContinuousClock.now < deadline { layout(); try await Task.sleep(for: .milliseconds(50)) }
    let projects = elements().filter { $0.id.hasPrefix("project-row-") && !$0.label.hasPrefix("Collapse") && $0.frame.width > 0 }.map(\.frame.minX)
    let groups = minX("PCBs  1"), documents = minX("B.PcbDoc"), children = minX("Layer Stack") + minX("Constraint Manager")
    try #require(projects.count == 2 && groups.count == 2 && documents.count == 2 && children.count == 4, "\(projects) \(groups) \(documents) \(children)")
    // Every row is right of every row one level up, in both projects.
    #expect(groups.min()! > projects.max()! && documents.min()! > groups.max()! && children.min()! > documents.max()!,
            "\(projects) \(groups) \(documents) \(children)")
    // The Nets group sits with the document groups inside its project.
    let nets = minX("Nets")
    #expect(nets.count == 2 && nets.min()! > projects.max()! && abs(nets.max()! - groups.max()!) < 1, "\(projects) \(groups) \(nets)")
    #expect(await close(model))
}

/// R1: a DbLib tab in the hosted sidebar with every navigator group closed. The table and Linked Libraries groups' tasks reach
/// the model (`navigatorGroup`, closing) and none starts a load: no table page, no uses scan, no listing.
@MainActor @Test(.hostedWindow) func closedDbLibNavigatorGroupsStartNoLoad() async throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog)
    defer { try? FileManager.default.removeItem(at: catalog.deletingLastPathComponent()) }
    let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore())
    let browser = try #require(await model.openCatalog(source, backingCatalog: catalog))
    #if os(macOS)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1300, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(rootView: EditorShell(model: model)); window.orderFrontRegardless()
    defer { window.contentView = nil; window.close() }
    #else
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive })
    let previousKey = scene.windows.first { $0.isKeyWindow }
    // Landscape-wide, so the split view shows its sidebar.
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 1180, height: 820)
    window.rootViewController = UIHostingController(rootView: EditorShell(model: model)); window.makeKeyAndVisible()
    defer { window.isHidden = true; window.rootViewController = nil; previousKey?.makeKey() }
    #endif
    // The fixture's catalog and table groups: each task calls once, synchronously counting any load it starts.
    #expect(try await timingWait(.seconds(10)) { browser.summary?.tables.count == 1 && browser.navigatorGroupCalls >= 2 })
    #expect(browser.navigatorLoadStarts == 0 && browser.referenceUses == nil && browser.tableRecords.isEmpty)
    #expect(await model.closeAll())
}
