import SwiftiumModel
import SwiftiumEditorPCB
import SwiftiumEditorWorkspace
import SwiftiumSession
import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditor

/// A PCB's Constraint Manager tab (Contraintes boards): By Object (the winning rule per Default, class, pair and net row, by
/// domain) and By Rule (Altium's rule lists by kind), from the saved rules only: no DRC, "—" where the board stores no value.
/// With the board's editor (owner decision 2026-10-27) a rule's dialog edits it and its row's menu duplicates, deletes and
/// moves it among its kind.
struct ConstraintManager: View {
    typealias Page = ConstraintsState.Page
    /// nil while loading.
    let state: Result<ConstraintsContent, Error>?
    @Binding var selection: ConstraintsState
    /// The board's constraints editor; nil: read-only.
    var editor: PcbConstraintsModel?
    private var query: String { selection.query }
    /// nil: `ConstraintFacts.defaultCollapsed` (a large board starts with its classes and pairs folded).
    @State private var collapsed: Set<String>?
    /// The rule whose dialog is open (a `PcbRules.Rule.ID`): it shows that rule as each version has it.
    @State private var inspectedRule: Inspected?
    private struct Inspected: Identifiable { let id: Int }
    @Environment(\.editorContext) private var context
    @AppStorage(EditorSettings.unitKey, store: EditorSettings.store) private var unit = LengthUnit.mil
    #if os(macOS)
    private let categoryRow: CGFloat = 26
    #else
    private let categoryRow: CGFloat = 34
    #endif

    var body: some View {
        switch state {
        case nil: ProgressView("Reading design rules…")
        case .failure(let error)?:
            ContentUnavailableView { Label("Constraints Unavailable", icon: DocumentTab.Kind.rules.symbol) } description: { Text(String(describing: error)) }
        case .success(let content)?:
            let facts = ConstraintFacts(content: content, unit: unit)
            // The page is the window toolbar's (`EditorShell.toolbar`); the filter and the focus chip are the bar above the page.
            VStack(spacing: 0) {
                InlineFilterBar(prompt: "Filter nets, classes, pairs", text: $selection.query, identifier: "constraints-search") {
                    if let focus = selection.focus {
                        Button("\(focus.rawValue) only", systemImage: "xmark.circle") { selection.focus = nil }
                            .help("Show every row").accessibilityLabel("\(focus.rawValue) only, show every row")
                    }
                }
                Divider()
                switch selection.page {
                case .byObject: byObject(facts)
                case .byRule: byRule(facts)
                }
            }
            .background(Inspector.field)
            .onChange(of: selection.rule, initial: true) { editor?.probedRule = selection.rule }
            .sheet(item: $inspectedRule) { inspected in
                if let entry = facts.entries[inspected.id] {
                    // A rule decoded without its record view (no `native` keys), or a read-only board, is inspected.
                    if let editor, !entry.rule.native.isEmpty {
                        RuleEditor(entry: entry, unit: unit, editor: editor, show: { objects, frame in
                            inspectedRule = nil
                            if let tab = context?.model.selectedTab { context?.model.showRuleMatches(objects, of: tab, framing: frame) }
                        }, mark: { markers, frame in
                            inspectedRule = nil
                            if let tab = context?.model.selectedTab { context?.model.showRuleViolations(markers, of: tab, framing: frame) }
                        }, finish: { if let tab = context?.model.selectedTab { context?.model.endRuleEditing(of: tab) } })
                    } else { RuleDialog(entry: entry, unit: unit) }
                }
                else { ContentUnavailableView("This rule no longer exists", systemImage: "trash").modalSizing(.form) }
            }
            .onAppear {
                // Back to rule from Show on board: the editor again, on the draft it left.
                guard let editor, editor.reopensRule, let id = editor.ruleDraft?.rule.id else { return }
                editor.reopensRule = false; inspectedRule = .init(id: id)
            }
            #if DEBUG
            .task(id: facts.entries.isEmpty) {
                // Screenshots: -constraintsPage "By Rule", -constraintsDomain <domain>, -select rule:<name> (`*`: the first by name)
                // or cell:<row>/<column>, once the rules have loaded.
                if let page = EditorSettings.store.string(forKey: "constraintsPage").flatMap(Page.init) { selection.page = page }
                if let name = EditorSettings.store.string(forKey: "constraintsDomain"),
                   let domain = PcbConstraintView.Domain.allCases.first(where: { ConstraintFacts.title($0) == name }) { selection.domain = domain }
                for target in DebugSelect.targets {
                    if target.kind == "rule", let entry = facts.entries.values.sorted(by: { $0.rule.name < $1.rule.name }).first(where: { target.name == "*" || $0.rule.name == target.name }) {
                        selection.rule = entry.id
                        // -editRule YES opens that rule's editor (-ruleMenu functions|matrix|netFinder for its states).
                        if EditorSettings.store.bool(forKey: "editRule") { inspectedRule = .init(id: entry.id) }
                    }
                    if target.kind == "cell", let ref = facts.debugCell(target.name, domain: selection.domain) { selection.cell = ref }
                }
            }
            #endif
        }
    }

