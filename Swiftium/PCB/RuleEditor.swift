import Foundation
import SwiftiumEditorPCB
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditorWorkspace
import SwiftiumEditor

/// The rule editor modal (owner's board "Rule Editor", PE-R): header (name, kind path, priority, Enabled), the first and second
/// object query panes (second for binary kinds), the constraint fields from `PcbRuleSchema` with the illustration, and a footer.
/// Every edit stays in the draft; OK applies them as one "Edit Rule" transaction, Cancel drops them, and a refusal keeps the
/// modal open with the writer's reason. Show leaves the draft on the board's editor for Back to rule.
struct RuleEditor: View {
    let entry: PcbConstraintView.RuleEntry
    let unit: LengthUnit
    let editor: PcbConstraintsModel
    /// Show on board: the sheet closes and the board's PCB tab shows these objects, framing the bounds when given.
    let show: (Set<ObjectRef>, SceneBounds?) -> Void
    /// Show on Board: the sheet closes and the PCB tab marks these violations, framing the bounds when given.
    let mark: ([ViolationMarker], SceneBounds?) -> Void
    /// OK applied or Cancel: the board's Show highlight is cleared with the draft.
    var finish: (() -> Void)?
    @State private var draft: RuleDraft
    @State private var names = RuleQueryNames()
    @State private var finder: OpenFinder?
    @State private var activePane = 0
    /// Bumped when Return in a query asks the open finder (either pane's) to insert.
    @State private var finderInsert = 0
    /// Panes with a chip edit open: OK waits until it is applied or cancelled (an unapplied edit is not in the draft).
    @State private var chipEdits: Set<Int> = []
    @State private var matrixMode = false
    @State private var failure: String?
    @State private var committing = false
    @State private var check = RuleCheckState.idle
    /// Pours that need a repour, read with each Test (`PcbRepour`).
    @State private var repour: [String] = []
    /// OK or Test pressed: the panes show their diagnostics even while a token is typed.
    @State private var revealed = false
    @State private var checking: Task<Void, Never>?
    /// Screenshots: `-ruleTest YES|board|show` as the editor opened (Test, Show on Board, Show of the first pane).
    private var debugTest: String?
    /// Screenshots: `-ruleType '<text>'` types into the first pane as the editor opens.
    private var typing: String?
    /// The navigating hooks (board, show) run once per launch, not again on Back to rule.
    private static var debugNavigated = false
    /// Screenshots: `-ruleMenu` as the editor opened (the finders cannot read the test's settings while drawing).
    private var preset: String?
    @Environment(\.dismiss) private var dismiss
    private struct OpenFinder: Equatable { var pane: Int, kind: RuleQueryFinder }

    init(entry: PcbConstraintView.RuleEntry, unit: LengthUnit, editor: PcbConstraintsModel, show: @escaping (Set<ObjectRef>, SceneBounds?) -> Void, mark: @escaping ([ViolationMarker], SceneBounds?) -> Void, finish: (() -> Void)? = nil) {
        self.entry = entry; self.unit = unit; self.editor = editor; self.show = show; self.mark = mark; self.finish = finish
        // Back to rule: the draft left by Show, when it is this rule's.
        let kept = editor.ruleDraft.flatMap { $0.rule.id == entry.id ? $0 : nil }
        _draft = State(initialValue: kept ?? RuleDraft(entry.rule))
        #if DEBUG
        // Screenshots: -ruleMenu functions|netFinder opens that finder on the last pane, matrix the clearance matrix.
        let binary = PcbRuleSchema.kind(entry.rule.kind)?.arity == .binary
        preset = EditorSettings.store.string(forKey: "ruleMenu")
        debugTest = EditorSettings.store.string(forKey: "ruleTest")
        typing = EditorSettings.store.string(forKey: "ruleType")
        switch preset {
        case "functions": _finder = State(initialValue: .init(pane: binary ? 1 : 0, kind: .function))
        case "netFinder": _finder = State(initialValue: .init(pane: binary ? 1 : 0, kind: .net))
        case "matrix": _matrixMode = State(initialValue: true)
        default: break
        }
        #endif
    }

    private var kind: PcbRuleSchema.Kind? { PcbRuleSchema.kind(entry.rule.kind) }
    private var binary: Bool { kind?.arity == .binary }
    private var rangeErrors: [String] { kind.map(draft.rangeErrors) ?? [] }

