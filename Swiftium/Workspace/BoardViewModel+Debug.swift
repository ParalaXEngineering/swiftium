import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorPCB
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession

#if DEBUG
/// Debug launch hooks (gui-handoff "Debug launch arguments"), run by the editor shell.
extension BoardViewModel {
    /// UITEST_PCB_DEMO (screenshot UI test): a generated project, an ASCII board of tracks on the top and bottom layers, written
    /// to the temporary folder and opened with its PCB tab.
    func openScreenshotDemo() async {
        guard ProcessInfo.processInfo.arguments.contains("UITEST_PCB_DEMO"), projects.isEmpty else { return }
        let folder = FileManager.default.temporaryDirectory.appending(path: "SwiftiumPCBDemo")
        var board = ["|RECORD=Board|KIND=Protel_Advanced_PCB|LAYER1NAME=Top Layer|LAYER32NAME=Bottom Layer|"]
        for i in 0..<60 {
            board.append("|RECORD=Track|LAYER=TOP|X1=\(i * 50)mil|Y1=0mil|X2=\(i * 50 + 200)mil|Y2=2000mil|WIDTH=12mil|")
            board.append("|RECORD=Track|LAYER=BOTTOM|X1=0mil|Y1=\(i * 35)mil|X2=3000mil|Y2=\(i * 35 + 100)mil|WIDTH=8mil|")
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try SafeWrite.write(Data((board.joined(separator: "\n") + "\n").utf8), to: folder.appending(path: "Demo.PcbDoc"))
            try SafeWrite.write(Data("[Design]\n[Document1]\nDocumentPath=Demo.PcbDoc\n".utf8), to: folder.appending(path: "Demo.PrjPcb"))
        } catch { self.error = "Demo project: \(error)"; return }
        await openProject(folder.appending(path: "Demo.PrjPcb"))
        if let project = projects.last, let tab = project.references.lazy.compactMap({ DocumentTab(project: project.url, reference: $0) }).first {
            open(tab)
        }
    }

    /// -tabCycle n [-tabCycleDelay ms, default 500]: selects each open tab in order, n rounds (profiling).
    func debugTabCycle() async {
        let defaults = EditorSettings.store
        guard defaults.integer(forKey: "tabCycle") > 0 else { return }
        let delay = defaults.object(forKey: "tabCycleDelay") == nil ? 500 : defaults.integer(forKey: "tabCycleDelay")
        for _ in 0..<defaults.integer(forKey: "tabCycle") {
            for tab in tabs { selectedTab = tab; try? await Task.sleep(for: .milliseconds(delay)) }
        }
    }

    /// -pcbCommit 'Field=value' (a Properties field, e.g. `Diameter=30mil`): once the board is loaded and `-select` picked objects,
    /// commits that edit as Properties' Done does (interval `pcb.commit`, and `commit.frame` to the next presented frame), then
    /// undoes it so `-pcbClickRepeat` rounds, `-pcbClickDelay` ms apart, see the same board. Never saves. There is no PCB delete edit yet.
    func debugCommit(_ spec: String, repeat rounds: Int, delay: Int) async {
        guard let tab = selectedTab, let pcb = pcbViewers[tab], let editor = pcbConstraints(for: tab), let eq = spec.firstIndex(of: "=") else { return }
        for _ in 0..<600 where pcb.board == nil || pcb.isLoading || pcb.selection.isEmpty { try? await Task.sleep(for: .milliseconds(50)) }
        for _ in 0..<max(rounds, 1) {
            guard let draft = PcbPropertiesDraft(pcb.selection, editor: editor, unit: pcb.controls.measurementUnit) else { return }
            await draft.load()
            draft.edit(String(spec[..<eq]), String(spec[spec.index(after: eq)...]))
            // No change (or an equal value, 30mil and 30 mil) commits nothing: undo would take back an earlier edit.
            guard !draft.changes.isEmpty else { return }
            let span = Perf.begin("pcb.commit")
            FrameSpan.begin("commit.frame", held: true)
            let ok = await draft.commit()
            span.end(discarded: !ok)
            // A refused commit leaves `commit.frame` held: its timeout ends it discarded.
            guard ok else { return }
            FrameSpan.rearm()
            // The version this commit's own edit produced, taken on the edit queue (a queued edit may already be shown); its
            // base when the value was equal.
            guard let mine = draft.committedVersion, mine != draft.base else { return }
            try? await Task.sleep(for: .milliseconds(delay))
            // Another edit during the delay is the latest history entry: undo(ifCurrent:) leaves it (checked on the edit queue).
            guard await editor.undo(ifCurrent: mine) else { return }
            try? await Task.sleep(for: .milliseconds(delay))
        }
    }

    /// -probeNet (a net, bus or harness): waits for the compiled project (and -probeDelay seconds), opens the probe; -probeTap then taps the tile with that title.
    func debugProbe(_ net: String, tap: String?) async {
        for _ in 0..<600 where projects.last?.compiled == nil { try? await Task.sleep(for: .milliseconds(100)) }
        // -probeDelay <seconds>: lets the background scene builds finish first (warm timing).
        try? await Task.sleep(for: .seconds(EditorSettings.store.double(forKey: "probeDelay")))
        // A bus or harness name probes all its members.
        if let last = projects.last, last.compiled?.groups[net.uppercased()] != nil { probe(group: net, in: last.url) } else { probe(net: net) }
        guard let tap, let state = probe, let tile = state.probe.tiles.first(where: { $0.title == tap }) else { return }
        try? await Task.sleep(for: .seconds(2))
        focus(tile, of: state)
    }

