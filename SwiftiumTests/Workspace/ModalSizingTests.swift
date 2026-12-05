import Foundation
import SwiftUI
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditorSchematic
@testable import SwiftiumApp
import SwiftiumEditorWorkspace
import ParalaXSwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

private func near(_ a: CGSize, _ b: CGSize) -> Bool { abs(a.width - b.width) < 1 && abs(a.height - b.height) < 1 }

private struct ModalHost<Modal: View>: View {
    let modal: Modal
    var body: some View { Color.clear.sheet(isPresented: .constant(true)) { modal.environment(\.colorScheme, .light) } }
}

/// Writes `scratchpad`-bound PNGs into the host's temporary folder (`Q12-ui-shots`) when SWIFTIUM_SHOTS=1.
@MainActor private func writeShot(_ png: Data?, name: String) throws {
    guard shotsEnabled else { return }
    let folder = FileManager.default.temporaryDirectory.appending(path: "Q12-ui-shots", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try #require(png).write(to: folder.appending(path: name + ".png"))
}

#if os(macOS)
/// A titled window whose content is `size`, presenting `modal` as a SwiftUI sheet.
@MainActor func modalWindow(_ modal: some View, size: CGSize) async throws -> NSWindow {
    let screen = try #require(NSScreen.main).visibleFrame
    let window = NSWindow(contentRect: .init(x: screen.minX, y: screen.maxY - size.height, width: size.width, height: size.height), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.appearance = NSAppearance(named: .aqua)
    window.contentView = NSHostingView(rootView: ModalHost(modal: modal))
    window.makeKeyAndOrderFront(nil)
    for _ in 0..<200 where window.attachedSheet == nil { try await Task.sleep(for: .milliseconds(20)) }
    _ = try #require(window.attachedSheet)
    try await Task.sleep(for: .milliseconds(600))
    return window
}

/// Resizes the presenting window and waits for the sheet to follow.
@MainActor func resizeModalWindow(_ window: NSWindow, to size: CGSize, expecting expected: CGSize) async throws {
    window.setContentSize(size)
    for _ in 0..<100 where !near(modalSize(window), expected) { try await Task.sleep(for: .milliseconds(20)) }
    try await Task.sleep(for: .milliseconds(300))
}

@MainActor func modalSize(_ window: NSWindow) -> CGSize { window.attachedSheet?.contentLayoutRect.size ?? .zero }

@MainActor func modalShot(_ window: NSWindow, name: String) throws {
    guard shotsEnabled else { return }
    let view = try #require(window.attachedSheet?.contentView)
    view.layoutSubtreeIfNeeded()
    let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: rep)
    try writeShot(rep.representation(using: .png, properties: [:]), name: name)
}

@MainActor func closeModalWindow(_ window: NSWindow) {
    if let sheet = window.attachedSheet { window.endSheet(sheet) }
    window.close()
}
#else
/// A key window filling the foreground scene, presenting `modal` as a SwiftUI sheet.
@MainActor func modalWindow(_ modal: some View) async throws -> UIWindow {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive })
    let window = UIWindow(windowScene: scene)
    window.overrideUserInterfaceStyle = .light
    window.rootViewController = UIHostingController(rootView: ModalHost(modal: modal))
    window.makeKeyAndVisible()
    for _ in 0..<200 where window.rootViewController?.presentedViewController == nil { try await Task.sleep(for: .milliseconds(20)) }
    _ = try #require(window.rootViewController?.presentedViewController)
    try await Task.sleep(for: .milliseconds(800))
    return window
}

@MainActor func modalSize(_ window: UIWindow) -> CGSize { window.rootViewController?.presentedViewController?.view.bounds.size ?? .zero }

/// Gives the hosted window the screen's portrait or landscape size (iPadOS refuses programmatic rotation in windowed mode),
/// as a rotation or a Stage Manager resize does, and waits for the sheet to follow.
@MainActor func rotate(_ window: UIWindow, landscape: Bool) async throws {
    let screen = try #require(window.windowScene).screen.bounds.size
    let long = max(screen.width, screen.height), short = min(screen.width, screen.height)
    window.frame = CGRect(origin: .zero, size: landscape ? CGSize(width: long, height: short) : CGSize(width: short, height: long))
    try await Task.sleep(for: .milliseconds(1200))
}

@MainActor func modalShot(_ window: UIWindow, name: String) throws {
    let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
    try writeShot(image.pngData(), name: name)
}