    var body: some View {
        Sized(view: self).modalSizing(ModalLayout(minSize: CGSize(width: 720, height: 560), maxWidth: 1260))
    }
    /// Reads the width `modalSizing` granted (it is nil in the struct that applies it).
    private struct Sized: View {
        let view: RuleEditor
        @Environment(\.modalWidth) private var width
        var body: some View { view.columns(width: width ?? 1260) }
    }
    private func columns(width: CGFloat) -> some View {
        ModalShell(icon: "sw.design-rule", subtitle: path) {
            TextField("Rule name", text: $draft.name).textFieldStyle(.plain).font(.system(size: 17, weight: .semibold)).autocorrectionDisabled()
                .frame(maxWidth: 360).accessibilityIdentifier("rule-name")
        } trailing: { headerControls } content: {
            if width < 980 {
                ScrollView { VStack(spacing: 0) { queries; Divider(); fields } }
            } else {
                HStack(spacing: 0) {
                    ScrollView { queries }.zIndex(1)
                    Divider()
                    ScrollView { fields }.frame(width: 420).background(RuleEditorStyle.aside)
                }
            }
        } footer: { footer }
        .interactiveDismissDisabled(!draft.edits.isEmpty)
        .task {
            guard let board = editor.board else { return }
            names = await Task.detached(priority: .userInitiated) { RuleQueryNames(board) }.value
            #if DEBUG
            switch debugTest?.lowercased() {
            case "yes": test()
            case "board" where !Self.debugNavigated: Self.debugNavigated = true; showOnBoard()
            case "show" where !Self.debugNavigated:
                Self.debugNavigated = true
                if let match = await editor.matches(draft.scope1) { show(match: match, pane: binary ? "First object" : "Objects") }
            default: break
            }
            #endif
        }
        .onDisappear { checking?.cancel() }
        .accessibilityIdentifier("rule-editor")
    }

    // MARK: Header

