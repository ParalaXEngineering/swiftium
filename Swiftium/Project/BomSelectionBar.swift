import Foundation
import SwiftiumEditorWorkspace
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession
import SwiftUI

struct BomSelectionBar: View {
    let model: BoardViewModel
    let tab: DocumentTab
    let selection: BomSelection
    /// Performance probes keep cache counts and completed-layout timing outside accessibility-query work.
    var presented: ((Set<Int>) -> Void)?
    var detailed: ((Set<Int>) -> Void)?
    var prepared: (() -> Void)?
    /// The window's commands: the bar's cluster (Show in Design, Go to Design, Variants).
    var context: CommandContext?

    #if DEBUG
    /// Hosted work-count probes: the quantity of the table the snapshot cache was last prepared for, and the last ids shown in detail.
    static var debugPreparedQuantity: Int?
    static var debugDetailed: Set<Int> = []
    #endif
    @State private var cachedSnapshot: Snapshot?
    @State private var cache: [Int: SelectionBar.Display] = [:]
    private struct Snapshot: Equatable {
        let table: BomTable?
        let compile: CompiledSnapshot.ID?
    }

    var body: some View {
        let _ = Perf.event("bom.selection.body")
        let table = model.boms[tab].flatMap { try? $0?.get() }
        let project = model.projects.first { $0.url == tab.project }
        let snapshot = Snapshot(table: table, compile: project?.snapshot?.id)
        BomSelectionContent(model: model, tab: tab, selection: selection, table: table, cache: cachedSnapshot == snapshot ? cache : [:],
                            compile: snapshot.compile, context: context, presented: presented, detailed: detailed)
        .task(id: snapshot) {
            cache = [:]
            let phase = PerfPhase.begin("snapshot")
            let details: [(Int,SelectionBar.Display)] = await Task.detached(priority: .userInitiated) {
                guard let table else { return [] }
                return table.lines.map { line in (line.id, SelectionBar.Display(table.info(line))) }
            }.value
            guard !Task.isCancelled else { return }
            phase.end(); Perf.event("bom.selection.prepared")
            cache = Dictionary(uniqueKeysWithValues: details)
            cachedSnapshot = snapshot
            #if DEBUG
            Self.debugPreparedQuantity = table?.totalQuantity
            #endif
            prepared?()
        }
    }
}

private struct BomSelectionContent: View {
    let model: BoardViewModel
    let tab: DocumentTab
    let selection: BomSelection
    let table: BomTable?
    let cache: [Int: SelectionBar.Display]
    let compile: CompiledSnapshot.ID?
    let context: CommandContext?
    var presented: ((Set<Int>) -> Void)?
    var detailed: ((Set<Int>) -> Void)?
    @State private var detailedSelection: Set<Int> = []
    @State private var detailedDisplay = SelectionBar.Display(ObjectInfo(kind: "BOM line", title: "No Selection"))

    var body: some View {
        let _ = Perf.event("bom.selection.content")
        let selected = selection.ids
        let lines = table?.lines.filter { selected.contains($0.id) } ?? []
        let display: SelectionBar.Display? = if let line = lines.first, lines.count == 1 {
            cache[line.id] ?? SelectionBar.Display(table?.info(line) ?? ObjectInfo(kind: "BOM line", title: line.designItemID))
        }
            else if !lines.isEmpty { SelectionBar.Display(ObjectInfo(kind: "BOM lines", title: "\(lines.count) lines", subtitle: lines.flatMap(\.designators).joined(separator: ", "))) }
            else { nil }
        // ponytail: cap the 184-point bar at six rows per column; Show all retains selectable values for every field.
        SelectionBar(info: nil, actions: EditorCommand.cluster(context), context: context, rowLimit: 6, selectableValues: false, prepared: detailedDisplay,
                     preparedHeader: display?.info ?? ObjectInfo(kind: "BOM line", title: "No Selection"),
                     summaryOnly: detailedSelection != selected || selected.isEmpty, emptySelection: selected.isEmpty)
        .onGeometryChange(for: Set<Int>.self) { _ in selected } action: { Perf.event("bom.selection.presented"); presented?($0) }
        .task(id: DetailRequest(selection: selected, info: display?.info, compile: compile, prepared: !cache.isEmpty)) {
            // ponytail: defer detail layout by 32 ms; keep only header/actions on the selection frame.
            do { try await Task.sleep(for: .milliseconds(32)) } catch { return }
            detailedDisplay = display ?? SelectionBar.Display(ObjectInfo(kind: "BOM line", title: "No Selection"))
            detailedSelection = selected
        }
        .onGeometryChange(for: Set<Int>?.self) { [detailedSelection] _ in detailedSelection == selected ? selected : nil } action: {
            if let ids = $0 {
                Perf.event("bom.selection.detailed")
                #if DEBUG
                BomSelectionBar.debugDetailed = ids
                #endif
                detailed?(ids)
            }
        }
    }

    private struct DetailRequest: Equatable {
        let selection: Set<Int>
        let info: ObjectInfo?
        let compile: CompiledSnapshot.ID?
        let prepared: Bool  // a selection made before the snapshot cache is ready gets its details once it is
    }
}
