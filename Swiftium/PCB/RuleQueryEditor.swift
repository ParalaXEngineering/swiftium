import Foundation
#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif
import SwiftiumEditorPCB
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftUI

/// One "Where the object matches" pane (the owner's Rule Editor board): live match count and Show, a toolbar of finders and
/// operators, a token box (the badged terms as chips, then the draft being typed) and the whole query read-only below. The
/// query text is the source of truth; the badge boundary is view state over it (`RuleQueryText.committing`).
struct RuleQueryPane: View {
    let badge: String
    let title: String
    @Binding var text: String
    let names: RuleQueryNames
    /// The board's answer for a text (nil without an editor).
    let evaluate: (String) async -> PcbQueryMatch?
    let show: (PcbQueryMatch) -> Void
    /// The open finder of this pane (the editor keeps one open at a time).
    @Binding var finder: RuleQueryFinder?
    /// Whether this pane takes the ⌘1…7 shortcuts.
    var active: Bool
    var activate: () -> Void = {}
    /// Screenshots (`-ruleMenu`, read by the editor): the open finder's preset state.
    var preset: String?
    /// Screenshots (`-ruleType`): text typed into the pane as it opens, its completion list shown at the end.
    var typing: String?
    /// OK or Test pressed: diagnostics show even while typing.
    var reveal = false
    /// Return with no completion list and no term left to end: the editor's OK.
    var submit: () -> Void = {}
    /// A finder is open on any pane of the editor (this pane's `finder` sees only its own): Return is that finder's Insert.
    var finderOpen = false
    var insertInFinder: () -> Void = {}
    /// Bumped by the editor when Return asks the open finder to insert; the panel of this pane's finder acts on it.
    var insertRequest = 0
    /// A chip edit is open (true) or closed: the editor's OK waits for it to be applied or cancelled.
    var chipEditing: (Bool) -> Void = { _ in }
    /// The draft field's selection (indices into the draft).
    @State private var selection: TextSelection?
    @State private var selectedTerm: Int?
    /// A chip edited in place (click on the selected chip, or Return on it): its index, the term it showed and the edit.
    private struct ChipEdit: Equatable { var index: Int; var original: String; var text: String; var problem: String? }
    @State private var chipEdit: ChipEdit?
    /// Keyboard focus on a chip (Delete, arrows, Return) or on the in-place edit; the draft has `focused`.
    private enum ChipFocus: Hashable { case chip(Int), edit }
    @FocusState private var chipFocus: ChipFocus?
    /// The draft was typed in since it took the focus: blur then ends its term (length suffixes rewritten).
    @State private var draftEdited = false
    /// Where the badges end, for the text it was set on; another text (loaded, changed elsewhere) badges what is complete.
    @State private var badged: (text: String, end: Int)?
    /// The last caret in the text while the draft had focus, with the text it is in (finders take the focus and still insert
    /// there).
    @State private var insertion: (text: String, caret: Int)?
    /// A caret the draft field is to take once it shows `draft`; dropped when the user types or places the caret.
    private struct CaretRequest: Equatable { var id: Int; var draft: String; var offset: Int }
    @State private var caretRequest: CaretRequest?
    @State private var caretMoves = 0
    /// The selection the request last set, to tell it from the user's.
    @State private var placed: TextSelection?
    /// The board's answer and the text it is for; a stale one (the text changed since) shows nothing and cannot be shown.
    @State private var evaluated: (text: String, match: PcbQueryMatch)?
    private var match: PcbQueryMatch? { evaluated.flatMap { $0.text == text ? $0.match : nil } }
    @State private var refusal: String?
    @FocusState private var focused: Bool
    /// The completion list: its highlighted row, Ctrl-Space's full list at an empty caret, and the text Esc closed it on.
    @State private var highlighted = 0
    /// Bumped when the board's names change (they load after the pane shows): a list worked out for older names is dropped.
    @State private var namesVersion = 0
    @State private var invoked = false
    @State private var dismissed: String?
    @State private var typed = false
    /// The text has rested ~1 s.
    @State private var idle = false
    /// Parse-derived state, once per text version (the body reads it many times per keystroke).
    @State private var memo = RuleQueryMemo()
    /// The completion list worked out off the main actor and the text and caret it is for: shown until the next one arrives;
    /// keys and clicks act on the list of the current text and caret (`currentSuggestions`), never on a stale one.
    @State private var listed: (key: ListKey, list: RuleQueryText.Suggestions?)?
    /// The board's check of each tag's term alone, by term text: an incomplete or invalid tag turns red as it forms.
    /// ponytail: kept for the editor's lifetime; a board edited meanwhile in another window keeps the earlier verdicts.
    @State private var checked: [String: PcbQueryMatch.Status] = [:]

    /// The draft word under the pointer and its help, shown after a short delay (the tooltip of a chip, for typed text).
    @State private var hoverWord: (range: Range<Int>, help: String, anchor: CGPoint)?
    @State private var hoverShown = false
    @State private var hoverTask: Task<Void, Never>?
    @State private var draftWidth: CGFloat = 0

    private struct ListKey: Equatable { var text: String, caret: Int, invoked: Bool, names: Int }

