#if os(macOS)
import AppKit
import os
import SwiftiumEditorLibrary
import SwiftUI
import SwiftiumEditor
import SwiftiumEditorWorkspace
import SwiftiumSession

/// Weak UI registry only; document contents and grants remain in DocumentStore.
@MainActor enum CatalogWindows {
    final class Entry {
        weak var window: NSWindow?
        weak var model: BoardViewModel?
        init(window: NSWindow, model: BoardViewModel) { self.window = window; self.model = model }
    }
    static var entries: [Entry] = []
    /// Read by the window delegate; the models read the same state in their close and document-action guards.
    static var quitting: Bool { QuitState.shared.active }
    /// At launch: the model brings its window to the front and reads Option through AppKit.
    static func install() { BoardViewModel.focusWindow = { focus($0) }; BoardViewModel.optionHeld = { NSEvent.modifierFlags.contains(.option) } }
    static func register(_ window: NSWindow, model: BoardViewModel) {
        entries.removeAll { $0.window == nil || $0.window === window }
        entries.append(Entry(window: window, model: model))
    }
    static func focus(_ model: BoardViewModel) { entries.first { $0.model === model }?.window?.makeKeyAndOrderFront(nil) }
    static var warnOrphanedWork: () -> Void = {
        let alert = NSAlert()
        alert.messageText = "A closed scene still has unsaved work"
        alert.informativeText = "Reopen the library, sheet or DbLib, then Save or Discard its changes before quitting; a catalog edit still committing finishes by itself. Its data is retained."
        alert.addButton(withTitle: "Keep App Open"); alert.runModal()
    }
    static func prepareQuit(store: DocumentStore = .shared) async -> Bool {
        await BoardViewModel.prepareQuit(entries.compactMap(\.model), store: store, warnOrphanedWork: warnOrphanedWork)
    }
}

struct CatalogWindowBridge: NSViewRepresentable {
    let model: BoardViewModel
    /// A library tab (or a DbLib mapping a failed save left unsaved) has unsaved changes: the window's close button shows the native edited dot.
    var edited = false
    func makeNSView(context: Context) -> WindowView { WindowView(model: model) }
    func updateNSView(_ view: WindowView, context: Context) { view.install(); view.window?.isDocumentEdited = edited }
    final class WindowView: NSView {
        weak var model: BoardViewModel?
        private var bridge: Delegate?
        init(model: BoardViewModel) { self.model = model; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); install() }
        func install() {
            guard let window, let model else { return }
            if bridge == nil || window.delegate !== bridge {
                let original = (window.delegate as? Delegate)?.original ?? window.delegate
                let delegate = Delegate(model: model, original: original)
                bridge = delegate; window.delegate = delegate
            }
            CatalogWindows.register(window, model: model)
        }
    }
    /// Forward every unrelated SwiftUI/AppKit delegate selector to the original delegate.
    final class Delegate: NSObject, NSWindowDelegate {
        weak var model: BoardViewModel?
        nonisolated(unsafe) weak var original: (any NSWindowDelegate)?
        var approved = false
        var pending = false
        init(model: BoardViewModel, original: (any NSWindowDelegate)?) { self.model = model; self.original = original }
        nonisolated override func responds(to selector: Selector!) -> Bool { super.responds(to: selector) || original?.responds(to: selector) == true }
        nonisolated override func forwardingTarget(for selector: Selector!) -> Any? {
            if original?.responds(to: selector) == true { return original }
            return super.forwardingTarget(for: selector)
        }
        func windowShouldClose(_ sender: NSWindow) -> Bool {
            guard original?.windowShouldClose?(sender) ?? true else { return false }
            if approved { approved = false; return true }
            guard !pending, !CatalogWindows.quitting, let model, model.acceptsDocumentActions else { return false }
            pending = true
            Task { [weak self, weak sender] in
                defer { self?.pending = false }
                guard await model.prepareCatalogClose(), await model.closeAll(prepared: true), let self, let sender else { return }
                approved = true; sender.performClose(nil)
            }
            return false
        }
    }
}

/// Finder double-click / Open With. Fed by the app delegate and `.onOpenURL` (the same URL within one second counts once),
/// run through `BoardViewModel.openFileWhenIdle` in the main window; with no window yet it waits for a shell's `startSession`
/// (`drain`) or, after one second without any window, opens one. Read with: log stream --predicate 'category == "Open"'.
@MainActor enum FinderOpen {
    private static let log = Logger(subsystem: "engineering.paralax.Swiftium", category: "Open")
    private static var pending: [URL] = []
    private static var last: (url: URL, at: ContinuousClock.Instant)?
    /// Set by the shell: opens one more editor window.
    static var openWindow: (() -> Void)?

    static func receive(_ url: URL) {
        log.info("Open event \(url.lastPathComponent, privacy: .public)")
        if let last, last.url == url, ContinuousClock.now - last.at < .seconds(1) { log.info("Duplicate event ignored \(url.lastPathComponent, privacy: .public)"); return }
        last = (url, .now)
        if let model = targetModel() { run(url, in: model); return }
        log.info("Queued, no window yet \(url.lastPathComponent, privacy: .public)")
        pending.append(url)
        Task {
            try? await Task.sleep(for: .seconds(1))
            if !pending.isEmpty, targetModel() == nil { log.info("No window after 1 s, opening one"); openWindow?() }
        }
    }

    /// A shell finished `startSession`: it runs what arrived while no window was ready.
    static func drain(in model: BoardViewModel) {
        let urls = pending; pending = []
        for url in urls { run(url, in: model) }
    }

    private static func targetModel() -> BoardViewModel? {
        let entries = CatalogWindows.entries.filter { $0.window != nil && $0.model != nil }
        return (entries.first { $0.window?.isMainWindow == true } ?? entries.last)?.model
    }

    private static func run(_ url: URL, in model: BoardViewModel) {
        CatalogWindows.focus(model)
        Task {
            let opened = await model.openFileWhenIdle(url)
            log.info("\(opened ? "Ran" : "Refused", privacy: .public) \(url.lastPathComponent, privacy: .public)")
        }
    }
}

final class CatalogApplicationDelegate: NSObject, NSApplicationDelegate {
    private var pending = false
    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in for url in urls { FinderOpen.receive(url) } }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !pending else { return .terminateCancel }
        pending = true
        Task {
            let approved = await CatalogWindows.prepareQuit()
            pending = false; sender.reply(toApplicationShouldTerminate: approved)
        }
        return .terminateLater
    }
}
#else
import SwiftUI
import UIKit

/// Read the shell's own scene; connectedScenes has no ordering tied to keyboard focus.
struct CatalogSceneBridge: UIViewRepresentable {
    @Binding var scene: UIWindowScene?
    func makeUIView(context: Context) -> SceneView { SceneView(scene: $scene) }
    func updateUIView(_ view: SceneView, context: Context) { view.scene = $scene }
    final class SceneView: UIView {
        var scene: Binding<UIWindowScene?>
        init(scene: Binding<UIWindowScene?>) { self.scene = scene; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            Task { @MainActor [weak self] in
                guard let self else { return }
                scene.wrappedValue = window?.windowScene
            }
        }
    }
}
#endif
