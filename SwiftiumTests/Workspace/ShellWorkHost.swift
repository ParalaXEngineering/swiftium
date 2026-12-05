import Foundation
import SwiftiumEditor
import SwiftiumModel
import SwiftUI
import Testing
@testable import SwiftiumApp
import SwiftiumEditorWorkspace

#if DEBUG
/// The hosted work-count scenarios' host (stage 2 D3, `tools/perf-baseline.json`): `model` in a real `EditorShell`, in an
/// offscreen window on the Mac and a window of the active scene on the iPad. `Perf` counts are process-wide: the scheme runs
/// hosted tests serially (parallelizable NO).
@MainActor final class ShellWorkHost {
    #if os(macOS)
    private let window: NSWindow
    #else
    private let window: UIWindow, host: UIHostingController<ShellWorkRoot>, previousKey: UIWindow?
    #endif

    /// `menus`: the Mac menu bar's `CommandItems` sections too, on the shell's model, hidden behind it (the iPad has no menu bar
    /// on this window), so a scenario counts what the menus re-run.
    init(_ model: BoardViewModel, menus: Bool = false) throws {
        #if os(macOS)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1300, height: 900), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ShellWorkRoot(model: model, menus: menus))
        #else
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive })
        previousKey = scene.windows.first { $0.isKeyWindow }
        window = UIWindow(windowScene: scene); host = UIHostingController(rootView: ShellWorkRoot(model: model, menus: menus))
        window.frame = CGRect(x: 0, y: 0, width: 1180, height: 820)
        window.rootViewController = host; window.makeKeyAndVisible()
        #endif
    }

    func close() {
        #if os(macOS)
        window.contentView = nil; window.close()
        #else
        window.isHidden = true; window.rootViewController = nil; previousKey?.makeKey()
        #endif
    }

    /// Time spent in `layout()` since the last `measure` started (a `PERF-PHASE` of the footprint scenario).
    private(set) var layoutTime = Duration.zero

    func layout() {
        let clock = ContinuousClock(), start = clock.now
        defer { layoutTime += clock.now - start }
        #if os(macOS)
        window.contentView?.layoutSubtreeIfNeeded()
        #else
        window.layoutIfNeeded(); host.view.layoutIfNeeded()
        #endif
    }

    /// The rows of the widest native table in the shell (the detail table, not a sidebar list): `NSTableView.numberOfRows` on the
    /// Mac, the visible cells of a `UICollectionView`/`UITableView` on the iPad (the BOM table's first display).
    /// Only tables on screen (in a window, no hidden ancestor); the widest wins whatever its row count, so a narrower populated
    /// sidebar list cannot satisfy a wait on a still-empty detail table.
    func tableRows() -> Int {
        tables().filter(\.onScreen).max { $0.width < $1.width }?.rows ?? 0
    }

    /// Every native table in the shell, for the diagnostic of a failed wait.
    func tables() -> [(name: String, width: CGFloat, rows: Int, onScreen: Bool, hidden: Bool)] {
        #if os(macOS)
        func collect(_ view: NSView, hidden: Bool) -> [(name: String, width: CGFloat, rows: Int, onScreen: Bool, hidden: Bool)] {
            let hidden = hidden || view.isHidden
            let own = (view as? NSTableView).map { [(String(describing: type(of: $0)), view.bounds.width, $0.numberOfRows, view.window != nil && !hidden, hidden)] } ?? []
            return own + view.subviews.flatMap { collect($0, hidden: hidden) }
        }
        return window.contentView.map { collect($0, hidden: false) } ?? []
        #else
        func collect(_ view: UIView, hidden: Bool) -> [(name: String, width: CGFloat, rows: Int, onScreen: Bool, hidden: Bool)] {
            let hidden = hidden || view.isHidden
            let cells = (view as? UICollectionView)?.visibleCells.count ?? (view as? UITableView)?.visibleCells.count
            let own = cells.map { [(String(describing: type(of: view)), view.bounds.width, $0, view.window != nil && !hidden, hidden)] } ?? []
            return own + view.subviews.flatMap { collect($0, hidden: hidden) }
        }
        return collect(host.view, hidden: false)
        #endif
    }

    /// The shell's 2D canvas view (the first in the window), to drive pointer events through it.
    func canvas() -> BoardCanvasView? {
        #if os(macOS)
        func find(_ view: NSView) -> BoardCanvasView? { view as? BoardCanvasView ?? view.subviews.lazy.compactMap(find).first }
        return window.contentView.flatMap(find)
        #else
        func find(_ view: UIView) -> BoardCanvasView? { view as? BoardCanvasView ?? view.subviews.lazy.compactMap(find).first }
        return find(host.view)
        #endif
    }

    /// Main run-loop busy time (afterWaiting to beforeWaiting) and the longest single iteration of the last `measure` (`PERF-PHASE`).
    private(set) var mainBusy = Duration.zero, mainLongest = Duration.zero

    private static let settleRounds = 5, settleSleep = Duration.milliseconds(40)

    /// Five 40 ms layout rounds.
    func settle() async throws {
        for _ in 0..<Self.settleRounds {
            try await Task.sleep(for: Self.settleSleep)
            layout()
        }
    }

    /// One scenario action: settles, zeroes `Perf.counts()` (and the `WorkCount` of a tracked `work` document), runs `action`
    /// and waits for `done`; the elapsed time is the wall clock from the action start to the end of the last settle layout, minus the nominal settle sleeps. Settles
    /// again before returning, so the counts include the views the action invalidated.
    func measure(work: DocumentID? = nil, _ action: () async throws -> Void, until done: () -> Bool) async throws -> Duration {
        try await settle()
        // B275: under load a refresh queued by the previous action can land after the fixed rounds and be counted in this window;
        // keep settling (bounded) until no counter moves in a round. Before the clock starts, so the timing is unaffected.
        for _ in 0..<20 {
            let before = (Perf.counts(), Perf.bodyCounts())
            try await Task.sleep(for: Self.settleSleep); layout()
            if Perf.counts() == before.0, Perf.bodyCounts() == before.1 { break }
        }
        Perf.resetCounts(); Perf.resetBodyCounts()
        if let work { WorkCount.reset(work) }
        layoutTime = .zero; mainBusy = .zero; mainLongest = .zero
        let clock = ContinuousClock(), start = clock.now
        // The handler runs on the main thread, as does this function; the box only satisfies the Sendable block type.
        final class Box: @unchecked Sendable { var began: ContinuousClock.Instant?, busy = Duration.zero, longest = Duration.zero }
        let box = Box(); box.began = start
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity([.afterWaiting, .beforeWaiting]).rawValue, true, 0) { _, activity in
            if activity == .afterWaiting { box.began = clock.now } else if let b = box.began { let d = clock.now - b; box.busy += d; box.longest = max(box.longest, d); box.began = nil }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        // Observes the whole measured window, settle included: the returned time counts the settle rounds' work too (a sheet
        // presented after `done` holds is drawn there).
        defer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes); mainBusy = box.busy; mainLongest = box.longest }
        try await action()
        #expect(try await timingWait(.seconds(60), done))
        layout()
        try await settle()
        // Wall clock minus the requested sleeps: under load (sleeps overshoot) this over-reports, never under-reports.
        return clock.now - start - Self.settleSleep * Self.settleRounds
    }
}
/// The host's root: the shell, and with `menus` the menu bar's sections behind it.
struct ShellWorkRoot: View {
    let model: BoardViewModel, menus: Bool
    var body: some View {
        EditorShell(model: model).background {
            if menus {
                let context = CommandContext(model: model)
                VStack {
                    CommandItems(context: context, section: .open); CommandItems(context: context, section: .file)
                    CommandItems(context: context, section: .history); CommandItems(context: context, section: .edit)
                    CommandItems(context: context, section: .align); CommandItems(context: context, section: .view)
                    CommandItems(context: context, section: .grid); CommandItems(context: context, section: .place)
                    CommandItems(context: context, section: .design); CommandItems(context: context, section: .tools)
                    CommandItems(context: context, section: .report)
                }.hidden()
            }
        }
    }
}
#endif
