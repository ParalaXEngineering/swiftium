import SwiftiumDerived
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession
import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditor

struct DesignProbeView: View {
    let model: BoardViewModel
    @State private var workspace: DesignProbeWorkspace
    @State private var text = ""
    @State private var elsewhere: [Elsewhere] = []
    @State private var find = ProbeFind()
    @State private var showingTextFind = false
    @FocusState private var searchFocused: Bool
    @AppStorage("designProbe.criteriaOnLeft", store: EditorSettings.store) private var criteriaOnLeft = false
    @Environment(\.dismiss) private var dismiss
    init(model: BoardViewModel, workspace: DesignProbeWorkspace) { self.model = model; _workspace = State(initialValue: workspace) }
    init(model: BoardViewModel, state: BoardViewModel.ProbeState, find: ProbeFind = ProbeFind()) {
        self.model = model; _workspace = State(initialValue: .init(state: state)); _find = State(initialValue: find); _text = State(initialValue: find.text)
    }
    init(model: BoardViewModel, dialog: FindSimilarDialog) { self.model = model; _workspace = State(initialValue: .init(dialog: dialog)) }
    var body: some View {
        ModalShell(icon: "sw.cross-probe", subtitle: workspace.showsCriteria ? "Find similar" : "Nets and components") { Text("Design Probe") } trailing: {
            if workspace.showsCriteria {
                Button(criteriaOnLeft ? "Criteria on Right" : "Criteria on Left", systemImage: "sidebar.leading") { criteriaOnLeft.toggle() }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).accessibilityIdentifier("design-probe-side")
            } else {
                Button("Find", systemImage: "magnifyingglass") { showingTextFind.toggle(); searchFocused = showingTextFind }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).accessibilityIdentifier("probe-find-toggle")
                    .popover(isPresented: $showingTextFind) {
                        VStack(alignment: .leading, spacing: 12) { Text("Find text").font(.headline); findControls; elsewhereResults }
                            .padding(16).frame(width: 300).presentationCompactAdaptation(.popover)
                    }
            }
        } content: {
            Group {
                if workspace.showsCriteria {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 0) {
                            if criteriaOnLeft { criteria.frame(width: Self.criteriaWidth); Divider() }
                            tiles.frame(minWidth: 420, maxWidth: .infinity)
                            if !criteriaOnLeft { Divider(); criteria.frame(width: Self.criteriaWidth) }
                        }
                        VStack(spacing: 0) { criteria.frame(maxHeight: 320); Divider(); tiles }
                    }
                } else { tiles }
            }
        } footer: {
            Spacer(minLength: 8)
            Button("Done") { dismiss() }.buttonStyle(ModalButtonStyle(prominent: true)).accessibilityIdentifier("probe-done")
        }
        .background {
            Group {
                Button("Find") { showFind() }.keyboardShortcut("f")
                Button("Clear or Close") { if text.isEmpty { dismiss() } else { text = "" } }.keyboardShortcut(.cancelAction)
            }.opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
        }
        .onChange(of: model.probeFindRequest) { showFind() }
        .task { await workspace.prepare(model) }
        .task(id: RefreshKey(criteria: workspace.key, compiles: compileIDs, prepared: workspace.prepared, revision: workspace.revision, tabs: workspace.dialog?.scope == .open ? model.tabs : [])) {
            if workspace.showsCriteria { await workspace.refresh(model) }
            else { await workspace.resolveOriginal(model) }
        }
        .task(id: SearchKey(criteria: workspace.key, text: text, matchCase: find.matchCase, wholeWord: find.wholeWord, compiles: compileIDs, probes: workspace.groups.map { $0.state.probe.key })) { await search() }
        .modalSizing(.wide)
    }
    private struct RefreshKey: Equatable { var criteria: DesignProbeWorkspace.CriteriaKey?; var compiles: [CompiledSnapshot.ID?]; var prepared: Bool; var revision: Int; var tabs: [DocumentTab] }
    private struct SearchKey: Equatable { var criteria: DesignProbeWorkspace.CriteriaKey?; var text: String; var matchCase: Bool; var wholeWord: Bool; var compiles: [CompiledSnapshot.ID?]; var probes: [String] }
    private struct Elsewhere: Identifiable {
        let state: BoardViewModel.ProbeState
        let value: ProbeSearch.Elsewhere
        var id: String { state.project.path + "|" + value.name + "|" + String(describing: value.instance) + "|" + String(describing: value.layer) }
    }
    private var compileIDs: [CompiledSnapshot.ID?] { model.projects.map { $0.snapshot?.id } }
    private func showFind() { if !workspace.showsCriteria { showingTextFind = true }; searchFocused = true }
    private var findControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Find text", text: $text).textFieldStyle(.roundedBorder).focused($searchFocused)
                .onSubmit { Task { await selectTextMatches() } }.accessibilityIdentifier("probe-find-field")
            HStack { Toggle("Match case", isOn: $find.matchCase); Toggle("Whole word", isOn: $find.wholeWord) }
                .toggleStyle(InspectorCheckboxStyle()).font(.caption)
            if !text.isEmpty, let tiles = find.tiles, tiles.values.allSatisfy(\.isEmpty), elsewhere.isEmpty { Text("No text matches").foregroundStyle(.secondary) }
            if let message = find.message { Text(message).font(.caption).foregroundStyle(.red) }
        }
    }
    @ViewBuilder private var elsewhereResults: some View {
        if !elsewhere.isEmpty {
            Text("Elsewhere").font(.headline)
            ForEach(elsewhere) { group in Text("\(group.value.name) · \(group.value.count) match\(group.value.count == 1 ? "" : "es")").font(.caption) }
            Text("Return selects all matches, including those elsewhere.").font(.caption).foregroundStyle(.secondary)
        }
    }
    private static let criteriaWidth: CGFloat = 360
    private var criteria: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Find Similar").font(.headline)
            if let selection = workspace.componentSelection {
                HStack(spacing: 6) {
                    Text(selection.mode == .same ? "Same part" : selection.mode == .different ? "Different part" : "Any part").font(.system(size: 12, weight: .medium))
                    Text(selection.references.joined(separator: ", ")).font(.caption).foregroundStyle(Inspector.label).lineLimit(2)
                    Spacer(minLength: 0)
                    MatchModeControl(name: "Part identity", mode: Binding { workspace.componentSelection?.mode ?? .any } set: { workspace.componentSelection?.mode = $0 })
                }.accessibilityIdentifier("probe-part-preset")
            }
            HStack(spacing: 8) {
                if let dialog = workspace.dialog {
                    Picker("Scope", selection: Bindable(dialog).projectedValue.scope) {
                        ForEach(dialog.scopes, id: \.self) { Text($0.rawValue).tag($0) }
                    }.labelsHidden().pickerStyle(.menu).fixedSize()
                } else { Text("Scope: Whole project").font(.caption).foregroundStyle(Inspector.label) }
                Button("Reset", systemImage: "arrow.counterclockwise") { workspace.reset(model) }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Reset")
                Button("Clear", systemImage: "xmark.circle") { workspace.clear() }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Clear")
                Spacer(minLength: 0)
                if workspace.filtered { Text("\(workspace.count) \(workspace.count == 1 ? "match" : "matches")").lineLimit(1).minimumScaleFactor(0.7).monospacedDigit().accessibilityIdentifier("find-similar-count") }
            }
            findControls
            if workspace.busy || !workspace.prepared { ProgressView("Finding matches…") }
            if let message = workspace.message { Text(message).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let dialog = workspace.dialog { SimilarCriteriaView(dialog: dialog, showsScope: false) }
                    elsewhereResults
                }
            }
        }.padding(16).background(Inspector.panel)
    }
    private var tiles: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                if workspace.groups.allSatisfy({ $0.state.probe.tiles.isEmpty }) {
                    ContentUnavailableView("No matches", systemImage: "magnifyingglass", description: Text("Change the criteria or reset the search."))
                }
                ForEach(workspace.groups) { group in
                    Text(model.projects.first { $0.url == group.state.project }?.name ?? group.state.project.lastPathComponent).font(.headline)
                    if !workspace.filtered || !group.state.probe.components.isEmpty { NetProbeView(model: model, state: group.state) }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 280), spacing: 14)], spacing: 14) {
                        ForEach(group.state.probe.tiles) { tile in
                            Button {
                                if workspace.filtered {
                                    if model.focusSimilar(tile, state: group.state, roots: group.roots) { dismiss() }
                                } else { model.focus(tile, of: group.state); dismiss() }
                            } label: {
                                ProbeTile(model: model, state: group.state, tile: tile, matches: text.isEmpty ? nil : find.tiles?[qualified(tile, group.state)], objectMatches: workspace.filtered && group.state.probe.components.isEmpty)
                                    .frame(minWidth: 0, maxWidth: .infinity)
                            }.frame(minWidth: 0, maxWidth: .infinity).buttonStyle(.plain).disabled(!workspace.canUseGroups).accessibilityIdentifier("probe-tile-" + group.state.project.path + "-" + tile.id)
                        }
                        if !group.state.probe.components.isEmpty {
                            ProbeDestinationCards(model: model, state: group.state, enabled: workspace.canUseGroups) { dismiss() }
                        }
                    }
                }
            }.padding()
        }
    }
    private func qualified(_ tile: NetProbe.Tile, _ state: BoardViewModel.ProbeState) -> String { state.project.path + "|" + tile.id }
    private func selectTextMatches() async {
        guard !text.isEmpty, workspace.canUseGroups else { return }
        let query = ProbeSearch.Query(text: text, matchCase: find.matchCase, wholeWord: find.wholeWord)
        let criteria = workspace.key, groups = workspace.groups
        var results: [(BoardViewModel.ProbeState, ProbeSearch.Result)] = []
        do {
            for group in groups {
                guard let result = try await model.probeMatches(query, of: group.state) else { throw ProbeSearch.Error.staleSnapshot }
                results.append((group.state, result))
            }
            guard !Task.isCancelled, query.text == text, query.matchCase == find.matchCase, query.wholeWord == find.wholeWord,
                  criteria == workspace.key, workspace.canUseGroups,
                  results.allSatisfy({ state, _ in model.projects.first { $0.url == state.project }?.snapshot?.id == state.compile }) else { return }
            for (state, result) in results {
                model.selectProbeMatches(Dictionary(uniqueKeysWithValues: result.tiles.map { ($0.id, $0.matches) }),
                    elsewhere: result.elsewhere.map { .init(name: $0.name, instance: $0.instance, matches: $0.matches) }, of: state, dismiss: false)
            }
            model.probe = nil; dismiss()
        } catch is CancellationError {
        } catch { find.message = "Find unavailable: \(error)" }
    }
    private func search() async {
        guard !text.isEmpty else { find.show(nil, tiles: [], key: nil); elsewhere = []; return }
        let query = ProbeSearch.Query(text: text, matchCase: find.matchCase, wholeWord: find.wholeWord), criteria = workspace.key
        find.message = nil
        do {
            try await Task.sleep(for: .milliseconds(80))
            var matches: [String: [ProbeSearch.Match]] = [:], others: [Elsewhere] = []
            for group in workspace.groups {
                if let result = try await model.probeMatches(query, of: group.state) {
                    for tile in result.tiles { matches[group.state.project.path + "|" + tile.id] = tile.matches }
                    others += result.elsewhere.map { .init(state: group.state, value: $0) }
                }
            }
            guard !Task.isCancelled, query.text == text, query.matchCase == find.matchCase, query.wholeWord == find.wholeWord, criteria == workspace.key else { return }
            find.showWorkspaceTiles(matches); elsewhere = others
        } catch is CancellationError {
        } catch ProbeSearch.Error.staleSnapshot {
        } catch { find.message = "Find unavailable: \(error)" }
    }

}