    /// The header's trailing controls: priority and Enabled.
    @ViewBuilder private var headerControls: some View {
        if let priority = draft.priority {
            let count = max(editor.count(entry.rule.kind), priority)
            HStack(spacing: 8) {
                Text("Priority").font(.system(size: 12)).foregroundStyle(Inspector.header)
                HStack(spacing: 0) {
                    Button("−") { draft.priority = priority - 1 }.frame(width: 28).disabled(priority <= 1).accessibilityLabel("Raise priority")
                    Text("\(priority) / \(count)").font(.system(size: 13, weight: .semibold, design: .monospaced)).frame(minWidth: 50)
                    Button("+") { draft.priority = priority + 1 }.frame(width: 28).disabled(priority >= count).accessibilityLabel("Lower priority")
                }
                .buttonStyle(.borderless).frame(height: 28).padding(.horizontal, 4)
                .background(Inspector.field, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Inspector.fieldBorder, lineWidth: 0.5))
                .accessibilityIdentifier("rule-priority")
            }
        }
        Toggle(isOn: $draft.enabled) { Text("Enabled").font(.system(size: 12)).foregroundStyle(Inspector.header) }
            .toggleStyle(.switch).fixedSize().accessibilityIdentifier("rule-enabled")
    }

    private var path: String {
        let kindTitle = kind?.title ?? ConstraintFacts.kindTitle(entry.rule.kind)
        return "\(entry.rule.category.rawValue) › \(kindTitle)" + (entry.definedIn.isEmpty ? "" : " · defined in \(entry.definedIn)")
    }

    // MARK: Queries

    private var queries: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let failure = failure ?? (rangeErrors.isEmpty ? nil : rangeErrors.joined(separator: " ")) {
                Label(failure, systemImage: "exclamationmark.triangle.fill").font(.system(size: 12)).foregroundStyle(.red)
                    .textSelection(.enabled).accessibilityIdentifier("rule-error")
            }
            pane(0, "A", binary ? "First object" : "Objects", text: $draft.scope1)
            if binary {
                HStack(spacing: 10) {
                    Rectangle().fill(Inspector.separator).frame(height: 1)
                    Text("applies between A and B").font(.system(size: 12)).foregroundStyle(Inspector.label).fixedSize()
                    Button("⇅ Swap") { (draft.scope1, draft.scope2) = (draft.scope2, draft.scope1) }
                        .font(.system(size: 12)).buttonStyle(.plain).padding(.horizontal, 10).frame(height: 24)
                        .background(Inspector.track, in: Capsule()).accessibilityIdentifier("rule-swap")
                    Rectangle().fill(Inspector.separator).frame(height: 1)
                }
                pane(1, "B", "Second object", text: $draft.scope2)
            }
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "lightbulb").foregroundStyle(RuleEditorStyle.hintText)
                Text("Tokens stay text: you can type **InNet(** and autocompletion offers nets; the token forms by itself.")
            }
            .font(.system(size: 12)).foregroundStyle(RuleEditorStyle.hintText)
            .padding(.horizontal, 12).padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading)
            .background(RuleEditorStyle.hint, in: RoundedRectangle(cornerRadius: 12))
            // An open finder hangs below its pane as an overlay, which adds nothing to the scroll content: what of it falls past
            // the content's end (the Insert buttons first) is drawn but takes no click or touch. This room keeps it inside.
            // ponytail: a fixed height over the tallest panel (Function menu with details); measure the panel if it grows.
            if finder != nil { Color.clear.frame(height: 420).accessibilityHidden(true) }
        }
        .padding(.horizontal, 20).padding(.vertical, 18)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .contentShape(Rectangle())
        .onTapGesture { finder = nil }
    }

    private func pane(_ index: Int, _ badge: String, _ title: String, text: Binding<String>) -> some View {
        RuleQueryPane(badge: badge, title: title, text: text, names: names, evaluate: { await editor.matches($0) },
                      show: { show(match: $0, pane: title) },
                      finder: Binding { finder?.pane == index ? finder?.kind : nil } set: { finder = $0.map { .init(pane: index, kind: $0) } },
                      active: activePane == index, activate: { activePane = index }, preset: preset, typing: index == 0 ? typing : nil, reveal: revealed,
                      // Return in a query with the term entry complete: OK, as its button allows, never with a finder open
                      // (on either pane: Return is then that finder's Insert).
                      submit: { if finder == nil && chipEdits.isEmpty && !committing && rangeErrors.isEmpty { Task { await commit() } } },
                      finderOpen: finder != nil, insertInFinder: { finderInsert += 1 }, insertRequest: finderInsert,
                      chipEditing: { if $0 { chipEdits.insert(index) } else { chipEdits.remove(index) } })
            .zIndex(finder?.pane == index ? 1 : 0)
    }

    private func show(match: PcbQueryMatch, pane: String) {
        editor.ruleDraft = draft
        editor.shownRule = .init(rule: draft.name.isEmpty ? ConstraintFacts.kindTitle(entry.rule.kind) : draft.name, pane: pane)
        show(match.objects, nil)
    }

    // MARK: Fields

    private var fields: some View {
        VStack(alignment: .leading, spacing: 14) {
            illustration
            RuleFieldsPane(draft: $draft, kind: kind, unit: unit, matrixMode: $matrixMode, copper: editor.board?.copperLayers)
            RuleCheckBlock(state: check, stale: check.stale(draft, version: editor.shownVersion), repour: repour) { checking?.cancel(); check = .idle }
        }
        .padding(.horizontal, 20).padding(.vertical, 18)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private var illustration: some View {
        if let filled = ConstraintIllustration.filled(draft.illustrated(), unit: unit) {
            ConstraintIllustrationView(filled: filled)
                .padding(10).frame(maxWidth: .infinity).frame(height: matrixMode ? 170 : 270)
                .background(RuleEditorStyle.illustration, in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Inspector.fieldBorder, lineWidth: 0.5))
                .overlay(alignment: .topLeading) {
                    if binary {
                        HStack(spacing: 6) {
                            ForEach([("A", RuleEditorStyle.a), ("B", RuleEditorStyle.b)], id: \.0) { badge, color in
                                Text(badge).font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                                    .frame(width: 18, height: 18).background(color, in: RoundedRectangle(cornerRadius: 5))
                            }
                        }.padding(12)
                    }
                }
                .help(filled.caption)
                .accessibilityIdentifier("rule-illustration")
        }
    }

    // MARK: Footer

    @ViewBuilder private var footer: some View {
        ModalKeyHint("⌘1…7", "Insert"); ModalKeyHint("⌥⇥", "Switch editor"); ModalKeyHint("⌘T", "Test")
        Spacer(minLength: 8)
        let checkable = RuleDraft.checkedKinds.contains(entry.rule.kind)
        Group {
            Button("Test") { test() }.keyboardShortcut("t", modifiers: .command).accessibilityIdentifier("rule-test")
                .help(checkable ? "Check this rule as edited and list the results here (Swiftium's own check)" : "Checking this rule kind comes later")
            Button("Show on Board") { showOnBoard() }.accessibilityIdentifier("rule-test-board")
                .help(checkable ? "Run the same check and mark this rule's violations on the PCB tab (worst 500); nothing on the board changes" : "Checking this rule kind comes later")
        }
        .buttonStyle(ModalButtonStyle(prominent: false)).disabled(!checkable || check == .running)
        Button("Cancel") { editor.ruleDraft = nil; finish?(); dismiss() }
            .buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction).accessibilityIdentifier("rule-cancel")
        Button("OK ⏎") { Task { await commit() } }
            // While a finder is open, Return is its Insert (two Return shortcuts leave the key to chance).
            .buttonStyle(ModalButtonStyle(prominent: true)).keyboardShortcut(finder == nil ? .defaultAction : nil)
            // An open finder holds picks not yet inserted: OK waits until it is closed or its Insert runs.
            .disabled(committing || !rangeErrors.isEmpty || finder != nil || !chipEdits.isEmpty || unparsed != nil).accessibilityIdentifier("rule-ok")
        Button("") { activePane = binary ? 1 - activePane : 0 }.keyboardShortcut(.tab, modifiers: .option).hidden().frame(width: 0)
    }

    /// Test: the draft checked on the board; a new run cancels the last, and a quick re-run is debounced.
    private func test(then done: ((PcbRuleCheck.Result, RuleDraft) -> Void)? = nil) {
        revealed = true
        checking?.cancel()
        let tested = draft
        check = .running
        checking = Task {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let checked = await editor.check(tested)
            let names = await editor.repour()
            guard !Task.isCancelled else { return }
            repour = names
            check = checked.map { .done($0.result, tested: tested, version: $0.version) } ?? .idle
            if let checked { done?(checked.result, tested) }
        }
    }

    /// Show on Board: the check, then a marker on each violation on the PCB tab (the board unchanged), the first violation framed.
    /// With none, or when the draft or board changed while it ran, the modal stays with the results block (marked stale).
    private func showOnBoard() {
        test { result, tested in
            guard !result.violations.isEmpty, check.stale(draft, version: editor.shownVersion) == nil else { return }
            editor.ruleDraft = tested
            // ponytail: pills on the worst 100 only, rings on all 500 (text is the costly part of each zoom-step rebuild).
            // AcuteAngle measures degrees, not ticks.
            let angles = result.kind.caseInsensitiveCompare("AcuteAngle") == .orderedSame
            let markers = result.violations.enumerated().map { i, v in
                ViolationMarker(v, label: i >= 100 || v.key.polygon != nil ? nil : angles ? "\(PropertyFormat.number(v.measured, digits: 2))° / \(PropertyFormat.number(v.required, digits: 2))°"
                    : "\(PropertyFormat.number(v.measured / unit.ticks, digits: unit == .mm ? 4 : 2)) / \(PropertyFormat.length(measured: v.required, unit))")
            }
            let n = result.violationCount, count = "\(n.formatted()) violation\(n == 1 ? "" : "s")"
            let pane = switch result.status { case .checked: count; case .partial: count + " (partial)"; case .notChecked: "not checked" }
            let capped = n > markers.count ? " · worst \(markers.count) marked" : ""
            editor.shownRule = .init(rule: tested.name.isEmpty ? ConstraintFacts.kindTitle(entry.rule.kind) : tested.name, pane: pane + capped)
            mark(markers, result.violations.first?.bounds)
        }
    }

    /// An edited query that does not parse (an error chip, a broken draft) and its pane: OK waits; an unedited one is kept as the
    /// file has it.
    private var unparsed: (text: String, pane: String)? {
        let scopes = [(draft.scope1, entry.rule.scope1, binary ? "first object" : "objects")] + (binary ? [(draft.scope2, entry.rule.scope2, "second object")] : [])
        return scopes.first { $0.0 != $0.1 && PcbQuery.parse($0.0).root == nil }.map { ($0.0, $0.2) }
    }

    private func commit() async {
        revealed = true
        if let (text, pane) = unparsed {
            failure = "The \(pane)'s query does not parse: \(PcbQuery.parse(text).diagnostics.first?.message ?? "syntax error")."
            return
        }
        committing = true
        defer { committing = false }
        if await editor.commit(draft) { finish?(); dismiss() } else { failure = editor.error ?? "The rule could not be edited." }
    }
}