    // MARK: By Object

    private func byObject(_ f: ConstraintFacts) -> some View {
        let columns = f.columns(selection.domain)
        // The selected cell's row stays shown (a jump from By Rule).
        let folded = query.isEmpty ? (collapsed ?? f.defaultCollapsed).subtracting(selection.cell.map { f.ancestors($0.row) } ?? []) : []
        let rows = f.visible(f.focused(f.view.rows(matching: query.trimmingCharacters(in: .whitespaces)), selection.focus), collapsed: folded)
        let minimum = 230 + columns.reduce(0) { $0 + $1.width }
        return GeometryReader { geometry in
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    HStack(spacing: 14) {
                        ConstraintsPillSegmented(title: "Domain", options: PcbConstraintView.Domain.allCases.map(ConstraintFacts.title),
                                                 selection: Binding { ConstraintFacts.title(selection.domain) } set: { title in
                            selection.domain = PcbConstraintView.Domain.allCases.first { ConstraintFacts.title($0) == title } ?? .physical
                        })
                        Spacer(minLength: 8)
                        legend
                    }
                    .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 10)
                    Section {
                        if rows.isEmpty {
                            Text(query.isEmpty ? "No rows" : "No net, class or pair matches “\(query)”").font(.system(size: 12)).foregroundStyle(Inspector.label)
                                .padding(16)
                        }
                        ForEach(rows, id: \.row.id) { item in objectRow(f, item, columns: columns, folded: folded) }
                    } header: {
                        HStack(spacing: 0) {
                            Text("Object").frame(width: 230, alignment: .leading).padding(.leading, 12)
                            ForEach(columns) { Text($0.title).lineLimit(1).padding(.horizontal, 12).frame(minWidth: $0.width, maxWidth: .infinity, alignment: .leading) }
                        }
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(Inspector.label)
                        .frame(height: 32).background(Palette.header)
                    }
                }
                .frame(width: max(geometry.size.width, minimum))
            }
        }
    }

    private var legend: some View {
        HStack(spacing: 14) {
            HStack(spacing: 6) { Text("0.20").foregroundStyle(Palette.inherited); Text("inherited") }
            HStack(spacing: 6) { Text("0.20").fontWeight(.semibold); Text("defined here") }
            HStack(spacing: 6) { Circle().fill(Inspector.accent).frame(width: 6, height: 6); Text("overrides inherited") }
            Text("lengths in \(unit.rawValue)").foregroundStyle(Inspector.label)
        }
        .font(.system(size: 12)).foregroundStyle(Inspector.header).lineLimit(1).fixedSize()
    }

    private func objectRow(_ f: ConstraintFacts, _ item: ConstraintFacts.VisibleRow, columns: [ConstraintFacts.Column], folded: Set<String>) -> some View {
        let row = item.row, label = f.label(row)
        let strong = row.kind == .default || row.kind == .netClass
        return HStack(spacing: 0) {
            HStack(spacing: 5) {
                if row.children.isEmpty {
                    Color.clear.frame(width: 12, height: 1)
                } else {
                    let open = !folded.contains(row.id)
                    Button {
                        var set = collapsed ?? f.defaultCollapsed
                        if open { set.insert(row.id) } else { set.remove(row.id) }
                        collapsed = set
                    } label: {
                        Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .bold)).foregroundStyle(Inspector.label)
                            .frame(width: 12, height: 16).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityLabel(open ? "Collapse \(label.title)" : "Expand \(label.title)")
                }
                Text(label.title).font(row.kind == .net ? .system(size: 12, design: .monospaced) : .system(size: 12, weight: strong ? .semibold : .regular))
                    .foregroundStyle(Inspector.text).lineLimit(1).truncationMode(.middle)
                if let count = label.count { Text(count).font(.system(size: 12)).foregroundStyle(Palette.inherited) }
                if !row.alsoIn.isEmpty {
                    Text("also in \(row.alsoIn.joined(separator: ", "))").font(.system(size: 11)).foregroundStyle(Inspector.label).lineLimit(1)
                }
            }
            .padding(.leading, 12 + CGFloat(item.depth) * 18).padding(.trailing, 6)
            .frame(width: 230, alignment: .leading)
            .accessibilityElement(children: .combine)
            ForEach(columns) { column in valueCell(f, row, column) }
        }
        .frame(minHeight: 32)
        .background(row.kind == .netClass ? Palette.classRow : .clear)
        .overlay(alignment: .bottom) { Rectangle().fill(Palette.rule).frame(height: 1) }
    }

    private func valueCell(_ f: ConstraintFacts, _ row: PcbConstraintView.Row, _ column: ConstraintFacts.Column) -> some View {
        let c = f.cell(row, column), ref = ConstraintsState.CellRef(row: row.id, column: column.id), selected = selection.cell == ref
        // A rule with no value for this column (a Width rule's profile cell) reads as no data.
        let own = c.text != ConstraintFacts.none && (c.source == .definedHere || c.source == .overrides)
        func font(_ bold: Bool) -> Font {
            column.sans ? .system(size: 12, weight: bold ? .semibold : .regular) : .system(size: 12, weight: bold ? .semibold : .regular, design: .monospaced)
        }
        let dot = Circle().fill(Inspector.accent).frame(width: 6, height: 6).accessibilityHidden(true)
        return HStack(spacing: 5) {
            if c.pieces.count > 1 {
                // Each value styled by its own source (an inherited maximum beside an own tolerance).
                ForEach(Array(c.pieces.enumerated()), id: \.offset) { i, piece in
                    let mine = piece.source == .definedHere || piece.source == .overrides
                    if i > 0 { Text("·").font(font(false)).foregroundStyle(Palette.inherited) }
                    Text(piece.text).font(font(mine)).foregroundStyle(mine ? Inspector.text : Palette.inherited).lineLimit(1)
                    if piece.source == .overrides { dot }
                }
            } else {
                Text(c.text).font(font(own)).foregroundStyle(own ? Inspector.text : Palette.inherited).lineLimit(1).minimumScaleFactor(0.85).truncationMode(.middle).layoutPriority(1)
                if let note = c.note { Text(note).font(.system(size: 12)).foregroundStyle(Inspector.label).lineLimit(1).fixedSize() }
                if own && c.source == .overrides { dot }
            }
            if let mixed = c.mixed {
                Text("\(mixed)").font(.system(size: 10, weight: .semibold).monospacedDigit()).foregroundStyle(.white)
                    .padding(.horizontal, 5).frame(minHeight: 15).background(Palette.mixed, in: Capsule()).fixedSize()
                    .help("Members of this class have \(mixed) different values; the most common one is shown")
                    .accessibilityLabel("\(mixed) different values among members")
            }
        }
        .padding(.horizontal, 12).frame(minWidth: column.width, maxWidth: .infinity, minHeight: 32, alignment: .leading)
        .background(c.mixed == nil ? .clear : Palette.mixed.opacity(0.12))
        .background {
            if selected {
                RoundedRectangle(cornerRadius: 4).fill(Inspector.accent.opacity(0.08))
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Inspector.accent, lineWidth: 2))
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { selection.select(cell: ref) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(f.label(row).title), \(column.name): \(c.text)\(c.note.map { ", " + $0 } ?? ""), \(f.level(c, row: row))")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { selection.select(cell: ref) }
        .accessibilityIdentifier("constraint-cell-\(row.id)-\(column.name)")
    }

    // MARK: By Rule

    private func byRule(_ f: ConstraintFacts) -> some View {
        let groups = f.categories()
        let all = groups.flatMap(\.items)
        let current = all.first { $0.id == selection.category }
            ?? selection.rule.flatMap { id in all.first { $0.kinds.contains(f.entries[id]?.rule.kind ?? "") } }
            ?? all.first { f.count($0) > 0 } ?? all[0]
        let text = query.trimmingCharacters(in: .whitespaces)
        let entries = f.entries(current).filter { e in
            text.isEmpty || [e.rule.name, e.rule.scope1, e.rule.scope2].contains { $0.localizedCaseInsensitiveContains(text) }
        }
        return HStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(groups, id: \.group) { group in
                        VStack(alignment: .leading, spacing: 0) {
                            Text(group.group).font(.system(size: 11, weight: .semibold)).foregroundStyle(Inspector.label).padding(.horizontal, 8).padding(.top, 2).padding(.bottom, 4)
                            ForEach(group.items) { item in categoryButton(item, count: f.count(item), on: item.id == current.id) }
                        }
                    }
                }
                .padding(.vertical, 12).padding(.horizontal, 10)
            }
            .frame(width: 236).background(Inspector.panel)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(current.group) › \(current.title)").font(.system(size: 15, weight: .semibold)).foregroundStyle(Inspector.text)
                            Text("\(entries.count) \(entries.count == 1 ? "rule" : "rules") · the first rule that applies wins")
                                .font(.system(size: 12)).foregroundStyle(Inspector.label)
                        }
                        Spacer(minLength: 8)
                        addRuleButton(current, first: f.entries(current).first)
                    }
                    ruleTable(f, current, entries)
                }
                .padding(.vertical, 14).padding(.horizontal, 16)
            }
        }
    }

    /// A new rule of the category's kind from Altium's default record (`PcbNewRule`; a menu of kinds when the category has
    /// several), selected with its editor open. A kind without a known default record copies the category's first rule.
    @ViewBuilder private func addRuleButton(_ category: ConstraintFacts.Category, first: PcbConstraintView.RuleEntry?) -> some View {
        let kinds = category.kinds.filter { PcbNewRule.defaults[$0] != nil }
        let label = Label("Add Rule", systemImage: "plus").font(.system(size: 12))
        if kinds.count > 1 {
            Menu {
                ForEach(kinds, id: \.self) { kind in Button(ConstraintFacts.kindTitle(kind)) { create(kind) } }
            } label: { label }
            .fixedSize()
            .disabled(editor == nil)
            .help("New rule of a kind, with default values")
            .accessibilityIdentifier("constraint-add-rule")
        } else if let kind = kinds.first {
            Button { create(kind) } label: { label }
                .disabled(editor == nil)
                .help("New \(ConstraintFacts.kindTitle(kind)) rule with default values")
                .accessibilityIdentifier("constraint-add-rule")
        } else {
            Button {
                guard let editor, let first else { return }
                Task {
                    guard let id = await editor.duplicate(first.rule) else { return }
                    selection.select(rule: id); inspectedRule = .init(id: id)
                }
            } label: { label }
            .disabled(editor == nil || first == nil || editor?.refuses("rule.duplicate", first!.rule) == true)
            .help(first.map { "New rule of this kind, starting from a copy of \($0.rule.name)" } ?? "This kind has no rule to copy")
            .accessibilityIdentifier("constraint-add-rule")
        }
    }

    private func create(_ kind: String) {
        guard let editor else { return }
        Task {
            guard let id = await editor.create(kind) else { return }
            selection.select(rule: id); inspectedRule = .init(id: id)
        }
    }

    private func categoryButton(_ item: ConstraintFacts.Category, count: Int, on: Bool) -> some View {
        Button { selection.category = item.id; selection.rule = nil } label: {
            HStack {
                Text(item.title).fontWeight(on ? .semibold : .regular).lineLimit(1)
                Spacer(minLength: 6)
                Text("\(count)").font(.system(size: 12)).monospacedDigit().foregroundStyle(on ? .white : Palette.inherited)
            }
            .font(.system(size: 13)).foregroundStyle(on ? .white : count == 0 ? Palette.inherited : Inspector.text)
            .padding(.horizontal, 8).frame(height: categoryRow)
            .background(on ? Inspector.accent : .clear, in: RoundedRectangle(cornerRadius: 7)).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(item.title), \(count) \(count == 1 ? "rule" : "rules")").accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityIdentifier("constraint-category-\(item.title)")
    }

    private func ruleTable(_ f: ConstraintFacts, _ category: ConstraintFacts.Category, _ entries: [PcbConstraintView.RuleEntry]) -> some View {
        VStack(spacing: 0) {
            ruleColumns(Text("Prio."), Text("Rule"), Text("Applies To"), Text(f.valuesTitle(category)), Text("Defined In"))
                .font(.system(size: 11, weight: .semibold)).foregroundStyle(Inspector.label).frame(height: 30).background(Palette.header)
            if entries.isEmpty {
                Text(f.count(category) == 0 ? "This board has no \(category.title) rules." : "No rule matches “\(query)”.").font(.system(size: 12))
                    .foregroundStyle(Inspector.label).frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }
            ForEach(entries) { entry in
                let on = selection.rule == entry.id
                let rule = entry.rule
                Button { inspect(entry) } label: {
                    ruleColumns(
                        Text(rule.priority.map(String.init) ?? ConstraintFacts.none).monospacedDigit(),
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 6) {
                                Text(rule.name.isEmpty ? "Unnamed" : rule.name).fontWeight(.semibold).lineLimit(1)
                                if !rule.enabled { Text("disabled").font(.system(size: 11)).foregroundStyle(on ? .white.opacity(0.85) : Inspector.label) }
                            }
                            if category.kinds.count > 1 { Text(ConstraintFacts.kindTitle(rule.kind)).font(.system(size: 11)).foregroundStyle(on ? .white.opacity(0.85) : Inspector.label) }
                        },
                        HStack(spacing: 4) {
                            ForEach(Array(f.chips(entry).enumerated()), id: \.offset) { i, chip in
                                if i > 0 { Text("↔").font(.system(size: 11)).foregroundStyle(on ? .white : Inspector.label) }
                                ScopeChip(chip: chip, onAccent: on).help(f.scopeText(rule))
                            }
                        },
                        Text(f.ruleText(rule)).font(.system(size: 12, design: .monospaced)).lineLimit(1),
                        Text(f.origin(entry)).foregroundStyle(on ? .white : Inspector.header).lineLimit(1)
                    )
                    .foregroundStyle(on ? .white : Inspector.text)
                    .opacity(rule.enabled || on ? 1 : 0.6)
                    .frame(minHeight: 36)
                    .background(on ? Inspector.accent : .clear, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(alignment: .bottom) { if !on { Rectangle().fill(Palette.rule).frame(height: 1) } }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction { inspect(entry) }
                .accessibilityIdentifier("constraint-rule-\(entry.id)")
                .contextMenu { if editor != nil { ruleMenu(entry) } }
            }
        }
        .font(.system(size: 12))
    }

    private func inspect(_ entry: PcbConstraintView.RuleEntry) {
        selection.select(rule: entry.id); inspectedRule = .init(id: entry.id)
    }

    /// The cluster's rule edits (`EditorCommand.ruleCommands`) on this row: it is selected first, so they act on it.
    @ViewBuilder private func ruleMenu(_ entry: PcbConstraintView.RuleEntry) -> some View {
        let moves = ["rule.up": -1, "rule.down": 1]
        ForEach(EditorCommand.ruleCommands.compactMap(EditorCommand.command), id: \.id) { command in
            Button(command.title, systemImage: command.icon ?? "circle", role: command.id == "rule.delete" ? .destructive : nil) {
                selection.select(rule: entry.id)
                command.run(context)
            }
            .disabled(moves[command.id].map { editor?.canMove(entry.rule, by: $0) != true } ?? false || editor?.refuses(command.id, entry.rule) == true)
        }
    }

    private func ruleColumns(_ priority: some View, _ name: some View, _ scope: some View, _ values: some View, _ origin: some View) -> some View {
        HStack(spacing: 0) {
            priority.frame(width: 44, alignment: .leading).padding(.leading, 10)
            name.frame(minWidth: 140, maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10)
            scope.frame(minWidth: 150, maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10)
            values.frame(minWidth: 150, maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10)
            origin.frame(minWidth: 130, maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10)
        }
    }
}

