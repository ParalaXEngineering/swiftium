import SwiftiumSession
import SwiftiumEditorWorkspace
import SwiftUI
import SwiftiumEditor

/// Project-level variant table: placed parts per sheet copy by Base and each variant, from the published compiled project.
/// Cards and edits use the shared project session.
struct VariantEditor: View {
    let project: BoardViewModel.OpenProject
    var model: BoardViewModel? = nil
    let selectVariant: (String?) -> Void
    @Binding var state: VariantViewState
    #if os(macOS)
    @FocusState private var focusedCard: Int?
    #endif

    var body: some View {
        VStack(spacing: 0) {
            if let matrix = project.variantMatrix {
                VStack(spacing: 0) {
                    if let failure = project.compileFailure { CompileFailureNotice(failure: failure); Divider() }
                    summary(matrix)
                    Divider()
                    controls(matrix)
                    Divider()
                    table(matrix)
                    Divider()
                    limitations(matrix)
                }
                #if DEBUG
                .task {
                    // Screenshots: -variantsDiff YES and -select part:<designator>.
                    guard !state.initialized else { return }
                    state.initialized = true
                    state.differencesOnly = EditorSettings.store.bool(forKey: "variantsDiff")
                    if let target = DebugSelect.target, target.kind == "part" {
                        state.selection = matrix.components.first { $0.designator == target.name }?.id
                    }
                }
                #endif
            } else if let issue = project.schematicIssue ?? project.compileFailure.map({ "Compile failed: \($0)" }) {
                ContentUnavailableView { Label("Variants Unavailable", icon: DocumentTab.Kind.variants.symbol) } description: { Text(issue) }
            } else {
                ProgressView("Loading schematic parts…")
            }
        }
        .alert(state.nameAction ?? "Variant", isPresented: Binding(get: { state.nameAction != nil }, set: { if !$0 { state.nameAction = nil } })) {
            TextField("Variant name", text: $state.variantName)
            Button("Cancel", role: .cancel) { state.nameAction = nil }
            Button("Apply") {
                let action = state.nameAction, name = state.variantName; state.nameAction = nil
                guard let model else { return }
                let edit: VariantEdit
                if action == "Rename Variant", let selected = project.selectedVariant { edit = .rename(selected, to: name) }
                else if action == "Duplicate Variant", let selected = project.selectedVariant { edit = .duplicate(selected, as: name) }
                else { edit = .create(name) }
                Task { if await model.editVariant(edit, project: project.url) { model.selectVariant(name, of: project.url) } }
            }
        }
        .task { await model?.refreshVariantHistory(project.url) }
    }

