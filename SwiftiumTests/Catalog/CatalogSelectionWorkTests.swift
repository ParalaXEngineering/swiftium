import Foundation
import SwiftiumEditorLibrary
import SwiftiumEditor
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import SwiftUI
import Testing
@testable import SwiftiumApp
import SwiftiumEditorWorkspace

#if DEBUG
/// Q-L6: the work one record-table click does through the full shell (view bodies, command tables, inspect and resolve
/// intervals, from `Perf.counts()`), checked against `catalog-row-selection` in `tools/perf-baseline.json`. Its limits are the
/// iPad counts measured after the fix (2026-11-02: browser 1, table 1, inspector 3, cluster 3, commands.all 0, shell.body 0; D2 2026-11-15 removed the inspector, so its two limits are gone); no
/// limit is above the pre-fix count (batch rule; commands.all keeps 2 of its former 8 as slack for menu rebuilds). The Q-L1
/// regression (shell.body 2, commands.all 16) fails it. Before the fix (main a342b7f5): browser 1, table 1, inspector 3 (+9 bars),
/// cluster 9, commands.all 8, and Q-L1 had raised shell.body to 2.
@MainActor @Test func catalogSelectionWorkCounts() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore())
    let host = try ShellWorkHost(model); defer { host.close() }
    let browser = try #require(await model.openCatalog(url))
    #expect(try await timingWait { (browser.page?.rows.count ?? 0) >= 2 && !browser.isSearching })
    await browser.grantRoot(root)
    let keys = (browser.page?.rows ?? []).map(\.record.key)
    try #require(keys.count >= 2)
    func selected(_ key: CatalogRecordKey) -> Bool { browser.selected?.record.key == key && !browser.isResolving }
    browser.selection = keys[0]
    #expect(try await timingWait { selected(keys[0]) })
    let elapsed = try await host.measure { browser.selection = keys[1] } until: { selected(keys[1]) }
    let counts = Perf.counts()
    PerfBaseline.check("catalog-row-selection", .interactive, elapsed, counts)
    // The browser did render (D2: the inspector bar is gone, a record has no bottom bar).
    #expect(counts["catalog.browser", default: 0] >= 1)
    #expect(await model.closeAll())
}
#endif