/// A rule's "Applies To" chip: pair red, net amber, class blue, all nets grey, any other scope outlined.
private struct ScopeChip: View {
    let chip: ConstraintFacts.Chip
    let onAccent: Bool
    var body: some View {
        let (fill, ink): (Color, Color) = switch chip.style {
        case .pair: (Inspector.dynamic(0xE0443A, 0xFF6961, 0.12, 0.2), Inspector.dynamic(0xA3172B, 0xFF8A80))
        case .net: (Inspector.dynamic(0xB45309, 0xFFB340, 0.12, 0.2), Inspector.dynamic(0x8A4B00, 0xFFB340))
        case .netClass: (Inspector.dynamic(0x2B6CD9, 0x3D8BFF, 0.12, 0.22), Inspector.dynamic(0x0A4FA8, 0x8AB8FF))
        case .all: (Inspector.track, Inspector.header)
        case .other: (.clear, Inspector.label)
        }
        Text(chip.text).font(.system(size: 12)).lineLimit(1)
            .foregroundStyle(onAccent ? .white : ink)
            .padding(.horizontal, 8).padding(.vertical, 2)
            .background(onAccent ? Color.white.opacity(chip.style == .other ? 0 : 0.22) : fill, in: Capsule())
            .overlay { if chip.style == .other { Capsule().strokeBorder(onAccent ? .white : Inspector.label, lineWidth: 1) } }
    }
}

/// The Contraintes boards' colours not among the Inspector tokens.
private enum Palette {
    static let inherited = Inspector.dynamic(0x86868B, 0x8E8E93)
    /// A class cell whose members differ (amber, as the outputs' stale state).
    static let mixed = Inspector.dynamic(0xC47800, 0xFF9F0A)
    static let missing = Inspector.dynamic(0xC7C7CC, 0x5A5A5E)
    static let header = Inspector.dynamic(0xF7F7F9, 0x2A2A2C)
    static let classRow = Inspector.dynamic(0xFBFBFC, 0xFFFFFF, 1, 0.03)
    static let rule = Inspector.dynamic(0xF0F0F3, 0xFFFFFF, 1, 0.06)
    static let overrideFill = Inspector.dynamic(0x0A64D8, 0x3D8BFF, 0.12, 0.22)
    static let overrideText = Inspector.dynamic(0x0A4FA8, 0x8AB8FF)
    static let query = Inspector.dynamic(0x5B1F9A, 0xC59BFF)
}
