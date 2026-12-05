import AltiumFormats
import CoreGraphics
import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorLibrary
@testable import SwiftiumEditorPCB
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing

/// A project of one board (`bytes`) with its Constraint Manager tab open and loaded.
@MainActor private func openConstraints(_ bytes: [UInt8]) async throws -> (model: BoardViewModel, folder: URL, pcb: DocumentTab, tab: DocumentTab, content: ConstraintsContent) {
    let (folder, _) = try pcbProject(bytes)
    let url = folder.appending(path: "P.PrjPcb")
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
    await model.openProject(url)
    let pcb = try #require(model.projects.first?.references.compactMap { DocumentTab(project: url, reference: $0) }.first { $0.kind == .pcb })
    let tab = DocumentTab(rulesOf: pcb)
    model.open(tab)
    let deadline = ContinuousClock.now + .seconds(60)
    while model.rules[tab].flatMap({ $0 }) == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    let content = try #require(model.rules[tab].flatMap { $0 }.flatMap { try? $0.get() }, "Constraints did not load: \(String(describing: model.rules[tab]))")
    return (model, folder, pcb, tab, content)
}

private func flat(_ rows: [PcbConstraintView.Row]) -> [PcbConstraintView.Row] { rows.flatMap { [$0] + flat($0.children) } }

@Observable @MainActor private final class ConstraintsTestSelection {
    let shell = ShellState()
    var state: ConstraintsState { get { shell.constraints } set { shell.constraints = newValue } }
    var page: StackupPage { get { shell.stackPage } set { shell.stackPage = newValue } }
    /// The shell's context for the cluster: this selection and Layer Stack page.
    func context(_ model: BoardViewModel) -> CommandContext { CommandContext(model: model, shell: shell) }
}