/// The constraint fields of a rule kind from `PcbRuleSchema`, in dialog order: a control per field type for editable
/// saved values (lengths in the editor's unit), read-only saved text otherwise, range-group order, the clearance matrix, and
/// the comment. Fields the record does not store (or the spec does not map to a key) are listed, not invented.
struct RuleFieldsPane: View {
    @Binding var draft: RuleDraft
    let kind: PcbRuleSchema.Kind?
    let unit: LengthUnit
    @Binding var matrixMode: Bool
    /// The board's copper stack: per-layer values of other layers stay saved but are not shown (nil shows every saved key).
    var copper: [PcbLayer]?
    @State private var problem: String?

    private var facts: RuleDialogFacts { .init(rule: draft.rule, unit: unit) }
    private var hasMatrix: Bool { kind?.fields.contains { $0.control == .matrix } == true && draft.matrix != nil }
    private static let scalarKeys: Set = ["GAP", "GENERICCLEARANCE"]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if hasMatrix {
                ConstraintsPillSegmented(title: "Clearance", options: ["Single value", "By object type"],
                                         selection: Binding { matrixMode ? "By object type" : "Single value" } set: { matrixMode = $0 == "By object type" })
                    .accessibilityIdentifier("rule-matrix-mode")
                if matrixMode { RuleMatrixView(draft: $draft, unit: unit) }
            }
            if let kind {
                let values = kind.values(draft.rule).filter { $0.field.control != .matrix && !(matrixMode && $0.field.keys.contains(where: Self.scalarKeys.contains)) }
                // Saved per-layer values of the board's copper layers only, in stack order (`PcbRuleSchema.shown`).
                let rows = values.compactMap { row in
                    let shown = copper.map { PcbRuleSchema.shown(row.saved, copper: $0) } ?? row.saved
                    return shown.isEmpty ? nil : (row.field, row.saved, shown)
                }
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in field(row.0, row.1, shown: row.2) }
                // Documented fields with a storage key this record does not have (presentation-only rows have no key).
                let missing = values.filter { $0.saved.isEmpty && !$0.field.keys.isEmpty }.map(\.field)
                if !missing.isEmpty {
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(Array(missing.enumerated()), id: \.offset) { _, field in
                                row(label: field.label, help: field.note) { Text("—").font(.system(size: 12.5)).foregroundStyle(Inspector.label) }.opacity(0.6)
                            }
                            Text("Swiftium edits saved values only; it does not add keys.").font(.system(size: 11)).foregroundStyle(Inspector.label)
                        }.padding(.top, 6)
                    } label: {
                        Text("Fields not in this rule (\(missing.count))").font(.system(size: 12)).foregroundStyle(Inspector.label)
                    }
                    .tint(Inspector.label).accessibilityIdentifier("rule-missing-fields")
                }
            } else {
                Text("Swiftium has no documented fields for this rule kind; its saved values are shown as written.").font(.system(size: 11)).foregroundStyle(Inspector.label)
                ForEach(facts.primary, id: \.field.key) { primary in row(label: primary.label) { readOnly(facts.shown(primary.field)) } }
            }
            if let problem { Text(problem).font(.system(size: 11)).foregroundStyle(.red) }
            row(label: "Comment") {
                TextField("Comment", text: $draft.comment, prompt: Text("—"), axis: .vertical).textFieldStyle(.plain).font(.system(size: 12.5))
                    .padding(.horizontal, 8).frame(minHeight: 28).background(Inspector.field, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Inspector.fieldBorder, lineWidth: 0.5))
                    .accessibilityIdentifier("rule-comment")
            }
        }
    }

    private func row<Content: View>(label: String, help: String = "", @ViewBuilder _ content: () -> Content) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Text(label).font(.system(size: 12.5)).foregroundStyle(Inspector.label).frame(width: 128, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
        .help(help)
    }

    private func readOnly(_ text: String) -> some View {
        Text(text.isEmpty ? "(empty)" : text).font(.system(size: 12.5, design: .monospaced)).foregroundStyle(Inspector.header)
            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    }

    /// A field: editable when the schema says so and its saved keys agree; otherwise its saved text (`shown`: the board's layers).
    @ViewBuilder private func field(_ field: PcbRuleSchema.Field, _ saved: [PcbRules.NativeField], shown: [PcbRules.NativeField]) -> some View {
        let first = draft.value(saved[0])
        let agree = saved.allSatisfy { RuleDraft.number($0) == RuleDraft.number(saved[0]) && ($0.type == .length || $0.type == .rawLength || $0.value == saved[0].value) }
        let note = [field.range == "—" || field.range == "Not documented" ? nil : field.range, field.note.isEmpty ? nil : field.note].compactMap { $0 }.joined(separator: " · ")
        if field.control == .perLayer || !field.editable || !agree {
            row(label: field.label, help: field.editable && !agree ? "The saved values disagree, so Swiftium keeps them as written." : note) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(shown, id: \.key) { f in readOnly(saved.count > 1 ? "\(f.key) \(facts.shown(f))" : facts.shown(f)) }
                }
            }
            .accessibilityIdentifier("rule-field-\(saved[0].key)")
        } else {
            row(label: field.label, help: note) { control(field, first) }.accessibilityIdentifier("rule-field-\(saved[0].key)")
        }
    }

    @ViewBuilder private func control(_ field: PcbRuleSchema.Field, _ value: PcbRules.NativeField) -> some View {
        let saved = draft.rule.native.first { $0.key == value.key } ?? value
        switch field.control {
        case .bool:
            Toggle(field.label, isOn: Binding { value.value.trimmingCharacters(in: .whitespaces).uppercased() == "TRUE" } set: { draft.set(saved, $0 ? "TRUE" : "FALSE") })
                .labelsHidden().toggleStyle(.switch)
        case .choice:
            let current = value.value.trimmingCharacters(in: .whitespaces)
            if let chosen = field.choices.first(where: { $0.value.caseInsensitiveCompare(current) == .orderedSame }) {
                let pick = Binding { chosen.label } set: { label in if let c = field.choices.first(where: { $0.label == label }) { draft.set(saved, c.value) } }
                if field.choices.count <= 3 && field.choices.allSatisfy({ $0.label.count <= 12 }) {
                    ConstraintsPillSegmented(title: field.label, options: field.choices.map(\.label), selection: pick)
                } else {
                    // A field-sized menu (the board's Layers button), not the system picker's larger label.
                    Menu {
                        ForEach(field.choices, id: \.label) { choice in
                            Button { pick.wrappedValue = choice.label } label: {
                                if choice.label == chosen.label { Label(choice.label, systemImage: "checkmark") } else { Text(choice.label) }
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text(chosen.label).font(.system(size: 12.5)).lineLimit(1)
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(Inspector.label)
                        }
                        .foregroundStyle(Inspector.text)
                        .padding(.horizontal, 10).frame(height: 28)
                        .background(Inspector.field, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Inspector.fieldBorder, lineWidth: 0.5))
                        .contentShape(Rectangle())
                    }
                    .menuStyle(.button).buttonStyle(.plain).fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("\(field.label), \(chosen.label)")
                }
            } else {
                readOnly(current).help("A saved spelling Swiftium does not write; kept as written.")
            }
        case .length:
            HStack(spacing: 6) {
                ConstraintField(label: field.label, value: Self.number(facts.shown(value)), font: .system(size: 13, weight: .semibold, design: .monospaced)) { typed in
                    guard let native = facts.native(typed, for: saved) else { problem = "\(field.label) needs a length, such as 10 mil or 0.25 mm."; return false }
                    if !field.signed, native.hasPrefix("-") { problem = "\(field.label) cannot be negative."; return false }
                    problem = nil; draft.set(saved, native); return true
                }
                .frame(width: 96)
                Text(unit.rawValue).font(.system(size: 12.5)).foregroundStyle(Inspector.label)
            }
        case .number, .percent, .angle:
            HStack(spacing: 6) {
                ConstraintField(label: field.label, value: value.value.trimmingCharacters(in: .whitespaces), font: .system(size: 13, weight: .semibold, design: .monospaced)) { typed in
                    let integer = saved.type == .integer
                    guard let native = integer ? Int(typed.trimmingCharacters(in: .whitespaces)).map(String.init) : PcbConstraintsModel.decimal(typed) else {
                        problem = "\(field.label) needs \(integer ? "a whole number" : "a number")."; return false
                    }
                    problem = nil; draft.set(saved, native); return true
                }
                .frame(width: 96)
                if field.control != .number { Text(field.control == .percent ? "%" : "°").foregroundStyle(Inspector.label) }
            }
        default:
            ConstraintField(label: field.label, value: value.value, numeric: false) { typed in draft.set(saved, typed); return true }
        }
    }

    /// `0.254 mm` as `0.254` (the unit is beside the field).
    static func number(_ shown: String) -> String {
        for suffix in [" mm", " mil"] where shown.hasSuffix(suffix) { return String(shown.dropLast(suffix.count)) }
        return shown
    }
}