    /// Per-column counts, computed from the matched rows.
    private func summary(_ matrix: VariantMatrix) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 10) {
                    card(nil, index: 0, lines: ["\(matrix.components.count) fitted · 0 not fitted", "As drawn"], issues: [])
                    ForEach(matrix.variants.indices, id: \.self) { i in
                        let v = matrix.variants[i], alternates = matrix.components.count { $0.fitting.indices.contains(i) && $0.fitting[i] == .alternate }
                        card(v.name, index: i + 1, lines: ["\(v.fitted) fitted · \(v.notFitted) not fitted",
                                             "\(v.variations) variations · \(v.unmatched) unmatched NF IDs"]
                             + (alternates > 0 ? ["\(alternates) alternate parts"] : [])
                             + (v.parameterVariations > 0 ? ["\(v.parameterVariations) parameter variations"] : []),
                             issues: v.issues)
                    }
                }
                .padding(.horizontal).padding(.vertical, 10)
                #if os(macOS)
                .onMoveCommand { direction in
                    let names: [String?] = [nil] + matrix.variants.map(\.name)
                    let current = focusedCard ?? names.firstIndex(of: project.selectedVariant) ?? 0
                    let next: Int
                    switch direction {
                    case .left: next = current - 1
                    case .right: next = current + 1
                    default: return
                    }
                    guard names.indices.contains(next) else { return }
                    selectVariant(names[next])
                    focusedCard = next
                    proxy.scrollTo(next)
                }
                #endif
            }
        }
    }

    private func card(_ name: String?, index: Int, lines: [String], issues: [String]) -> some View {
        let selected = project.selectedVariant == name
        return Button {
            selectVariant(name)
            #if os(macOS)
            focusedCard = index
            #endif
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(name ?? "Base design").font(.headline)
                    Spacer(minLength: 8)
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor).opacity(selected ? 1 : 0)
                        .accessibilityHidden(true)
                }
                ForEach(lines, id: \.self) { Text($0).font(.footnote).foregroundStyle(.secondary) }
                if !issues.isEmpty {
                    Label("\(issues.count) issue\(issues.count == 1 ? "" : "s")", systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.orange)
                        .help(issues.joined(separator: "\n"))
                }
            }
            .monospacedDigit()
            .padding(10)
            .frame(minWidth: 200, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            .background(selected ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 2))
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("variant-card-\(index)")
        .accessibilityValue(selected ? "Selected" : "Not selected")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .id(index)
        #if os(macOS)
        .focusable()
        .focused($focusedCard, equals: index)
        #endif
    }

    private func controls(_ matrix: VariantMatrix) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                HStack(spacing: 4) {
                    Image(systemName: "line.3.horizontal.decrease").foregroundStyle(.secondary)
                    TextField("Filter designator or comment", text: $state.filter).textFieldStyle(.roundedBorder)
                }
                .frame(maxWidth: 280)
                Toggle("Show only differences", isOn: $state.differencesOnly).fixedSize()
                Spacer(minLength: 0)
                Text("\(state.rows(matrix).count) of \(matrix.components.count) part\(matrix.components.count == 1 ? "" : "s")").font(.footnote).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .padding(.horizontal).padding(.vertical, 8)
    }

    private func table(_ matrix: VariantMatrix) -> some View {
        ScrollViewReader { proxy in
            Table(state.rows(matrix), selection: $state.selection, sortOrder: $state.order) {
                TableColumn("Designator", value: \.designator).width(min: 60, ideal: 80)
                TableColumn("Comment", value: \.comment).width(min: 80, ideal: 150)
                TableColumn("Footprint", value: \.footprint).width(min: 80, ideal: 120)
                TableColumn("Sheet", value: \.sheet).width(min: 100, ideal: 220)
                TableColumn("Base") { _ in cell(.fitted, variant: nil) }.width(min: 80, ideal: 100)
                TableColumnForEach(matrix.variants.indices, id: \.self) { v in
                    TableColumn("\(matrix.variants[v].name) (\(matrix.variants[v].notFitted) NF)", value: \.[fittingText: v], comparator: .localizedStandard) { row in
                        variantCell(row, v, variant: matrix.variants[v].name)
                            .contextMenu {
                                if let model { VariantPartActions(model: model, project: project.url, variant: matrix.variants[v].name, component: row) }
                            }
                    }.width(min: 90, ideal: 160)
                }
            }
            .font(.callout)
            .scrollPosition(id: $state.scrollAnchor)
            .onChange(of: state.selection) { _, selection in if let selection { state.scrollAnchor = selection } }
            .task(id: state.reveal) {
                guard let id = state.reveal else { return }
                // The Table lays its rows out after the tab opens. A cancelled task (newer request, view gone) does nothing.
                do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                if state.rows(matrix).contains(where: { $0.id == id }) { proxy.scrollTo(id, anchor: .center) }
                if state.reveal == id { state.reveal = nil }
            }
            .onChange(of: project.snapshot?.id) { _, _ in
                if let anchor = state.selection ?? state.scrollAnchor {
                    state.scrollAnchor = anchor
                    proxy.scrollTo(anchor)
                }
            }
        }
    }

    /// The Table can still hold rows of the previous matrix for one update after a variant is added or deleted: no cell then.
    @ViewBuilder private func variantCell(_ row: VariantMatrix.Component, _ v: Int, variant: String) -> some View {
        if row.fitting.indices.contains(v) {
            let alternates: [String?] = row.alternates ?? [], variations: [[String: String]] = row.parameterVariations ?? []
            cell(row.fitting[v], variant: variant, alternate: alternates.indices.contains(v) ? alternates[v] : nil,
                 parameters: variations.indices.contains(v) ? variations[v] : [:])
        }
    }

    /// A part's fitting in one variant; an alternate part names what is fitted instead, and the parameters the variant
    /// varies are counted (listed in the help tag and the selection bar).
    private func cell(_ fitting: VariantMatrix.Fitting, variant: String?, alternate: String? = nil, parameters: [String: String] = [:]) -> some View {
        let (symbol, color): (String, Color) = switch fitting {
        case .fitted: ("checkmark.circle", .secondary)
        case .notFitted: ("sw.not-fitted", .red)
        case .alternate: ("arrow.triangle.2.circlepath", .green)
        case .unknown: ("questionmark.circle", .orange)
        }
        let text = fitting.label + (alternate.map { " · \($0)" } ?? "") + (parameters.isEmpty ? "" : " · \(parameters.count) parameter\(parameters.count == 1 ? "" : "s")")
        return Label(text, icon: symbol).foregroundStyle(parameters.isEmpty || fitting != .fitted ? color : .blue).lineLimit(1)
            .help(parameters.sorted { $0.key < $1.key }.map { "\($0.key) = \($0.value)" }.joined(separator: "\n"))
            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
            .background(project.selectedVariant == variant ? Color.accentColor.opacity(0.12) : .clear)
            .accessibilityIdentifier("variant-column-" + (variant ?? "base"))
            .accessibilityValue(project.selectedVariant == variant ? "Selected variant" : "")
    }

    private func limitations(_ matrix: VariantMatrix) -> some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 3) {
                Text("Not Fitted (Kind=1) and alternate part (Kind=2) identities are decoded, hierarchical (multi-channel) ones included.")
                Text("Parameter variations apply by physical designator. An alternate part with another footprint is not on the PCB.")
                Text("One row per placed part per sheet copy (channel), with its physical designator. Graphical components (title blocks) are omitted.")
                ForEach(matrix.variants.flatMap(\.issues), id: \.self) { Text($0).foregroundStyle(.orange) }
            }
            .font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        } label: {
            Label("Limitations", icon: "sw.info").font(.footnote)
        }
        .padding(.horizontal).padding(.vertical, 6)
    }
}

/// Shown over a table built from the last good compile when a later compile failed: its values are stale.
struct CompileFailureNotice: View {
    let failure: String
    var body: some View {
        Label("Compile failed: \(failure). Showing the last good compile (stale).", systemImage: "exclamationmark.triangle")
            .font(.callout).foregroundStyle(.orange).lineLimit(2).help(failure)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.vertical, 6)
    }
}
