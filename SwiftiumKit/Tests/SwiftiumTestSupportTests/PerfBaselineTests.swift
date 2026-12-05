import Foundation
import Testing
@testable import SwiftiumTestSupport

@Test func perfLineHasTheAgentFormat() {
    #expect(PerfBaseline.line("pcb-click", .interactive, .milliseconds(58) + .microseconds(260)) == "PERF pcb-click class=interactive ms=58.3")
}

@Test func baselineFileListsEveryScenarioWithItsTest() throws {
    let file = try JSONDecoder().decode(PerfBaseline.File.self, from: Data(contentsOf: PerfBaseline.file))
    #expect(Set(file.scenarios.keys) == ["pcb-via-edit", "pcb-track-edit", "pcb-rule-edit", "pcb-component-move", "catalog-component-open", "catalog-open-dblib", "catalog-page", "catalog-edit", "part-query-refresh", "part-facet", "part-query-refresh-cached", "display-table-build", "catalog-grid-reload", "catalog-first-open", "intlib-tab-open", "catalog-prefetch","catalog-row-selection", "footprint-tab", "footprint-esc", "pcb-click", "tab-switch", "pcb-large-open", "pcb-large-text-edit", "pcb-large-save", "pcb-large-component-move-save", "pcb-large-target-open", "pcb-large-target-update", "pcb-large-target-pad-edit", "pcb-large-target-save",
        "pcb-large-multi-pad-edit", "pcb-large-track-undo", "pcb-large-track-redo", "pcb-large-move-drag", "pcb-large-track-drag", "pcb-large-polygon-vertex-drag", "pcb-large-polygon-edge-drag", "pcb-large-polygon-delete", "pcb-large-polygon-delete-poured", "pcb-snap-hover", "pcb-large-rect-enclose", "pcb-large-click-select", "pcb-large-net-highlight", "pcb-large-layer-toggle", "pcb-large-frame-far", "pcb-large-frame-mid", "pcb-large-frame-near", "pcb-large-overlay-1000", "sheet-click-bodies", "sheet-drag-bodies", "canvas-hide-drag", "pcb-medium-open", "pcb-large-gerber", "pcb-drc-run", "pcb-drc-run-gpu", "pcb-large-drc-advance",
        "pcb-large-properties-open", "pcb-repour-after-via-move", "pcb-check-after-repour", "pcb-repour-large", "pcb-repour-viewer-patch", "pcb-large-preview-track-width", "pcb-large-preview-via-size", "pcb-large-preview-pad-size", "pcb-large-preview-text-height", "pcb-rotate-component", "pcb-large-polygon-rotate", "pcb-large-rotate-component", "pcb-large-component-move", "pcb-large-move-structural-check", "pcb-paste-polygon", "pcb-paste-component",
        "pcb-small-preview-track-width", "pcb-small-preview-via-size", "pcb-small-preview-pad-size", "pcb-small-preview-text-height", "pcb-large-dimension-edit", "pcb-large-polygon-preview", "pcb-large-polygon-hatch-done",
        "doc-sheet-open", "doc-sheet-edit", "doc-sheet-edit-text", "doc-sheet-save", "doc-sheet-close", "doc-project-open", "doc-project-apply", "doc-project-apply.background", "eco-diff.background", "eco-evaluate", "eco-apply", "eco-place-50", "eco-apply-place", "doc-project-close", "doc-schlib-open", "doc-schlib-select-largest", "doc-schlib-edit", "doc-schlib-save", "doc-schlib-close", "doc-pcblib-open", "doc-pcblib-select-largest", "doc-pcblib-edit", "doc-pcblib-save", "doc-pcblib-close", "doc-outjob-project-open", "doc-outjob-open", "doc-outjob-edit", "doc-outjob-edit-rename", "doc-outjob-save", "doc-outjob-close", "bom-open", "bom-select", "pcb-export3d-vector-pdf", "pcb-export3d-vector-svg", "pcb-live-markers", "pcb-violation-bubbles", "pcb-component-delete", "pcb-drag-preview-fork", "pcb-large-selection-drag"])
    #expect(file.scenarios.values.allSatisfy { !$0.test.isEmpty })
}

@Test func checkFailsAboveALimitForAnotherClassAndForAMissingScenario() throws {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".json"); defer { try? FileManager.default.removeItem(at: url) }
    try Data(#"{"scenarios": {"s": {"test": "T", "class": "loading", "ms": null, "limits": {"a": 1}}}}"#.utf8).write(to: url)
    PerfBaseline.check("s", .loading, .zero, ["a": 1, "b": 0], file: url)
    let empty = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".json"); defer { try? FileManager.default.removeItem(at: empty) }
    try Data(#"{"scenarios": {"e": {"test": "T", "class": "loading", "ms": null, "limits": {}}}}"#.utf8).write(to: empty)
    withKnownIssue { PerfBaseline.check("s", .loading, .zero, ["a": 1, "b": 9], file: url) }  // new work under an unlisted name
    PerfBaseline.check("s", .loading, .zero, ["a": 1, "work.checkEncodes": 9], file: url)  // repour-opt I1: gated where listed only
    withKnownIssue { PerfBaseline.check("s", .loading, .zero, ["a": 2], file: url) }
    withKnownIssue { PerfBaseline.check("s", .loading, .zero, [:], file: url) }  // a package limit key must be measured
    let hosted = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".json"); defer { try? FileManager.default.removeItem(at: hosted) }
    try Data(#"{"scenarios": {"s": {"test": "SwiftiumAppTests/t()", "class": "loading", "ms": null, "limits": {"a": 1, "work.x": 0}}}}"#.utf8).write(to: hosted)
    PerfBaseline.check("s", .loading, .zero, ["work.x": 0], file: hosted)  // an app Perf name absent from the counts is zero
    withKnownIssue { PerfBaseline.check("s", .loading, .zero, ["a": 1], file: hosted) }  // a work.* key must be measured
    withKnownIssue { PerfBaseline.check("s", .interactive, .zero, [:], file: url) }
    PerfBaseline.check("e", .loading, .zero, ["a": 3], file: empty)  // no limits yet: only prints
    withKnownIssue { PerfBaseline.check("missing", .loading, .zero, ["a": 0], file: url) }
}