/// The clearance matrix by object type: a lower-triangular grid of every documented object word, each saved cell
/// editable (a pair the rule does not save shows the inherited general value, read-only: adding cells is refused, DF-32), the selected cell's field and Apply to all.
struct RuleMatrixView: View {
    @Binding var draft: RuleDraft
    let unit: LengthUnit
    @State private var selected: String?
    @State private var fill = ""

    private static let short = ["SMDPad": "SMD", "THPad": "TH", "Poly": "Poly", "OutlineEdge": "Outline", "CutoutEdge": "Cutout",
                                "CavityEdge": "Cavity", "SplitBarrior": "Split", "SplitContinuation": "Split+"]
    private static let long = ["SMDPad": "SMD pad", "THPad": "TH pad", "Poly": "Polygon", "OutlineEdge": "Outline edge",
                               "CutoutEdge": "Cutout edge", "CavityEdge": "Cavity edge", "SplitBarrior": "Split barrier", "SplitContinuation": "Split continuation"]

    private var cells: [PcbClearanceMatrix.Cell] { draft.matrix?.editableCells ?? [] }
    private var words: [String] { draft.matrix?.words(kind: draft.rule.kind) ?? [] }
    /// The rule's general value (GENERICCLEARANCE, else GAP) that a cell the file does not save inherits; nil when unreadable.
    private var general: Int64? { draft.generalTicks }
    private func cell(_ a: String, _ b: String) -> PcbClearanceMatrix.Cell? { draft.matrix?.cell(a, b) }
    private func shown(_ ticks: Int64) -> String { RuleFieldsPane.number(PropertyFormat.length(ticks, unit)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if draft.matrix == nil {
                Text("This rule saves no per-type overrides.").font(.system(size: 11)).foregroundStyle(Inspector.label)
            } else {
                grid
                Text("Dimmed cells are not saved in the file and inherit the rule's general value. Swiftium edits saved cells only: adding a cell is not yet confirmed to be read back by other tools.")
                    .font(.system(size: 11)).foregroundStyle(Inspector.label).fixedSize(horizontal: false, vertical: true)
                if let key = selected, let cell = cells.first(where: { RuleDraft.key($0) == key }) {
                    HStack(spacing: 10) {
                        Text("\(Self.long[cell.first] ?? cell.first) ↔ \(Self.long[cell.second] ?? cell.second)").font(.system(size: 12.5)).foregroundStyle(Inspector.label)
                            .frame(width: 128, alignment: .leading)
                        ConstraintField(label: "Cell", value: shown(draft.ticks(cell)), font: .system(size: 13, weight: .semibold, design: .monospaced)) { typed in
                            guard let ticks = PropertyFormat.parseLength(typed, unit), ticks >= 0 else { return false }
                            draft.set(cell, ticks: ticks); return true
                        }.frame(width: 96)
                        Text(unit.rawValue).font(.system(size: 12.5)).foregroundStyle(Inspector.label)
                    }
                    .accessibilityIdentifier("rule-matrix-cell")
                }
                HStack(spacing: 10) {
                    Text("Apply to all").font(.system(size: 12.5)).foregroundStyle(Inspector.label).frame(width: 128, alignment: .leading)
                    TextField("Value", text: $fill, prompt: Text("—")).textFieldStyle(.plain).font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .numericKeyboard().padding(.horizontal, 6).frame(width: 96, height: Inspector.control)
                        .background(Inspector.field, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Inspector.fieldBorder, lineWidth: 0.5))
                    Text(unit.rawValue).font(.system(size: 12.5)).foregroundStyle(Inspector.label)
                    Button("Fill") {
                        guard let ticks = PropertyFormat.parseLength(fill, unit), ticks >= 0 else { return }
                        for cell in cells { draft.set(cell, ticks: ticks) }
                    }
                    .buttonStyle(.bordered).controlSize(.small).disabled(PropertyFormat.parseLength(fill, unit) == nil)
                }
            }
        }
        .onAppear { if selected == nil { selected = cells.first { $0.first != $0.second }.map(RuleDraft.key) } }
        .accessibilityIdentifier("rule-matrix")
    }

    private var grid: some View {
        let words = words
        return ScrollView(.horizontal, showsIndicators: true) { Grid(horizontalSpacing: 3, verticalSpacing: 3) {
            GridRow {
                Color.clear.frame(width: 84, height: 1)
                ForEach(words, id: \.self) { Text(Self.short[$0] ?? $0).font(.system(size: 10.5, weight: .medium)).foregroundStyle(Inspector.label).lineLimit(1) }
            }
            ForEach(Array(words.enumerated()), id: \.offset) { i, row in
                GridRow {
                    Text(Self.long[row] ?? row).font(.system(size: 12)).lineLimit(1).frame(width: 84, alignment: .leading)
                    ForEach(0..<words.count, id: \.self) { j in
                        if j <= i { button(row, words[j]) } else { Color.clear.frame(height: 26) }
                    }
                }
            }
        }.padding(.bottom, 6) }
    }

    @ViewBuilder private func button(_ a: String, _ b: String) -> some View {
        if let cell = cell(a, b), draft.matrix?.hasOpaqueEntry(a, b) != true {
            let key = RuleDraft.key(cell), on = selected == key, ticks = draft.ticks(cell), edited = ticks != cell.ticks
            Button { selected = key } label: {
                Text(shown(ticks)).font(.system(size: 10, weight: on || edited ? .bold : .regular, design: .monospaced)).lineLimit(1).minimumScaleFactor(0.6)
                    .foregroundStyle(on ? Color.white : edited ? Inspector.accent : Inspector.text)
                    .frame(maxWidth: .infinity).frame(height: 26)
                    .background(on ? Inspector.accent : Inspector.field, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Inspector.fieldBorder, lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(Self.long[a] ?? a) to \(Self.long[b] ?? b), \(shown(ticks)) \(unit.rawValue)")
        } else {
            let opaque = draft.matrix?.hasOpaqueEntry(a, b) == true
            if opaque {
                Text("?").font(.system(size: 10, design: .monospaced)).foregroundStyle(Inspector.label).frame(maxWidth: .infinity).frame(height: 26)
                    .background(Inspector.track, in: RoundedRectangle(cornerRadius: 6))
                    .help("The file saves a value for this pair in a spelling Swiftium does not rewrite; kept as written, not editable.")
                    .accessibilityLabel("\(Self.long[a] ?? a) to \(Self.long[b] ?? b), saved in an unreadable spelling, read-only")
            } else {
            let inherited = general.map(shown) ?? "="
            Text(inherited).font(.system(size: 10, design: .monospaced)).lineLimit(1).minimumScaleFactor(0.6).foregroundStyle(Inspector.label).frame(maxWidth: .infinity).frame(height: 26)
                .background(Inspector.track, in: RoundedRectangle(cornerRadius: 6))
                .help("Not saved in the file: inherits the rule's general value. Swiftium does not add matrix cells (not yet supported).")
                .accessibilityLabel("\(Self.long[a] ?? a) to \(Self.long[b] ?? b), not saved, inherits \(general.map(shown) ?? "the general value")")
            }
        }
    }
}

extension RuleEditorStyle {
    static let aside = Inspector.dynamic(0xFFFFFF, 0xFFFFFF, 0.5, 0.03)
}

/// Show on board's bar over the PCB tab: which rule pane is shown, Back to rule (the editor again, its draft intact) and Clear.
struct RuleShowBar: View {
    let shown: PcbConstraintsModel.ShownRule
    /// Violation markers on the board (Show on Board); 0 for a pane or via highlight.
    var marked = 0
    let back: () -> Void
    let clear: () -> Void
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "scope").foregroundStyle(Inspector.accent)
            if marked > 0 {
                Text("Rule **\(shown.rule)**").lineLimit(1)
                Text(shown.pane).font(.system(size: 11, weight: .semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 8).padding(.vertical, 2).background(Color(red: 0.843, green: 0.149, blue: 0.239), in: Capsule())
                    .accessibilityIdentifier("rule-violation-count")
            } else {
                Text("\(shown.stack ? "Vias" : "Rule") **\(shown.rule)** · \(shown.pane)").lineLimit(1)
            }
            Button(shown.stack ? "Back to stack" : "Back to rule", action: back).buttonStyle(.borderedProminent).controlSize(.small).accessibilityIdentifier("rule-back")
            Button("Clear", action: clear).buttonStyle(.bordered).controlSize(.small).accessibilityIdentifier("rule-clear")
        }
        .font(.system(size: 12)).foregroundStyle(Inspector.text)
        .padding(.leading, 14).padding(.trailing, 8).padding(.vertical, 6)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Inspector.fieldBorder, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
        .padding(.top, 10)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("rule-show-bar")
    }
}