    private var boundary: Int {
        if let badged, badged.text == text { return min(badged.end, text.utf16.count) }
        return memo.committing(text)
    }
    private var draftText: String { RuleQueryText.draft(text, committed: boundary) }
    private var chips: [RuleQueryText.Chip] { memo.badges(text, committed: boundary) }
    /// The diagnostic is the token being typed: hidden (neutral "Typing…") until the caret leaves it, focus goes, the text rests
    /// ~1 s (not for the `-ruleType` capture), or OK or Test reveals it.
    private var hidesDiagnostic: Bool {
        guard !reveal, focused || typed, typed || !idle else { return false }
        return RuleQueryText.typing(memo.query(text).diagnostics.first, caret: typed ? text.utf16.count : caret, listShowing: suggestions != nil)
    }
    /// The caret in the text (the draft's caret after the badges).
    private var caret: Int? {
        let draft = draftText
        guard let selection, case .selection(let range) = selection.indices, range.upperBound <= draft.endIndex else { return nil }
        return boundary + range.upperBound.utf16Offset(in: draft)
    }
    /// Where a helper inserts: the draft's caret, kept while a finder holds the focus.
    private var helperCaret: Int? { RuleQueryText.insertionCaret(insertion, in: text) }
    private var term: Range<Int>? { selectedTerm.flatMap { chips.indices.contains($0) ? chips[$0].range : nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            if !hidesDiagnostic, let note = match.flatMap({ RuleQueryText.summary($0).note }) {
                Text(note).font(.system(size: 11)).foregroundStyle(Inspector.label).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("rule-count-note-\(badge)")
            }
            VStack(spacing: 0) {
                toolbar
                tokenBox.zIndex(1)  // the draft-word hover draws over the details, list and query line below
                if let i = selectedTerm, chips.indices.contains(i) { tagDetails(chips[i]) }
                if let list = suggestions { suggestionList(list).padding(.horizontal, 12).padding(.bottom, 8) }
                queryLine
            }
            .background(Inspector.field, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Inspector.fieldBorder, lineWidth: 0.5))
            .overlay(alignment: .topLeading) {
                if let finder {
                    Group {
                        if finder == .function { RuleFunctionMenu(names: names, preset: preset, refusal: refusal, insertRequest: insertRequest, insert: insert) }
                        else { RuleFinderPanel(finder: finder, names: names, preset: preset, refusal: refusal, insertRequest: insertRequest, insert: insert) }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8).offset(y: 40)
                }
            }
        }
        .zIndex(finder == nil ? 0 : 1)
        .task(id: text) {
            // Debounced: the answer of the latest text only (an older one is dropped by the task's cancellation).
            try? await Task.sleep(for: .milliseconds(250))
            let asked = text
            guard !Task.isCancelled, let result = await evaluate(asked), !Task.isCancelled else { return }
            evaluated = (asked, result)
        }
        .onChange(of: text) {
            if selectedTerm.map({ $0 >= chips.count }) ?? false { selectedTerm = nil }
            if chipEdit.map({ $0.index >= chips.count }) ?? false { chipEdit = nil }
            highlighted = 0; invoked = false
        }
        .task {
            if let typing { text = typing; typed = true }
            // Screenshots: `-ruleMenu tag` selects the first tag (its details).
            if preset == "tag" { selectedTerm = 0 }
        }
        .onChange(of: names) { namesVersion += 1 }
        .onChange(of: chipEdit == nil) { chipEditing(chipEdit != nil) }
        .task(id: listKey) {
            // The list off the main actor (names can be thousands); a newer key cancels this one, whose answer is dropped.
            guard let key = listKey else { listed = nil; return }
            let names = names
            let list = await Task.detached(priority: .userInitiated) { RuleQueryText.suggestions(key.text, caret: key.caret, names: names, invoked: key.invoked) }.value
            if !Task.isCancelled { listed = (key, list) }
        }
        .task(id: chips.map(\.source)) {
            // Each tag's term checked alone once it forms (not the draft): an incomplete or invalid one turns red.
            for source in Set(chips.map(\.source)) where checked[source] == nil {
                guard let result = await evaluate(source), !Task.isCancelled else { return }
                checked[source] = result.status
            }
        }
        .task(id: text) {
            idle = false
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { idle = true }
        }
        .task(id: caretRequest?.id) {
            // The caret is set once the field shows the edited text (set together with the text, the field's text replacement
            // resets it), then again after a focus change settles (a Mac field selects all as it becomes first responder),
            // unless the user typed or placed the caret meanwhile.
            guard let request = caretRequest else { return }
            place(request)
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled, caretRequest == request else { return }
            if focused { place(request) }
            caretRequest = nil
        }
        // A container: its identifier would otherwise replace every child's (rule-query-text-A, rule-finder-insert, …).
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("rule-pane-\(badge)")
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(badge).font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
                .frame(width: 20, height: 20).background(badge == "A" ? RuleEditorStyle.a : RuleEditorStyle.b, in: RoundedRectangle(cornerRadius: 6))
            Text(title).font(.system(size: 13, weight: .semibold))
            Spacer(minLength: 8)
            if hidesDiagnostic {
                Text("Typing…").font(.system(size: 12)).foregroundStyle(Inspector.label).accessibilityIdentifier("rule-count-\(badge)")
            } else if let match {
                let summary = RuleQueryText.summary(match)
                HStack(spacing: 6) {
                    Circle().fill(summary.ok == true ? Color.green : summary.ok == false ? Color.red : Color.orange).frame(width: 7, height: 7)
                    Text(summary.text).lineLimit(1)
                }
                .font(.system(size: 12)).foregroundStyle(summary.ok == false ? Color.red : Inspector.label)
                .help(summary.note ?? "")
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("rule-count-\(badge)")
            } else {
                Text("…").font(.system(size: 12)).foregroundStyle(Inspector.label).accessibilityLabel("Counting")
            }
            Button("Show") { if let match { show(match) } }
                .font(.system(size: 12)).buttonStyle(.borderless)
                .disabled(match?.objects.isEmpty ?? true)
                .help("Show these objects on the board, the rest dimmed")
                .accessibilityIdentifier("rule-show-\(badge)")
        }
    }

    private var toolbar: some View {
        HStack(spacing: 1) {
            ForEach(RuleQueryFinder.allCases) { kind in
                if kind == .object { divider }
                Button { activate(); finder = finder == kind ? nil : kind } label: {
                    HStack(spacing: 4) {
                        SwiftiumIcon(kind.icon).frame(width: 14, height: 14).foregroundStyle(Inspector.accent)
                        Text(kind.title)
                        Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(Inspector.label)
                    }
                    .font(.system(size: 12)).padding(.horizontal, 6).frame(height: 28)
                    .background(finder == kind ? Inspector.tint : .clear, in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .modifier(Shortcut(key: active ? KeyEquivalent(Character(String(kind.rawValue))) : nil))
                .accessibilityIdentifier("rule-finder-\(badge)-\(kind.title)")
            }
            divider
            ForEach([("AND", "and"), ("OR", "or"), ("NOT", "not"), ("( )", "()")], id: \.1) { label, op in
                Button(label) { activate(); edit(RuleQueryText.applying(op, to: text, term: term, caret: helperCaret)) }
                    .font(.system(size: 11, weight: .bold)).kerning(0.4).foregroundStyle(Inspector.header)
                    .padding(.horizontal, 6).frame(height: 28).buttonStyle(.plain)
                    .help(RuleQueryText.toolbarHelp(op, selected: term != nil))
            }
            Spacer(minLength: 0)
        }
        .lineLimit(1)
        .padding(.horizontal, 6).padding(.vertical, 4)
        .background(RuleEditorStyle.toolbar)
        .overlay(alignment: .bottom) { Rectangle().fill(Inspector.separator).frame(height: 1) }
        .clipShape(UnevenRoundedRectangle(topLeadingRadius: 12, topTrailingRadius: 12))
    }

    private var divider: some View { Rectangle().fill(Inspector.fieldBorder).frame(width: 1, height: 18).padding(.horizontal, 3) }

    /// The token box: the badged terms as chips with their joiners, then the draft field taking the rest of the line.
    private var tokenBox: some View {
        let chips = chips
        return ChipFlow(spacing: 6, fillsLast: true) {
            ForEach(Array(chips.enumerated()), id: \.offset) { i, chip in
                if chipEdit?.index == i { chipEditor } else { chipView(chip, at: i, chips: chips) }
                if let joiner = chip.joiner {
                    Text(joiner.rawValue.uppercased()).font(.system(size: 11, weight: .bold)).kerning(0.4).foregroundStyle(Inspector.label).frame(height: 26)
                }
            }
            draftField
        }
        .frame(maxWidth: .infinity, minHeight: 46, alignment: .topLeading)
        .padding(.horizontal, 12).padding(.vertical, 10)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("rule-chips-\(badge)")
    }

    /// The draft: typed text after the badges, with the completion keys, Return to end the term and Backspace to un-badge.
    private var draftField: some View {
        let draft = Binding { draftText } set: { typedDraft in
            guard typedDraft != draftText else { return }
            // The selection before this edit (the field updates it after the text; a value that no longer fits is ignored).
            let old = draftText
            let before = selection.flatMap { sel -> Range<Int>? in
                guard case .selection(let r) = sel.indices, r.upperBound <= old.endIndex else { return nil }
                return r.lowerBound.utf16Offset(in: old)..<r.upperBound.utf16Offset(in: old)
            }
            let edit = RuleQueryText.editing(text, committed: boundary, draft: typedDraft, selection: before)
            text = edit.text; badged = (edit.text, edit.committed); draftEdited = true
            insertion = (edit.text, edit.committed + edit.caret)
            // The field shows other text than typed (a joiner badged, a space added, Return consumed): its caret is placed again.
            if RuleQueryText.draft(edit.text, committed: edit.committed) != typedDraft { moveCaret(edit) } else { caretRequest = nil }
        }
        return TextField("", text: draft, selection: $selection, prompt: text.isEmpty ? Text("Type a query, or pick from the menus above") : nil, axis: .vertical)
            .textFieldStyle(.plain).font(.system(size: 12.5, design: .monospaced)).autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .frame(minHeight: 26)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { draftWidth = $0 }
            .onContinuousHover { phase in hover(phase) }
            .onChange(of: draftText) { setHover(nil) }
            .overlay(alignment: .topLeading) {
                if hoverShown, let help = hoverWord?.help {
                    Text(help).font(.system(size: 11)).foregroundStyle(Inspector.text)
                        .padding(8).frame(maxWidth: 320, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                        .background(Inspector.panel, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Inspector.separator, lineWidth: 0.5))
                        .offset(x: hoverWord?.anchor.x ?? 0, y: (hoverWord?.anchor.y ?? 0) + 4).allowsHitTesting(false)
                }
            }
            .focused($focused)
            .onChange(of: focused) { if focused { activate(); typed = false; draftEdited = false } else { endTerm() } }
            .onChange(of: selection) {
                // A caret or range the user set drops a pending request; a focus change (none, or the whole draft) does not.
                if selection != placed, !Self.focusSelection(selection, in: draftText) { caretRequest = nil }
                if focused, let caret { insertion = (text, caret) }
            }
            .onKeyPress(keys: [.upArrow, .downArrow, .return, .tab, .escape], phases: .down) { press in key(press) }
            // Backspace in an empty draft, or ← at its start, selects the last chip (a second Backspace deletes it).
            .onKeyPress(keys: [.delete, .leftArrow], phases: .down) { press in
                guard Self.listTakes(press.modifiers), !chips.isEmpty, draftText.isEmpty || (press.key == .leftArrow && caret == boundary) else { return .ignored }
                select(chips.count - 1); return .handled
            }
            .onKeyPress(.space, phases: .down) { press in
                guard press.modifiers.contains(.control) else { return .ignored }
                invoked = true; dismissed = nil; return .handled
            }
            .accessibilityLabel("Query")
            .accessibilityIdentifier("rule-query-\(badge)")
    }

    /// Pointer over the draft: the keyword under it (TextKit hit test wrapping like the field) gets its help after ~0.5 s.
    /// ponytail: a few points of inset difference against the real field shift word edges; operators show nothing.
    private func hover(_ phase: HoverPhase) {
        guard case .active(let point) = phase else { return setHover(nil) }
        let word = Self.hoverTip(in: draftText, at: point, width: draftWidth)
        if word?.range != hoverWord?.range || word?.anchor != hoverWord?.anchor { setHover(word) }
    }

    private func setHover(_ word: (range: Range<Int>, help: String, anchor: CGPoint)?) {
        hoverTask?.cancel(); hoverShown = false; hoverWord = word
        guard word != nil else { return }
        hoverTask = Task { try? await Task.sleep(for: .milliseconds(500)); if !Task.isCancelled { hoverShown = true } }
    }

    /// The keyword under `point` (field coordinates) when the draft wraps like the field (monospaced 12.5 pt, `width` wide, no
    /// padding): `RuleQueryText.hoverWord`'s result plus where its tooltip goes (the word's x, bottom of the pointer's line). nil past the end
    /// of a line or below the text.
    /// ponytail: a few points of inset difference against the real field shift word edges; no per-edit layout cache (hover only).
    private static func hoverTip(in draft: String, at point: CGPoint, width: CGFloat) -> (range: Range<Int>, help: String, anchor: CGPoint)? {
        guard !draft.isEmpty, width > 0 else { return nil }
        let storage = NSTextStorage(string: draft, attributes: [.font: hoverFont])
        let layout = NSLayoutManager(), container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container); storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        guard layout.numberOfGlyphs > 0 else { return nil }
        var fraction: CGFloat = 0
        let offset = layout.characterIndex(for: point, in: container, fractionOfDistanceBetweenInsertionPoints: &fraction)
        let glyph = layout.glyphIndexForCharacter(at: offset)
        var line = NSRange()
        let lineRect = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &line)
        let used = layout.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
        guard offset < draft.utf16.count, point.y >= lineRect.minY, point.y < lineRect.maxY, point.x >= 0, point.x < used.maxX else { return nil }
        guard let word = RuleQueryText.hoverWord(in: draft, at: offset) else { return nil }
        let startGlyph = layout.glyphIndexForCharacter(at: word.range.lowerBound)
        let x = NSLocationInRange(startGlyph, line) ? layout.location(forGlyphAt: startGlyph).x + lineRect.minX : 0
        return (word.range, word.help, CGPoint(x: x, y: lineRect.maxY))
    }

    #if canImport(AppKit)
    private static var hoverFont: NSFont { NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular) }
    #else
    private static var hoverFont: UIFont { UIFont.monospacedSystemFont(ofSize: 12.5, weight: .regular) }
    #endif

    /// The term being typed ends (Return, focus leaving): a complete query is badged whole.
    /// A draft typed in since it took the focus has its length suffixes rewritten first (loaded text is never rewritten by focus).
    private func endTerm() {
        let from = boundary
        if draftEdited {
            draftEdited = false
            let normalized = RuleQueryText.ended(text, committed: from)
            if normalized != text { text = normalized }
        }
        badged = (text, RuleQueryText.committing(text, from: from, all: true))
    }

    /// A chip selected and given the keyboard focus.
    private func select(_ i: Int) {
        guard chips.indices.contains(i), !keepsOpenEdit(i) else { return }
        selectedTerm = i; chipFocus = .chip(i)
    }

    /// An open edit of another chip (one that would break later chips stays open) keeps the focus: no other chip is selected
    /// or edited until it is applied or cancelled (Esc), so its text is never lost.
    private func keepsOpenEdit(_ i: Int) -> Bool {
        guard let e = chipEdit, e.index != i else { return false }
        chipFocus = .edit
        return true
    }

    /// Click on a chip: select it; on the selected chip, edit it in place.
    private func click(_ i: Int) {
        activate()
        if selectedTerm == i { startEdit(i) } else { select(i) }
    }

    private func startEdit(_ i: Int) {
        guard chips.indices.contains(i), !keepsOpenEdit(i) else { return }
        chipEdit = ChipEdit(index: i, original: chips[i].source, text: RuleQueryText.editable(chips[i]))
        chipFocus = .edit
    }

    /// Return (or the edit losing focus): the chip's term replaced in place. An edit that would break the terms after it stays
    /// open with its diagnostic; `focusDraft` is false on blur, so the focus stays where the user put it.
    private func commitEdit(focusDraft: Bool) {
        guard let e = chipEdit else { return }
        guard chips.indices.contains(e.index), chips[e.index].source == e.original else { chipEdit = nil; return }
        if e.text == RuleQueryText.editable(chips[e.index]) { chipEdit = nil; if focusDraft { select(e.index) }; return }
        guard let edit = RuleQueryText.replacing(chips[e.index], with: e.text, in: text, chips: chips, committed: boundary) else {
            chipEdit?.problem = PcbQuery.parse(e.text).diagnostics.first?.message ?? "This edit would regroup the terms after it; add parentheses."
            return
        }
        chipEdit = nil; selectedTerm = nil
        if focusDraft { apply(edit) } else { text = edit.text; badged = (edit.text, edit.committed) }
    }

    /// The selected chip's keys: Backspace / Forward Delete remove it, ←/→ move the selection (→ past the last goes to the
    /// draft), Return edits it in place, Esc deselects.
    private func chipKey(_ press: KeyPress, _ i: Int, remove: () -> Void) -> KeyPress.Result {
        guard Self.listTakes(press.modifiers) else { return .ignored }
        switch press.key {
        case .delete, .deleteForward: remove()
        case .leftArrow: select(max(0, i - 1))
        case .rightArrow: if i + 1 < chips.count { select(i + 1) } else { selectedTerm = nil; focused = true }
        case .return: startEdit(i)
        case .escape: selectedTerm = nil; focused = true
        default: return .ignored
        }
        return .handled
    }

    /// The in-place edit of a chip: Return applies, Esc cancels, its problem in red.
    private var chipEditor: some View {
        let edit = Binding { chipEdit?.text ?? "" } set: { chipEdit?.text = $0; chipEdit?.problem = nil }
        let problem = chipEdit?.problem
        return TextField("Term", text: edit)
            .textFieldStyle(.plain).font(.system(size: 12.5, design: .monospaced)).autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .focused($chipFocus, equals: .edit)
            // The field exists only once the edit starts: the focus is set again when it appears.
            .onAppear { chipFocus = .edit }
            .onSubmit { commitEdit(focusDraft: true) }
            .onKeyPress(keys: [.return, .escape], phases: .down) { press in
                guard Self.listTakes(press.modifiers) else { return .ignored }
                if press.key == .return { commitEdit(focusDraft: true) } else if let i = chipEdit?.index { chipEdit = nil; select(i) }
                return .handled
            }
            .onChange(of: chipFocus) { if chipFocus != .edit, chipEdit != nil { commitEdit(focusDraft: false) } }
            // ponytail: width from the character count of the monospaced text; a measured field if long terms wrap badly.
            .frame(width: min(520, CGFloat(max(14, edit.wrappedValue.count + 2)) * 7.6), height: 26)
            .padding(.horizontal, 8)
            .background(Inspector.field, in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(problem == nil ? Inspector.accent : Color.red, lineWidth: 1.5))
            .help(problem ?? "Return applies the edit, Esc cancels it")
            .accessibilityLabel("Edit term").accessibilityValue(problem ?? "").accessibilityHint("Return applies the edit, Escape cancels it")
            .accessibilityIdentifier("rule-chip-edit-\(badge)")
    }

    /// A chip: click selects it (the target of finders, Not and ( )), a click on the selected chip edits it in place; Remove on
    /// the same capsule. Focusable: Delete, arrows, Return and Esc act on it (`chipKey`).
    private func chipView(_ chip: RuleQueryText.Chip, at i: Int, chips: [RuleQueryText.Chip]) -> some View {
        let issue = RuleQueryText.issue(chip, checked[chip.source]), selected = selectedTerm == i
        let (fill, ink): (Color, Color) = switch chip.tone {
        case _ where issue != nil, .error: (Color.red.opacity(0.14), Color.red)
        case .membership: (RuleEditorStyle.chip, RuleEditorStyle.chipText)
        case .layer: (RuleEditorStyle.layerChip, RuleEditorStyle.layerChipText)
        case .other: (Inspector.track, Inspector.text)
        }
        let spoken = Self.spoken(chip)
        let reopen = { selectedTerm = nil; apply(RuleQueryText.reopening(chip, in: text)) }
        let remove = { selectedTerm = nil; apply(RuleQueryText.removing(chip, from: text, chips: chips, committed: boundary)) }
        let edit = { startEdit(i) }
        let help: String = issue ?? chip.keyword.flatMap(PcbQuery.keyword(named:)).map(\.meaning) ?? spoken
        let hint = selected ? "Selected; activate again to edit it" : "Select to show its details"
        let id = chip.tone == .error ? "rule-chip-error-\(badge)" : "rule-chip-\(badge)-\(i)"
        let border: Color = selected ? Inspector.accent : issue != nil ? Color.red : .black.opacity(0.06)
        let width: CGFloat = selected || issue != nil ? 1.5 : 0.5
        return HStack(spacing: 5) {
            Button { click(i) } label: {
                HStack(spacing: 5) {
                    if issue != nil { Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10)) }
                    if let label = chip.label { Text(label).opacity(0.85) }
                    Text(chip.value).font(.system(size: 12.5, weight: chip.label == nil ? .regular : .semibold, design: .monospaced)).lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(help)
            .accessibilityLabel(spoken).accessibilityValue(issue ?? "").accessibilityHint(hint)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityAction(named: "Edit", edit)
            .accessibilityAction(named: "Delete", remove)
            .accessibilityAction(named: "Edit as text", reopen)
            .accessibilityIdentifier(id)
            Button(action: remove) {
                Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).frame(width: 14, height: 20).contentShape(Rectangle())
            }
            .buttonStyle(.plain).opacity(0.6).accessibilityLabel("Remove \(spoken)")
        }
        .focusable().focused($chipFocus, equals: .chip(i)).focusEffectDisabled()
        .onKeyPress(keys: [.delete, .deleteForward, .leftArrow, .rightArrow, .return, .escape], phases: .down) { press in chipKey(press, i, remove: remove) }
        // Edit as Text: it and the terms after it back into the draft (long-press or secondary click).
        .contextMenu {
            Button("Edit as Text", systemImage: "character.cursor.ibeam", action: reopen)
            Button("Remove", systemImage: "xmark", role: .destructive, action: remove)
        }
        .font(.system(size: 12.5)).foregroundStyle(ink)
        .padding(.horizontal, 8).frame(height: 26)
        .background(fill, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(border, lineWidth: width))
    }

    private static func spoken(_ chip: RuleQueryText.Chip) -> String { [chip.label, chip.value].compactMap { $0 }.joined(separator: " ") }

    /// The selected tag's details: its keyword's signature and meaning, why counts using it may be incomplete, and the board's
    /// verdict on its term alone (incomplete, invalid, or counts that may be incomplete).
    private func tagDetails(_ chip: RuleQueryText.Chip) -> some View {
        let k = chip.keyword.flatMap(PcbQuery.keyword(named:))
        let partial: String? = if case .partial(let names)? = checked[chip.source] {
            "Match count may be incomplete: Swiftium cannot fully evaluate \(names.isEmpty ? "this tag" : names.joined(separator: ", ")) on this board."
        } else { nil }
        return VStack(alignment: .leading, spacing: 3) {
            Text(k.map(RuleQueryText.signature) ?? chip.source).font(.system(size: 11.5, weight: .semibold, design: .monospaced))
            if let k { Text(k.meaning).font(.system(size: 11.5)).foregroundStyle(Inspector.label) }
            if let note = partial ?? k.flatMap(RuleQueryText.countNote) { Text(note).font(.system(size: 11)).foregroundStyle(.orange) }
            if let issue = RuleQueryText.issue(chip, checked[chip.source]) { Text(issue).font(.system(size: 11)).foregroundStyle(.red) }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.bottom, 8)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("rule-tag-info-\(badge)")
    }

    /// The whole query, read-only and selectable, with the diagnostic's range underlined and its message.
    private var queryLine: some View {
        let diagnostics = hidesDiagnostic ? [] : memo.query(text).diagnostics, diagnostic = diagnostics.first
        let issues = chips.compactMap { chip in RuleQueryText.issue(chip, checked[chip.source]).map { (Self.spoken(chip), $0) } }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Query").font(.system(size: 11, weight: .semibold)).foregroundStyle(Inspector.label)
                Text(text.isEmpty ? AttributedString("Matches everything") : diagnostic.map { Self.underlined(text, $0.range) } ?? AttributedString(text))
                    .font(.system(size: 11.5, design: .monospaced)).foregroundStyle(text.isEmpty ? Inspector.label : Inspector.text)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("rule-query-text-\(badge)")
            }
            // Every syntax error the parser recovered (the first underlined), each its own line and VoiceOver element.
            ForEach(Array(diagnostics.enumerated()), id: \.offset) { i, found in
                Text(found.message).font(.system(size: 11)).foregroundStyle(.red)
                    .accessibilityLabel(diagnostics.count > 1 ? "Error \(i + 1) of \(diagnostics.count): \(found.message)" : found.message)
                    .accessibilityIdentifier(i == 0 ? "rule-diagnostic-\(badge)" : "rule-diagnostic-\(badge)-\(i + 1)")
            }
            // The red tags in words (colour is not the only cue).
            ForEach(Array(issues.enumerated()), id: \.offset) { _, issue in
                Label("\(issue.0): \(issue.1)", systemImage: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(.red)
                    .accessibilityIdentifier("rule-tag-issue-\(badge)")
            }
            if let refusal { Text(refusal).font(.system(size: 11)).foregroundStyle(.red) }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(RuleEditorStyle.queryLine)
        .overlay(alignment: .top) { Rectangle().fill(Inspector.separator).frame(height: 1) }
        .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 12, bottomTrailingRadius: 12))
    }

    /// The query with a diagnostic's range underlined in red (an empty range at the end marks the last character).
    private static func underlined(_ text: String, _ range: Range<Int>) -> AttributedString {
        let u = Array(text.utf16), r = range.isEmpty ? max(0, min(range.lowerBound, u.count) - 1)..<min(u.count, max(range.lowerBound, 1)) : range
        var result = AttributedString(String(decoding: u[..<min(r.lowerBound, u.count)], as: UTF16.self))
        var marked = AttributedString(String(decoding: u[min(r.lowerBound, u.count)..<min(r.upperBound, u.count)], as: UTF16.self))
        marked.underlineStyle = .single; marked.foregroundColor = .red
        result += marked + AttributedString(String(decoding: u[min(r.upperBound, u.count)...], as: UTF16.self))
        return result
    }

    /// What the completion list is for: the text and caret while typing (or as `-ruleType` left it); none without focus or once
    /// Esc closed it on this text.
    private var listKey: ListKey? {
        guard focused || typed, dismissed != text, let at = typed ? text.utf16.count : caret else { return nil }
        return ListKey(text: text, caret: at, invoked: invoked, names: namesVersion)
    }
    /// The list shown: the latest worked out for the current names (possibly one keystroke behind while the next is computed;
    /// keys and clicks accept a row only if the current text and caret still offer it).
    private var suggestions: RuleQueryText.Suggestions? {
        guard let key = listKey, let listed, listed.key.names == key.names, let list = listed.list,
              list.range.lowerBound >= boundary, list.range.upperBound <= text.utf16.count else { return nil }
        return list
    }
    /// The list of the current text and caret, worked out now: what Return, Tab, the arrows and a click act on.
    private var currentSuggestions: RuleQueryText.Suggestions? {
        guard let key = listKey, let list = RuleQueryText.suggestions(key.text, caret: key.caret, names: names, invoked: key.invoked),
              list.range.lowerBound >= boundary else { return nil }
        return list
    }

    /// The list's keys act on the list shown: ↑/↓ move, Return or Tab accepts the highlighted row if the current text and caret
    /// still offer it (`RuleQueryText.highlightedRow`; a stale row is not accepted, the key waits for the new list), Esc
    /// closes. Without a list Return ends the term, or with the term entry complete submits (the editor's OK; with a finder
    /// open the key goes on to its Insert).
    private func key(_ press: KeyPress) -> KeyPress.Result {
        guard Self.listTakes(press.modifiers) else { return .ignored }
        switch RuleQueryText.returnTarget(press.key == .return, finderOpen: finderOpen, listShown: suggestions != nil) {
        case .finder: insertInFinder(); return .handled
        case .list, .query, .other: break
        }
        guard let shown = suggestions else {
            guard press.key == .return else { return .ignored }
            switch RuleQueryText.returnKey(text, committed: boundary, edited: draftEdited) {
            case .endTerm(let ended, let end):
                if ended == text { badged = (text, end) } else { apply(.init(text: ended, committed: end, caret: ended.utf16.count - end)) }
            case .submit: submit()
            case .none: break
            }
            return .handled
        }
        switch press.key {
        case .upArrow: highlighted = max(0, highlighted - 1)
        case .downArrow: highlighted = min(shown.items.count - 1, highlighted + 1)
        case .escape: dismissed = text
        default:
            if let (item, range) = RuleQueryText.highlightedRow(shown, highlighted, current: currentSuggestions) { accept(item, range) }
        }
        return .handled
    }

    /// Unmodified keys only: Shift, Option, Command or Control with an arrow, Return or Tab stays the field's (selection,
    /// focus); Ctrl-Space has its own handler.
    /// A selection a focus change makes, not the user: none, or the whole draft selected (a Mac field becoming first responder).
    /// ponytail: a user's Select All within the retry's 80 ms counts as focus too.
    nonisolated static func focusSelection(_ selection: TextSelection?, in draft: String) -> Bool {
        guard let selection else { return true }
        guard case .selection(let range) = selection.indices else { return false }
        return RuleQueryText.coversDraft(range, in: draft)
    }

    nonisolated static func listTakes(_ modifiers: EventModifiers) -> Bool { modifiers.isDisjoint(with: [.shift, .option, .command, .control]) }

    /// A clicked row of the shown list, if the current text and caret still offer it (a stale row is dropped).
    private func acceptShown(_ item: RuleQueryText.Suggestion) {
        guard let list = currentSuggestions, let fresh = RuleQueryText.reoffered(item, in: list) else { return }
        accept(fresh, list.range)
    }

    private func accept(_ item: RuleQueryText.Suggestion, _ range: Range<Int>) {
        apply(RuleQueryText.badging(RuleQueryText.accepting(item, in: text, range: range), old: text, committed: boundary, closes: item.closesTerm))
        typed = false
    }

    /// The vertical list under the query (a code editor's): name, kind badge and detail per row, the highlighted keyword's
    /// signature and meaning, and the keys.
    private func suggestionList(_ list: RuleQueryText.Suggestions) -> some View {
        let current = min(highlighted, list.items.count - 1)
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(list.items.enumerated()), id: \.offset) { i, item in
                let on = i == current
                Button { acceptShown(item) } label: {
                    HStack(spacing: 8) {
                        Text(item.label).font(.system(size: 12, weight: on ? .semibold : .regular, design: .monospaced)).lineLimit(1)
                        Text(item.badge).font(.system(size: 10, weight: .semibold)).lineLimit(1)
                            .foregroundStyle(on ? Color.white : Self.badgeInk(item.kind))
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(on ? Color.white.opacity(0.2) : Self.badgeInk(item.kind).opacity(0.12), in: Capsule())
                        Spacer(minLength: 8)
                        Text(item.detail).font(.system(size: 11)).lineLimit(1).foregroundStyle(on ? Color.white.opacity(0.85) : Inspector.label)
                    }
                    .foregroundStyle(on ? Color.white : Inspector.text)
                    .padding(.horizontal, 8).frame(height: 26)
                    .background(on ? Inspector.accent : .clear, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(item.help)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            if let k = list.items[current].keyword.flatMap(PcbQuery.keyword(named:)) {
                Divider().padding(.vertical, 4)
                VStack(alignment: .leading, spacing: 2) {
                    Text(RuleQueryText.signature(k)).font(.system(size: 11, weight: .semibold, design: .monospaced))
                    Text(k.meaning).font(.system(size: 11)).foregroundStyle(Inspector.label).lineLimit(2)
                    if let note = RuleQueryText.countNote(k) { Text(note).font(.system(size: 10.5)).foregroundStyle(.orange).lineLimit(2) }
                }
                .padding(.horizontal, 8)
            }
            Text("↑↓ choose · ⏎ or ⇥ accept · esc close · ⌃Space all").font(.system(size: 10)).foregroundStyle(Inspector.label)
                .padding(.horizontal, 8).padding(.top, 4)
        }
        .padding(6)
        .background(Inspector.field, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Inspector.fieldBorder, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
        .accessibilityIdentifier("rule-completions-\(badge)")
    }

    private static func badgeInk(_ kind: RuleQueryText.Suggestion.Kind) -> Color {
        switch kind {
        case .keyword: Inspector.accent
        case .name(let what): what == "Layer" ? RuleEditorStyle.layerChipText : RuleEditorStyle.chipText
        case .op: RuleEditorStyle.b
        case .value: .green
        }
    }

    /// Finder text: replaces the selected chip, else goes in at the draft's caret, else is joined after the query.
    /// An unfinished one (`back` > 0: the caret inside its parentheses) stays in the draft, never badged.
    private func insert(_ generate: () throws(PcbConstraintsModel.Refusal) -> (text: String, back: Int), _ op: PcbQuery.Operator) {
        do {
            let (generated, back) = try generate()
            let result = RuleQueryText.inserting(generated, into: text, term: term, caret: helperCaret, op: op, back: back)
            apply(RuleQueryText.badging(result, old: text, committed: boundary, closes: back > 0 ? false : nil))
            finder = nil; selectedTerm = nil
        } catch { refusal = error.reason }
    }

    /// A helper's or toolbar operator's text: badged as `RuleQueryText.badging` says.
    private func edit(_ result: (text: String, caret: Int)) { apply(RuleQueryText.badging(result, old: text, committed: boundary)) }

    /// Every programmatic edit (completion, finder, Function menu, toolbar, chip removal, un-badge) lands here: the text and its
    /// badges, then the draft field focused with its caret after the inserted text, applied once the field shows the new text.
    private func apply(_ edit: RuleQueryText.Edit) {
        refusal = nil
        text = edit.text; badged = (edit.text, edit.committed)
        insertion = (edit.text, edit.committed + edit.caret)
        moveCaret(edit)
        focused = true
    }

    private func moveCaret(_ edit: RuleQueryText.Edit) {
        caretMoves += 1
        caretRequest = CaretRequest(id: caretMoves, draft: RuleQueryText.draft(edit.text, committed: edit.committed), offset: edit.caret)
    }

    /// The request's caret, when the field still shows the draft it is for.
    private func place(_ request: CaretRequest) {
        let u = request.draft.utf16
        guard draftText == request.draft, let index = u.index(u.startIndex, offsetBy: min(request.offset, u.count), limitedBy: u.endIndex) else {
            caretRequest = nil; return
        }
        placed = TextSelection(insertionPoint: index)
        selection = placed
    }

    private struct Shortcut: ViewModifier {
        let key: KeyEquivalent?
        func body(content: Content) -> some View { if let key { content.keyboardShortcut(key, modifiers: .command) } else { content } }
    }
}

/// The parse-derived state a query pane's body reads many times per keystroke (badge boundary, chips, diagnostic), worked out
/// once per text version. A plain class: filling it while the body runs invalidates nothing.
@MainActor final class RuleQueryMemo {
    private var parsed: (text: String, query: PcbQuery)?
    private var loaded: (text: String, end: Int)?
    private var badged: (text: String, committed: Int, chips: [RuleQueryText.Chip])?

    func query(_ text: String) -> PcbQuery {
        if let parsed, parsed.text == text { return parsed.query }
        let query = PcbQuery.parse(text)
        parsed = (text, query)
        return query
    }

    /// `RuleQueryText.committing(text, all: true)`: where a loaded or externally changed text's badges end.
    func committing(_ text: String) -> Int {
        if let loaded, loaded.text == text { return loaded.end }
        let end = RuleQueryText.committing(text, all: true)
        loaded = (text, end)
        return end
    }

    func badges(_ text: String, committed: Int) -> [RuleQueryText.Chip] {
        if let badged, badged.committed == committed, badged.text == text { return badged.chips }
        let chips = RuleQueryText.badges(text, committed: committed)
        badged = (text, committed, chips)
        return chips
    }
}

/// A list finder (Net, Class, Pair, Component, Layer, Object): search with wildcards where the keyword takes them, names by
/// group with their detail, a pattern row, multi-selection; Return inserts, ⌘Return inserts as Or.
struct RuleFinderPanel: View {
    let finder: RuleQueryFinder
    let names: RuleQueryNames
    /// `netFinder` (screenshots): searching `vb` with VBUS ticked once the names arrive.
    var preset: String?
    /// Why the last Insert was refused, shown above the buttons (the panel covers the pane's own message).
    var refusal: String?
    /// Return in a query field while this panel is open: Insert.
    var insertRequest = 0
    let insert: (() throws(PcbConstraintsModel.Refusal) -> (text: String, back: Int), PcbQuery.Operator) -> Void
    @State private var search = ""
    @State private var picked: [String] = []

    private var keyword: PcbQuery.Keyword? { finder.keyword.flatMap(PcbQuery.keyword(named:)) }
    private var items: [RuleQueryNames.Item] {
        if finder == .object {
            return PcbQuery.keywords.filter { $0.editorGroup == .objectType }.map { .init(name: $0.name, detail: $0.appliesTo, group: "Object types") }
        }
        return names.items(for: finder.keyword ?? "")
    }
    private var shown: [RuleQueryNames.Item] {
        let s = search.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return items }
        if s.contains("*") || s.contains("?") { return items.filter { RuleQueryText.wildcard(s, $0.name) } }
        return items.filter { $0.name.localizedCaseInsensitiveContains(s) || $0.detail.localizedCaseInsensitiveContains(s) }
    }
    /// The typed text as a pattern when the keyword documents wildcards: `VB` offers `VB*`.
    private var pattern: String? {
        let s = search.trimmingCharacters(in: .whitespaces)
        guard keyword?.wildcards == true, !s.isEmpty else { return nil }
        return s.contains("*") || s.contains("?") ? s : s.uppercased() + "*"
    }


    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(Inspector.label)
                TextField("Search \(finder.title.lowercased())s", text: $search).textFieldStyle(.plain).font(.system(size: 13)).autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .onSubmit { commit(.and) }
                if keyword?.wildcards == true { Text("Wildcard * ?").font(.system(size: 11)).foregroundStyle(Inspector.label) }
            }
            .padding(.horizontal, 12).frame(height: 38)
            .overlay(alignment: .bottom) { Rectangle().fill(Inspector.separator).frame(height: 1) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    let groups = Dictionary(grouping: shown, by: \.group)
                    ForEach(Array(shown.map(\.group).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }), id: \.self) { group in
                        sectionTitle(group)
                        ForEach(groups[group] ?? [], id: \.self) { item in row(item.name, item.detail) }
                    }
                    if let pattern {
                        sectionTitle("Pattern")
                        row(pattern, "\(items.count { RuleQueryText.wildcard(pattern, $0.name) }) \(finder.title.lowercased())s")
                    }
                    if shown.isEmpty && pattern == nil {
                        Text("No \(finder.title.lowercased()) matches").font(.system(size: 12)).foregroundStyle(Inspector.label).padding(10)
                    }
                }.padding(6)
            }
            .frame(maxHeight: 260)
            if let refusal {
                Label(refusal, systemImage: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.top, 6).accessibilityIdentifier("rule-finder-refusal")
            }
            HStack(spacing: 8) {
                Button { commit(.and) } label: { HStack(spacing: 4) { key("⏎"); Text("Insert") } }.keyboardShortcut(.return, modifiers: [])
                    .accessibilityIdentifier("rule-finder-insert")
                Button { commit(.or) } label: { HStack(spacing: 4) { key("⌘⏎"); Text("Insert as OR") } }.keyboardShortcut(.return, modifiers: .command)
                    .accessibilityIdentifier("rule-finder-insert-or")
                Spacer(minLength: 8)
                Text("\(picked.count) selected")
            }
            .buttonStyle(.plain).disabled(picked.isEmpty)
            .font(.system(size: 11)).foregroundStyle(Inspector.label)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .overlay(alignment: .top) { Rectangle().fill(Inspector.separator).frame(height: 1) }
        }
        .frame(width: 330)
        .onChange(of: insertRequest) { if !picked.isEmpty { commit(.and) } }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .task(id: names.nets.count) {
            guard preset == "netFinder", finder == .net, picked.isEmpty, let net = names.nets.first(where: { $0.name.lowercased().hasPrefix("vb") }) else { return }
            search = "vb"; picked = [names.nets.first { $0.name == "VBUS" }?.name ?? net.name]
        }
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Inspector.fieldBorder, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.22), radius: 25, y: 18)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("rule-finder-panel")
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(Inspector.label).padding(.horizontal, 8).padding(.top, 4).padding(.bottom, 2)
    }

    private func key(_ text: String) -> some View { Text(text).padding(.horizontal, 6).padding(.vertical, 1).background(Inspector.track, in: RoundedRectangle(cornerRadius: 5)) }

    private func row(_ name: String, _ detail: String) -> some View {
        let on = picked.contains(name)
        return Button { if on { picked.removeAll { $0 == name } } else { picked.append(name) } } label: {
            HStack(spacing: 8) {
                Image(systemName: on ? "checkmark.square.fill" : "square").foregroundStyle(on ? .white : Inspector.label)
                Text(name).font(.system(size: 13, weight: on ? .semibold : .regular, design: .monospaced)).lineLimit(1)
                Spacer(minLength: 8)
                Text(detail).font(.system(size: 11)).lineLimit(1).foregroundStyle(on ? .white.opacity(0.85) : Inspector.label)
            }
            .foregroundStyle(on ? .white : Inspector.text)
            .padding(.horizontal, 8).frame(height: 30)
            .background(on ? Inspector.accent : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(finder == .object ? PcbQuery.keyword(named: name)?.meaning ?? name : detail.isEmpty ? name : detail)
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityIdentifier("rule-finder-row-\(name)")
    }

    private func commit(_ op: PcbQuery.Operator) {
        if picked.isEmpty, let first = shown.first?.name ?? pattern { picked = [first] }
        guard !picked.isEmpty else { return }
        let picked = picked, finder = finder
        insert({ () throws(PcbConstraintsModel.Refusal) -> (text: String, back: Int) in
            if finder == .object { return (picked.count == 1 ? picked[0] : "(" + picked.joined(separator: " or ") + ")", 0) }
            return (try RuleQueryText.call(finder.keyword ?? "", picked), 0)
        }, op)
    }
}

/// The Function menu: every catalogue keyword, searchable, by Membership, Object type, Properties and Geometry with its label and
/// name; the selected one's signature, meaning, why it is not evaluated yet, and a picker for a board name argument.
struct RuleFunctionMenu: View {
    let names: RuleQueryNames
    /// `functions` (screenshots): InNetClass chosen with Power as its parameter.
    var preset: String?
    var refusal: String?
    /// Return in a query field while the menu is open: Insert the function whose details show.
    var insertRequest = 0
    let insert: (() throws(PcbConstraintsModel.Refusal) -> (text: String, back: Int), PcbQuery.Operator) -> Void
    @State private var search = ""
    /// The function whose details show: Show Details (context menu, accessibility action), else the one under the pointer.
    @State private var chosen: String?
    @State private var hovered: String?
    @State private var argument = ""

    /// The menu's columns: membership by the catalogue's net/class/pair/component/layer groups, object types, properties, and
    /// Geometry for spatial predicates (polygons, rooms, regions, grid) and then the catalogue's geometry and other functions.
    private static let columns = ["Membership", "Object type", "Properties", "Geometry"]
    private func keywords(_ column: String) -> [PcbQuery.Keyword] {
        let s = search.trimmingCharacters(in: .whitespaces)
        return PcbQuery.keywords.filter { k in
            RuleQueryText.menuColumn(k) == column && (s.isEmpty || k.name.localizedCaseInsensitiveContains(s) || k.meaning.localizedCaseInsensitiveContains(s))
        }.sorted { (Self.rank($0), $0.name) < (Self.rank($1), $1.name) }
    }
    /// The board's common predicates and the spatial ones first, then the column's own group by what the model evaluates, then
    /// shared system functions.
    nonisolated static let common = ["InNet", "InNetClass", "InDifferentialPair", "InDifferentialPairClass", "InComponent", "InComponentClass",
                                 "HasFootprint", "OnLayer", "IsTrack", "IsArc", "IsVia", "IsPad", "IsPolygon", "IsFill", "IsRegion", "IsText",
                                 "Width", "HoleSize", "PadShape", "Name"] + RuleQueryText.spatial
    nonisolated static func rank(_ k: PcbQuery.Keyword) -> Int {
        if let i = common.firstIndex(of: k.name) { return i }
        return common.count + (k.editorGroup == .other ? 3 : 0) + (k.evaluable == .yes ? 0 : k.evaluable == .partial ? 1 : 2)
    }
    private var keyword: PcbQuery.Keyword? { (chosen ?? hovered ?? (preset == "functions" ? "InNetClass" : nil)).flatMap(PcbQuery.keyword(named:)) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(Inspector.label)
                TextField("Search a function…", text: $search).textFieldStyle(.plain).font(.system(size: 13)).autocorrectionDisabled()
            }
            .padding(.horizontal, 12).frame(height: 38)
            .overlay(alignment: .bottom) { Rectangle().fill(Inspector.separator).frame(height: 1) }
            HStack(alignment: .top, spacing: 10) {
                ForEach(Self.columns, id: \.self) { title in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(Inspector.label).padding(.horizontal, 8).padding(.bottom, 4)
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 1) {
                                ForEach(keywords(title), id: \.name) { k in item(k) }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(height: 250).padding(.horizontal, 8).padding(.vertical, 10)
            if let keyword { detail(keyword) }
        }
        .frame(maxWidth: 860)
        .onChange(of: insertRequest) {
            guard let k = keyword else { return }
            let argument = argument
            insert({ () throws(PcbConstraintsModel.Refusal) in try RuleQueryText.snippet(k, argument: argument) }, .and)
        }
        .task(id: names.classes.count) { if preset == "functions", chosen == nil, names.classes.contains(where: { $0.name == "Power" }) { argument = "Power" } }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Inspector.fieldBorder, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.22), radius: 25, y: 18)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("rule-function-menu")
    }

    /// A click inserts the function at once, unfinished with the caret in its parentheses (`RuleFunctionMenu.snippet`); its
    /// details stay readable by pointer (hover, tooltip), touch and keyboard (Show Details) and VoiceOver (hint, action).
    private func item(_ k: PcbQuery.Keyword) -> some View {
        let on = keyword?.name == k.name
        let details = [RuleQueryText.signature(k), k.meaning, RuleQueryText.countNote(k)].compactMap { $0 }.joined(separator: "\n")
        return Button { insert({ () throws(PcbConstraintsModel.Refusal) in try RuleQueryText.snippet(k, argument: "") }, .and) } label: {
            // The label is the name in words; the detail below gives the name itself.
            Text(ConstraintFacts.kindTitle(k.name)).font(.system(size: 12.5)).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(on ? .white : k.evaluable == .no ? Inspector.label : Inspector.text)
            .padding(.horizontal, 8).frame(height: 28)
            .background(on ? Inspector.accent : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(details)
        .onHover { if $0 { hovered = k.name } }
        .contextMenu { Button("Show Details", systemImage: "info.circle") { chosen = k.name; argument = "" } }
        .accessibilityHint(details)
        .accessibilityAction(named: "Show details") { chosen = k.name; argument = "" }
        .accessibilityIdentifier("rule-function-\(k.name)")
    }

    private func detail(_ k: PcbQuery.Keyword) -> some View {
        let choices = names.items(for: k.name)
        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(RuleQueryText.signature(k)).font(.system(size: 12, weight: .semibold, design: .monospaced))
                Text(k.meaning).font(.system(size: 12)).foregroundStyle(Inspector.label).lineLimit(2)
                if let note = RuleQueryText.countNote(k) { Text(note).font(.system(size: 11)).foregroundStyle(.orange).lineLimit(2) }
                if let refusal { Text(refusal).font(.system(size: 11)).foregroundStyle(.red).accessibilityIdentifier("rule-finder-refusal") }
            }
            Spacer(minLength: 8)
            if !choices.isEmpty {
                Picker("Parameter", selection: $argument) {
                    Text("Choose…").tag("")
                    ForEach(choices, id: \.name) { Text($0.name).tag($0.name) }
                }.fixedSize()
            }
            Button("Insert") {
                let argument = argument
                insert({ () throws(PcbConstraintsModel.Refusal) in try RuleQueryText.snippet(k, argument: argument) }, .and)
            }
            .buttonStyle(.borderedProminent).controlSize(.small)
            .accessibilityIdentifier("rule-function-insert")
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Inspector.track)
    }
}

/// The rule editor's colours (the owner's board), light and dark.
enum RuleEditorStyle {
    static let a = Inspector.accent
    static let b = Inspector.dynamic(0xB97A33, 0xD39A55)
    static let toolbar = Inspector.dynamic(0xF7F7F9, 0x2A2A2D)
    static let queryLine = Inspector.dynamic(0xFBFBFC, 0x202022)
    static let chip = Inspector.dynamic(0x0A64D8, 0x3D8BFF, 0.12, 0.22)
    static let chipText = Inspector.dynamic(0x0A4FA8, 0x8DB9FF)
    static let layerChip = Inspector.dynamic(0x0E8C9A, 0x2EC4D4, 0.14, 0.2)
    static let layerChipText = Inspector.dynamic(0x0B6F7A, 0x7FDCE6)
    static let hint = Inspector.dynamic(0x0A64D8, 0x3D8BFF, 0.07, 0.14)
    static let hintText = Inspector.dynamic(0x0A3F85, 0xA9C9FF)
    static let illustration = Inspector.dynamic(0xF2F4F7, 0x1A1A1C)
}