@MainActor @Suite struct BoardViewModelConstraintManagerTests {
    /// The cluster (Q13): a cell leads to its impedance profile on the Layer Stack, its winning rule in By Rule and its nets on
    /// the PCB; a rule to the cell it is scoped to. Nothing selected: no cluster.
    @Test(.isolatedSettings) func clusterJumpsFromCellsAndRules() async throws {
        let (model, folder, pcb, tab, content) = try await openConstraints(constraintFixtureBoard())
        defer { try? FileManager.default.removeItem(at: folder) }
        let selection = ConstraintsTestSelection(), context = selection.context(model)
        func ids() -> [String] { EditorCommand.cluster(context).map(\.id) }
        func command(_ id: String) throws -> EditorCommand { try #require(EditorCommand.cluster(context).first { $0.id == id }) }
        #expect(ids().isEmpty)
        let f = ConstraintFacts(view: content.view, unit: .mm), rows = flat(content.view.rows)
        let usb = try #require(rows.first { $0.name == "USB" }), power = try #require(rows.first { $0.name == "Power" })
        let profile = try #require(f.columns(.physical).first { $0.name == "Impedance Profile" })
        let width = try #require(f.columns(.physical).first { $0.name == "Width" })
        selection.state.cell = .init(row: usb.id, column: profile.id)
        #expect(ids() == ["constraint.profile", "constraint.pcb"])
        #expect(EditorCommand.cluster(context).map(\.label) == ["Open Profile", "Show on PCB"])
        try command("constraint.profile").run(context)
        #expect(model.selectedTab == DocumentTab(stackupOf: pcb) && selection.page == .impedances && model.stackupProfiles[pcb.path] == .index(0))
        model.open(tab)
        // A Width cell: its winning rule in By Rule, then that rule's own cell back in By Object.
        selection.state.cell = .init(row: power.id, column: width.id)
        let rule = try #require(f.cell(power, width).rule)
        // By Rule / By Object are not in the selection bar; the menu and palette still run them.
        #expect(ids() == ["constraint.pcb"])
        try #require(EditorCommand.command("constraint.byRule")).run(context)
        #expect(selection.state.page == .byRule && selection.state.rule == rule)
        // The board's editor adds the rule's own edits.
        #expect(ids() == ["constraint.pcb", "rule.duplicate", "rule.delete", "rule.up", "rule.down"])
        try #require(EditorCommand.command("constraint.byObject")).run(context)
        #expect(selection.state.page == .byObject && selection.state.cell == .init(row: power.id, column: width.id))
        try command("constraint.pcb").run(context)
        #expect(model.selectedTab == pcb && model.projects.first?.highlightedNets.isEmpty == false)
        #expect(await model.closeAll())
    }

    /// The tab's loader reads Q7c's view, the profiles and the class/pair counts of a generated PcbDoc; the navigator's saved
    /// nets hold the classes and pairs it counts.
    @Test(.isolatedSettings) func constraintTabLoadsAndNavigatorNetsHoldTheCounts() async throws {
        let (model, folder, pcb, tab, content) = try await openConstraints(constraintFixtureBoard())
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(tab.name == "Constraint Manager")
        #expect(content.classCount == 3 && content.pairCount == 1 && content.profiles == [["USB_90"]])
        #expect(content.view.otherScopes.map(\.rule.name) == ["W_U1"])
        await model.loadNavigatorNets(pcb)
        guard case .success(let data)? = model.navigatorBoardNets[pcb] else { Issue.record("Missing saved nets"); return }
        #expect(data.classes.netClasses.filter { !$0.builtIn }.count == 3 && data.classes.differentialPairs.count == 1)
        model.closeTab(tab)
        #expect(await model.closeAll())
    }

    @Test func navigatorNetsQualifyProjectsBoardsAndSavedMemberships() async throws {
        func board(_ name: String) -> [UInt8] {
            func le(_ n: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: n >> ($0 * 8)) } }
            func props(_ text: String) -> [UInt8] { le(text.utf8.count + 1) + Array(text.utf8) + [0] }
            let header: [UInt8] = [1, 0x0C, 0, 0, 0] + [UInt8](repeating: 0xFF, count: 8)
            let track = header + [0, 0, 1_000_000, 0, 100_000].flatMap(le)
            return TestCFB([("Board6/Data", props("|LAYER1NAME=Top")), ("Nets6/Data", props("|NAME=\(name)")),
                            ("Classes6/Data", props("|NAME=Shared|KIND=0|M0=\(name)")),
                            ("DifferentialPairs6/Data", props("|NAME=Pair|POSITIVENETNAME=\(name)|NEGATIVENETNAME=OTHER")),
                            ("Tracks6/Data", [4] + le(track.count) + track)]).bytes
        }
        let folders = try [pcbProject(board("A")).folder, pcbProject(board("B")).folder]
        defer { for folder in folders { try? FileManager.default.removeItem(at: folder) } }
        let secondBoard = folders[0].appending(path: "Second.PcbDoc")
        try Data(board("SECOND")).write(to: secondBoard)
        try Data("[Design]\n[Document1]\nDocumentPath=B.PcbDoc\n[Document2]\nDocumentPath=Second.PcbDoc\n".utf8).write(to: folders[0].appending(path: "P.PrjPcb"))
        let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folders[0].appending(path: "libraries.json")), store: DocumentStore())
        for folder in folders { await model.openProject(folder.appending(path: "P.PrjPcb")) }
        let tabs = model.projects.flatMap { project in project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.filter { $0.kind == .pcb } }
        try #require(tabs.count == 3)
        let keys = tabs.map { ShellPresentation.netNavigatorKey(project: $0.project, board: $0, parts: ["Net Classes", "Shared"]) }
        #expect(Set(keys).count == 3)
        for tab in tabs {
            await model.loadNavigatorNets(tab)
            guard case .success(let data)? = model.navigatorBoardNets[tab] else { Issue.record("Missing saved nets for \(tab)"); continue }
            let member = try #require(data.classes.netClasses.first { $0.name == "Shared" }?.members.first)
            #expect(data.classes.differentialPairs.first?.positiveNet == member)
            #expect(model.navigatorNetsMatch("Shared", in: try #require(model.projects.first { $0.url == tab.project })))
            let color = SceneColor(red: 1, green: 0, blue: 0)
            model.setColor(color, forNet: "COLOR", in: tab.project)
            model.highlight(nets: [member], onPCB: tab)
            #expect(model.selectedTab == tab)
            let viewer = try #require(model.pcbViewers[tab])
            await viewer.waitUntilLoaded()
            #expect(viewer.netStyle.rawPCBHighlight && viewer.netStyle.highlighted == [member])
            #expect(viewer.netStyle.compiledBoard == (tab.path == model.projects.first { $0.url == tab.project }?.session.mainPCB?.path))
            #expect(viewer.netStyle.colors.values.contains(color))
            #expect(viewer.controls.highlightNet && viewer.controls.highlight != nil)
            // A later explicit project selection replaces the board-specific highlight.
            model.highlight(net: "UNRELATED", in: tab.project)
            #expect(viewer.netStyle.highlighted == ["UNRELATED"])
            viewer.controls.onClearHighlight?()
            #expect(viewer.netStyle.highlighted.isEmpty && viewer.controls.netDim == nil)
        }
        // A free PCB keeps the same saved memberships without a schematic compile.
        let free = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folders[1].appending(path: "free-libraries.json")), store: DocumentStore())
        await free.openDocument(secondBoard)
        let standalone = try #require(free.selectedTab)
        await free.loadNavigatorNets(standalone)
        guard case .success(let data)? = free.navigatorBoardNets[standalone] else { Issue.record("Missing standalone nets"); return }
        #expect(data.classes.netClasses.first { $0.name == "Shared" }?.members == ["SECOND"])
        free.highlight(nets: ["SECOND"], onPCB: standalone)
        let viewer = try #require(free.pcbViewers[standalone]); await viewer.waitUntilLoaded()
        #expect(viewer.controls.highlightNet)
        #expect(await free.closeAll())
        #expect(await model.closeAll())
        #expect(model.navigatorBoardNets.isEmpty)
    }
}