    /// -probePart: the component probe once the compiled project exists (after -probeDelay seconds).
    func debugProbe(parts: [String]) async {
        for _ in 0..<600 where projects.last?.compiled == nil { try? await Task.sleep(for: .milliseconds(100)) }
        try? await Task.sleep(for: .seconds(EditorSettings.store.double(forKey: "probeDelay")))
        probe(parts: parts)
    }

    /// -highlightNet <net> highlights a net; -netColor 'NET:RRGGBB' (or a list) sets colour overrides; after the compiled project.
    /// -selectTab <name> then selects an open tab (a sheet switch after a probe tile tap).
    func debugNetHighlight() async {
        let defaults = EditorSettings.store
        defer {
            if let name = defaults.string(forKey: "selectTab"), let tab = tabs.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) { selectedTab = tab }
        }
        let colors = defaults.stringArray(forKey: "netColor") ?? defaults.string(forKey: "netColor").map { [$0] } ?? []
        guard defaults.string(forKey: "highlightNet") != nil || !colors.isEmpty else { return }
        for _ in 0..<600 where projects.last?.compiled == nil { try? await Task.sleep(for: .milliseconds(100)) }
        guard let project = projects.last?.url else { return }
        for value in colors {
            guard let colon = value.lastIndex(of: ":"), let rgb = UInt32(value[value.index(after: colon)...], radix: 16) else { continue }
            let color = SceneColor(red: Float(rgb >> 16 & 255) / 255, green: Float(rgb >> 8 & 255) / 255, blue: Float(rgb & 255) / 255)
            setColor(color, forNet: String(value[..<colon]), in: project)
        }
        if let net = defaults.string(forKey: "highlightNet") { highlight(net: net, in: project) }
    }

    /// -openProject <path> or '("A.PrjPcb","B.PrjPcb")' (documents open in the last); then -openDocument <file name> or -openDocument '("A.SchDoc","B.PcbDoc")' opens tabs ("Variants": the variant tab); -selectVariant <name> selects a variant first.
    func openLaunchProject(defaults: UserDefaults = EditorSettings.store) async {
        guard let paths = defaults.stringArray(forKey: "openProject") ?? defaults.string(forKey: "openProject").map({ [$0] }), projects.isEmpty else { return }
        // A document path (not a .PrjPcb or folder) opens on its own.
        for path in paths {
            let url = URL(filePath:(path as NSString).expandingTildeInPath)
            if ["schdoc", "pcbdoc", "schlib", "pcblib"].contains(url.pathExtension.lowercased()) { await openDocument(url) } else { await openProject(url) }
        }
        // -libraryItem <name> [-libraryPart n] shows that item of the opened library; -librarySelectAll YES selects what it shows,
        // -librarySelect <kind> its first object of that kind (Pad, Track, Pin, ...); -libraryProperties YES puts the bar in edit
        // mode for it; -libraryCursor 'x,y' (mil) sets the status area's cursor; -placeScript runs placement steps (`debugPlace`).
        if let tab = selectedTab, let viewer = libraryViewers[tab], ["libraryItem", "librarySelectAll", "librarySelect", "libraryCursor", "placeScript"].contains(where: { defaults.object(forKey: $0) != nil }) {
            await viewer.waitUntilLoaded()
            if let name = defaults.string(forKey: "libraryItem"), let item = viewer.items.first(where: { $0.value.name == name }) {
                show(item.id, part: defaults.object(forKey: "libraryPart") == nil ? nil : defaults.integer(forKey: "libraryPart"), of: tab)
            }
            let deadline = ContinuousClock.now + .seconds(5)
            while viewer.scene == nil || viewer.isSceneLoading, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
            if defaults.bool(forKey: "librarySelectAll") { viewer.selectAll() }
            if let kind = defaults.string(forKey: "librarySelect") { viewer.debugSelect(kind: kind) }
            if let xy = defaults.string(forKey: "libraryCursor")?.split(separator: ",").compactMap({ Double($0) }), xy.count == 2 { viewer.controls.cursor = ScenePoint(x: xy[0] * 10_000, y: xy[1] * 10_000) }
            if defaults.bool(forKey: "libraryProperties") { viewer.beginProperties() }
            // -placeRepeat n runs the script n times (profiling).
            if let script = defaults.string(forKey: "placeScript") { for _ in 0..<max(defaults.object(forKey: "placeRepeat") == nil ? 1 : defaults.integer(forKey: "placeRepeat"), 1) { await viewer.debugPlace(script) } }
        }
        guard let project = projects.last,
              let names = defaults.stringArray(forKey: "openDocument") ?? defaults.string(forKey: "openDocument").map({ [$0] }) else { return }
        if let variant = defaults.string(forKey: "selectVariant") { selectVariant(variant, of: project.url) }
        for name in names {
            if name == "Variants" { open(DocumentTab(variantsOf: project.url)); continue }
            // "Layer Stack" / "Constraint Manager" ("Design Rules"): that view of the project's first found PCB.
            if name == "Layer Stack" || name == "Constraint Manager" || name == "Design Rules" {
                if let pcb = project.references.lazy.compactMap({ DocumentTab(project: project.url, reference: $0) }).first(where: { $0.kind == .pcb }) {
                    open(name == "Layer Stack" ? DocumentTab(stackupOf: pcb) : DocumentTab(rulesOf: pcb))
                }
                continue
            }
            let reference = project.references.first {
                $0.candidates.first.map { URL(filePath: $0).lastPathComponent.caseInsensitiveCompare(name) == .orderedSame } ?? false
            }
            if let tab = reference.flatMap({ DocumentTab(project: project.url, reference: $0) }) { open(tab) }
        }
    }
}
#endif