@MainActor func closeModalWindow(_ window: UIWindow) async {
    window.rootViewController?.dismiss(animated: false)
    try? await Task.sleep(for: .milliseconds(300))
    window.isHidden = true; window.rootViewController = nil
}
#endif

/// The properties modal (three net labels) presented on a window: 85 % x 88 % of it, at most 560 wide.
@MainActor @Test(.hostedWindow) func propertiesModalFollowsThePresentingWindow() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "S.SchDoc")
    try schematicFixture(["|RECORD=31|SYSTEMFONT=1|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Arial",
        "|RECORD=25|TEXT=A|LOCATION.X=100|FONTID=1", "|RECORD=25|TEXT=B|LOCATION.X=200|FONTID=1", "|RECORD=25|TEXT=C|LOCATION.X=300|FONTID=1"]).write(to: file)
    let model = BoardViewModel(); await model.openDocument(file)
    let viewer = try #require(model.selectedTab.flatMap { model.viewers[$0] })
    for _ in 0..<400 where !(viewer.document != nil && viewer.canEdit && viewer.isCurrent) { try await Task.sleep(for: .milliseconds(25)) }
    let sheet = try #require(viewer.document)
    viewer.applyFindSimilar(Set(sheet.drawingOrder.dropFirst()), select: true, clear: true, zoom: false, mask: false)
    viewer.beginProperties()
    let draft = try #require(viewer.draft)
    let modal = LibraryEditBar(viewer: viewer, draft: draft)
    #if os(macOS)
    let window = try await modalWindow(modal, size: CGSize(width: 1200, height: 800))
    defer { closeModalWindow(window) }
    #expect(near(modalSize(window), CGSize(width: 560, height: 704)), "\(modalSize(window))")
    try modalShot(window, name: "Q12-ui-mac-properties-1200x800")
    // A narrower, shorter window: the width falls under the 560 maximum and the height follows while the sheet is open.
    let expected = ModalLayout.properties.size(in: CGSize(width: 600, height: 620))
    try await resizeModalWindow(window, to: CGSize(width: 600, height: 620), expecting: expected)
    #expect(near(modalSize(window), expected) && expected.width < 560, "\(modalSize(window)) vs \(expected)")
    try modalShot(window, name: "Q12-ui-mac-properties-600x620")
    #else
    let window = try await modalWindow(modal)
    try await rotate(window, landscape: false)
    let portrait = modalSize(window)
    #expect(near(portrait, ModalLayout.properties.size(in: window.bounds.size)), "\(portrait) in \(window.bounds.size)")
    try modalShot(window, name: "Q12-ui-ipad-properties-portrait")
    try await rotate(window, landscape: true)
    let landscape = modalSize(window)
    #expect(near(landscape, ModalLayout.properties.size(in: window.bounds.size)) && !near(landscape, portrait), "\(landscape) in \(window.bounds.size)")
    try modalShot(window, name: "Q12-ui-ipad-properties-landscape")
    // Back to portrait: a growing window is followed too.
    try await rotate(window, landscape: false)
    #expect(near(modalSize(window), portrait), "\(modalSize(window))")
    await closeModalWindow(window)
    #endif
    viewer.cancelEditing()
    #expect(await model.closeAll())
}

#if os(iOS)
/// Two windows of different sizes: the modal follows the one presenting it, not the key one.
@MainActor @Test(.hostedWindow) func modalSizesFromItsPresentingWindowNotTheKeyWindow() async throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive })
    let key = UIWindow(windowScene: scene)
    key.rootViewController = UIViewController(); key.makeKeyAndVisible()
    defer { key.isHidden = true; key.rootViewController = nil }
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 800, height: 1000)
    window.rootViewController = UIHostingController(rootView: ModalHost(modal: Color.red.modalSizing(.wide)))
    window.isHidden = false
    // Wait for the presentation to settle (slow under load) rather than a fixed delay; a modal sized from the key window never does.
    let expected = ModalLayout.wide.size(in: window.bounds.size), deadline = ContinuousClock.now + .seconds(30)
    while !near(modalSize(window), expected), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    #expect(key.isKeyWindow && key.bounds.size != window.bounds.size)
    #expect(near(modalSize(window), ModalLayout.wide.size(in: window.bounds.size)), "\(modalSize(window))")
    await closeModalWindow(window)
}
#endif
