import Foundation
import SwiftiumEditorLibrary
import SwiftiumEditor
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumApp
import SwiftiumEditorWorkspace

// R1 DbLib navigator timing helpers for the hosted work-count tests. The two timing tests (`dbLibNavigatorBaselineTiming`,
// `dbLibNavigatorGroupsLoadOnlyWhenOpened`) run in the package: SwiftiumEditorWorkspaceTests/Catalog/DbLibNavigatorTimingTests.swift.

/// Waits up to `limit` for `condition`; false when it never held.
@MainActor func timingWait(_ limit: Duration = .seconds(60), _ condition: () -> Bool) async throws -> Bool {
    let deadline = ContinuousClock.now + limit
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    return condition()
}
func timingMS(_ duration: Duration) -> String {
    let (seconds, attoseconds) = duration.components
    return String(format: "%.2fms", Double(seconds) * 1000 + Double(attoseconds) / 1e15)
}

/// The L4 catalog plus `count` rows, row 16 + n linking item `S<n>` of `big.SchLib` and `F<n>` of `big.PcbLib`, those two
/// libraries with `count` items each, and a DbLib for it, in one temporary folder.
func largeDbLibFixture(count: Int = 2000) async throws -> (catalog: URL, source: URL, root: URL) {
    let catalog = try CatalogFixture.make(extraRows: count), root = catalog.deletingLastPathComponent()
    try CatalogFixture.execute(catalog, sql: "UPDATE Parts SET SymbolPath='big.SchLib', Symbol='S'||(__swiftium_id-16), FootprintPath='big.PcbLib', Footprint='F'||(__swiftium_id-16) WHERE __swiftium_id>=16;")
    for (name, prefix) in [("big.SchLib", "S"), ("big.PcbLib", "F")] {
        let url = root.appending(path: name)
        try await LibraryFile.create(at: url)
        let store = DocumentStore(), owner = DocumentStore.Owner.make()
        let editor = try await store.library(at: url, for: owner)
        var adds: [LibraryEdit] = []
        for n in 0..<count { adds.append(.add(try await editor.newItemDraft(named: "\(prefix)\(n)"))) }
        _ = try await editor.apply(adds, base: await editor.current.token)
        try await editor.save()
        await store.releaseLibraryOwner(owner)
    }
    return (catalog, try CatalogFixture.makeDbLib(for: catalog), root)
}

/// The main-actor work the sidebar's body does per evaluation, timed over 20 runs: an open library editor item's "used by" lookup
/// and the smart view filter.
@MainActor func navigatorBodyTiming(_ browser: CatalogViewModel) -> String {
    let clock = ContinuousClock(), runs = 20
    let usedBy = clock.measure { for _ in 0..<runs { _ = browser.uses(of: "S1000", kind: .symbol, file: "big.SchLib") } } / runs
    let smart = clock.measure { for _ in 0..<runs { _ = browser.smartRows(.endOfLife) } } / runs
    return "usedBy=\(timingMS(usedBy)) smartViews=\(timingMS(smart))"
}

/// Five record clicks on the loaded page: selection set to the inspected record shown (`selected`), average and worst.
@MainActor func selectionClickTiming(_ browser: CatalogViewModel) async throws -> String {
    let clock = ContinuousClock(), keys = (browser.page?.rows ?? []).dropFirst(3).prefix(5).map(\.record.key)
    var times: [Duration] = []
    for key in keys {
        let start = clock.now
        browser.selection = key
        #expect(try await timingWait { browser.selected?.record.key == key })
        times.append(clock.now - start)
    }
    let total = times.reduce(Duration.zero, +)
    return "clicks=\(times.count) avg=\(timingMS(total / max(times.count, 1))) max=\(timingMS(times.max() ?? .zero))"
}
