import SwiftUI
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumModel
import SwiftiumSession

/// The component page (plan 6a): the rail on the leading side and the record sheet beside it (stacked at compact width). Back is the window toolbar's,
/// the counts, Discard, Enhance (asks the suppliers, then maps their fields; nothing on open), Stop and Apply are the bottom bar's cluster (`CatalogSelectionBar`). Direct edits commit at once; supplier values are proposals until Apply (Q1, no Save).
struct ComponentPage: View {
    let model: CatalogViewModel
    let detail: ComponentDetail
    /// The page itself has the focus (not a field, not the sidebar's search): only then is Return Apply.
    @FocusState private var pageFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if let error = detail.operationError { errorBanner(error) }
            ComponentContent(model: model, detail: detail)
        }
        .sheet(isPresented: Binding { detail.picker != nil } set: { if !$0 { detail.closePicker() } }) {
            if let picker = detail.picker {
                ComponentPickerSheet(picker: picker, current: detail.slots.first { $0.kind == picker.kind && $0.index == picker.slot }, close: { detail.closePicker() })
            }
        }
        // Escape is Back, Return is Apply (a text field or the radio group handles its own keys first; Cmd-Return is the command's).
        .focusable().focusEffectDisabled().focused($pageFocused).onAppear { pageFocused = true }
        .onKeyPress(.escape) { Task { await model.back() }; return .handled }
        .onKeyPress(.return) {
            guard pageFocused, detail.canApply else { return .ignored }
            Task { await detail.apply() }
            return .handled
        }
        .accessibilityElement(children: .contain).accessibilityIdentifier("component-page")
    }

    private func errorBanner(_ error: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).textSelection(.enabled)
            Spacer(minLength: 8)
            Button("Dismiss") { detail.operationError = nil }.accessibilityIdentifier("component-error-dismiss")
        }.font(.callout).padding(8).background(Color.red.opacity(0.12))
    }
}

/// The page's content: the rail on the leading side and the record sheet beside it (stacked at compact width, or when `stacked`). The component page and
/// the record editor's draft form (`ComponentDetail.isDraft`, edits land in the draft until Create) host the same views.
struct ComponentContent: View {
    let model: CatalogViewModel
    let detail: ComponentDetail
    var stacked = false
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// The sheet's focused text field (`Field` ids): Return in one is not Apply.
    @FocusState private var field: String?

    var body: some View {
        let sheet = detail.sheet
        // The record's identity is on the content, not the root: a new record resets the fields and forms but keeps the page's key focus.
        Group {
            if stacked || sizeClass == .compact {
                ScrollView { VStack(spacing: 0) { ComponentRail(model: model, detail: detail); Divider(); sheetView(sheet) } }
            } else {
                HStack(spacing: 0) {
                    ScrollView { ComponentRail(model: model, detail: detail) }.frame(width: 340)
                    Divider()
                    ScrollView { sheetView(sheet) }
                }
            }
        }.id(ObjectIdentifier(detail))
    }

    @ViewBuilder private func sheetView(_ sheet: ComponentSheet?) -> some View {
        if let sheet {
            VStack(alignment: .leading, spacing: 24) {
                ColumnsSection(model: model, detail: detail, sheet: sheet, table: detail.draft?.table.name ?? model.table?.name ?? "Table", focus: $field)
                if !sheet.attributes.isEmpty { AttributesSection(detail: detail, sheet: sheet) }
                LinksSection(model: model, detail: detail, sheet: sheet, focus: $field)
                DocumentsSection(model: model, detail: detail, sheet: sheet, focus: $field)
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .disabled(!model.canEdit)
        } else {
            ProgressView(detail.isDraft ? "Reading the table…" : "Reading the record…").padding(40).frame(maxWidth: .infinity)
        }
    }
}

// MARK: - Shared pieces

/// The suggestion mark: a dashed purple outline (3:1 on white) and a darker purple for text (4.5:1); lighter in Dark Mode.
private enum SuggestionStyle {
    static let outline = Color.purple
    static func text(_ scheme: ColorScheme) -> Color { scheme == .dark ? Color(red: 0.80, green: 0.65, blue: 1.0) : Color(red: 0.40, green: 0.16, blue: 0.62) }
}

private struct SheetSection<Content: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
            }
            content
        }
    }
}

private typealias Focus = FocusState<String?>.Binding

/// A text field that commits on Return or when it loses focus, and only when the text changed; it follows the value while not being edited.
/// `commit` says whether the change took; when it did not, the field shows the database value again.
/// `live` (a draft, nothing is written until Create): every keystroke commits, so a click on Create never misses the last typed text; a refused
/// keystroke (a partial int) keeps the text.
private struct CommitField: View {
    let id: String
    let focus: Focus
    let title: String
    let value: String
    var prompt = ""
    var live = false
    /// Where Back finds the unsent text (U4).
    var detail: ComponentDetail?
    /// A Multiple field: its text is empty like a cleared one, so an edit (even back to empty) is sent: empty clears every record.
    var multiple = false
    let commit: (String) async -> Bool
    @State private var field = FieldEditState()
    /// The text being saved: a second send of it (Return, then the focus loss) would be refused as busy.
    @State private var saving: String?
    private var text: String { field.text }
    private var changed: Bool { field.shouldCommit(value: value, multiple: multiple) }
    var body: some View {
        // `edited` is set only by user input through this binding; programmatic text changes go through `follow`.
        let binding = Binding(get: { field.text }, set: { field.typed($0); if live { send() } })
        TextField(title, text: binding, prompt: Text(prompt)).textFieldStyle(.roundedBorder).focused(focus, equals: id)
            .onAppear { field.follow(value); register() }
            .onDisappear { detail?.pendingFlushes[id] = nil }
            .onChange(of: value) { old, new in if focus.wrappedValue != id || text == old { field.follow(new) }; register() }
            .onSubmit(send)
            .onChange(of: focus.wrappedValue) { old, new in if old == id, new != id { send() } }
    }
    private func register() {
        if !live { detail?.pendingFlushes[id] = { [self] in
            guard changed, text != saving else { return true }
            saving = text; let ok = await commit(text); saving = nil; if ok { field.committed() }
            return ok // a failed flush keeps the typed text and the page open (R2a)
        } }
    }
    private func send() {
        guard changed, text != saving else { return }
        let sent = text
        saving = sent
        Task { let ok = await commit(sent); saving = nil; if ok { field.committed() }; if !ok, !live { field.follow(value) } }
    }
}

private extension View {
    /// The disagreement pick is a radio group: native radio buttons on the Mac, an inline list elsewhere.
    @ViewBuilder func radioList() -> some View {
        #if os(macOS)
        pickerStyle(.radioGroup)
        #else
        pickerStyle(.inline)
        #endif
    }
}

// MARK: - 1. Columns

private struct ColumnsSection: View {
    let model: CatalogViewModel
    let detail: ComponentDetail
    let sheet: ComponentSheet
    let table: String
    let focus: Focus
    @Environment(\.horizontalSizeClass) private var sizeClass
    var body: some View {
        SheetSection(title: "\(table) columns") {
            if sizeClass != .compact {
                HStack(spacing: 12) {
                    Text("Column").frame(width: 150, alignment: .leading)
                    // A draft has no supplier proposals (no Enhance before Create): its values are what Create writes.
                    Text(detail.isDraft ? "Value" : "In database").frame(minWidth: 140, maxWidth: 260, alignment: .leading)
                    if !detail.isDraft && !detail.isMulti || sheet.columns.contains(where: { $0.proposal != nil }) {
                        Text("From suppliers · click to use").frame(maxWidth: .infinity, alignment: .leading)
                    } else { Spacer() }
                }.font(.caption.weight(.semibold)).foregroundStyle(.secondary).accessibilityHidden(true)
            }
            ForEach(sheet.columns.filter { !$0.isPair }) { ColumnRow(detail: detail, column: $0, sources: sheet.sources, focus: focus) }
        }
    }
}

private struct ColumnRow: View {
    let detail: ComponentDetail
    let column: ComponentSheet.Column
    let sources: [String]
    let focus: Focus
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 12) {
                    name.frame(width: 150, alignment: .leading)
                    database.frame(minWidth: 140, maxWidth: 260)
                    supplier.frame(maxWidth: .infinity, alignment: .leading)
                }
                VStack(alignment: .leading, spacing: 6) { name; database; supplier }
            }
            if let proposal = column.proposal, proposal.disagrees { disagreement(proposal) }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain).accessibilityIdentifier("component-row-\(column.name)")
    }
    private var name: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(column.title).font(.callout.weight(.medium))
                if column.isKey { Image(systemName: "key.fill").font(.caption2).foregroundStyle(.secondary).accessibilityLabel("Key column") }
            }
            // A draft column the pick or Describe it filled: a suggestion the user reviews before Create.
            if let draft = detail.draft, let index = draft.column(column.name), draft.suggested.contains(index) {
                Text("Supplier suggestion · saved with \(draft.isAdding ? "Create" : "Save")").font(.caption2).foregroundStyle(Color.accentColor)
            }
        }
    }
    /// Multi mode: a column whose records differ shows an empty field with the placeholder Multiple; a typed value is written to every record.
    private var databaseText: String { column.value == .null || column.isMultiple ? "" : column.value.display }
    /// The database value, editable: Return or leaving the field commits one edit; an empty field writes NULL and reads "empty" in secondary color.
    private var database: some View {
        HStack(spacing: 6) {
            CommitField(id: "column-" + column.name, focus: focus, title: column.title, value: databaseText,
                        prompt: column.isMultiple ? "Multiple" : column.isDate ? "yyyy-mm-dd" : "empty", live: detail.isDraft, detail: detail, multiple: column.isMultiple) { text in
                await detail.setValue(text.isEmpty ? nil : text, column: column.name)
            }.accessibilityLabel(detail.isDraft ? "\(column.title) value" : "\(column.title) in database")
                .accessibilityValue(column.isMultiple ? "Multiple" : "")
            if column.isDate { datePicker }
        }.disabled(detail.isMulti && column.isKey)  // each record keeps its own key
    }
    /// A DATE column's picker: reads and writes `yyyy-mm-dd` through the field's commit path; the picked day is never shifted (one gregorian calendar both ways).
    private var datePicker: some View {
        let calendar = Calendar(identifier: .gregorian)
        let picked = Binding<Date>(
            get: {
                let parts = databaseText.split(separator: "-").compactMap { Int($0) }
                return parts.count == 3 ? calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) ?? Date() : Date()
            },
            set: { date in
                let day = calendar.dateComponents([.year, .month, .day], from: date)
                let text = String(format: "%04d-%02d-%02d", day.year ?? 0, day.month ?? 0, day.day ?? 0)
                Task { await detail.setValue(text, column: column.name) }
            })
        return DatePicker(column.title, selection: picked, displayedComponents: .date).labelsHidden().fixedSize()
            .accessibilityLabel("\(column.title) date picker").accessibilityIdentifier("column-date-" + column.name)
    }

    @ViewBuilder private var supplier: some View {
        if let proposal = column.proposal {
            VStack(alignment: .leading, spacing: 3) {
                toggle(proposal)
                HStack(spacing: 6) {
                    Text(stateText(proposal)).font(.caption).foregroundStyle(proposal.suggested ? SuggestionStyle.text(scheme) : proposal.state == .unconvertible ? .red : .secondary)
                    if let source = source(proposal) { Text("from " + source).font(.caption).foregroundStyle(.secondary) }
                }
                if let finding = detail.findings?[proposal.id] { FindingCaption(finding: finding) }
            }
        }
    }
    private func source(_ proposal: SupplierEnrichment.Row) -> String? { sources.indices.contains(proposal.source) ? sources[proposal.source] : nil }
    private func stateText(_ proposal: SupplierEnrichment.Row) -> String {
        if proposal.state == .unconvertible { return proposal.reason ?? "cannot be converted" }
        if proposal.disagrees { return "\(proposal.values.compactMap { $0 }.count) suppliers disagree" }
        if proposal.suggested { return "suggested" }
        if proposal.id == SupplierField.lifecycleChecked.rawValue, proposal.state != .same { return "checked today" }
        return switch proposal.state {
        case .different: "different"
        case .new: "new"
        case .same: "same"
        case .kept: "kept"
        case .notMapped: "not mapped"
        case .unconvertible: ""
        }
    }
    /// On = will write (blue fill); off keeps the current value; a suggestion is unticked with a dashed purple outline.
    private func toggle(_ proposal: SupplierEnrichment.Row) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6)
        let value = (proposal.disagrees ? "Suppliers disagree, " : "") + (proposal.writes ? "will write" : proposal.suggested ? "suggested, not selected" : "keeps current")
            + (detail.findings?[proposal.id].map { ", " + FindingCaption.text($0) } ?? "")
        return Button { detail.setTicked(!proposal.ticked, for: proposal.id) } label: {
            HStack(spacing: 6) {
                Image(systemName: proposal.writes ? "checkmark.square.fill" : "square").accessibilityHidden(true)
                Text(proposal.proposed.isEmpty ? "—" : proposal.proposed).lineLimit(2).multilineTextAlignment(.leading)
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .foregroundStyle(proposal.writes ? Color.white : Color.primary)
            .background(proposal.writes ? Color.accentColor : Color.clear, in: shape)
            .overlay { if !proposal.writes { shape.strokeBorder(proposal.suggested ? SuggestionStyle.outline : Color.secondary.opacity(0.5), style: StrokeStyle(lineWidth: 1.5, dash: proposal.suggested ? [4, 3] : [])) } }
            .contentShape(shape)
        }
        .buttonStyle(.plain).disabled(!proposal.tickable)
        .accessibilityLabel("\(column.title), database \(databaseText.isEmpty ? "empty" : databaseText), supplier \(proposal.proposed)" + (source(proposal).map { " from \($0)" } ?? ""))
        .accessibilityValue(value).accessibilityIdentifier("component-row-toggle-\(column.name)")
    }
    /// Q12: the radio list of a disagreement; the first provider is "first in your order".
    private func disagreement(_ proposal: SupplierEnrichment.Row) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Suppliers disagree · pick the one to use").font(.caption.weight(.semibold)).foregroundStyle(SuggestionStyle.text(scheme))
            Picker("Suppliers disagree, pick the one to use for \(column.title)", selection: Binding { proposal.source } set: { detail.pick($0, for: proposal.id) }) {
                ForEach(proposal.values.indices, id: \.self) { index in
                    let provider = sources.indices.contains(index) ? sources[index] : "Supplier \(index + 1)"
                    Text("\(provider) · \(proposal.values[index] ?? "no value")" + (index == 0 ? " · first in your order" : "")).tag(index)
                }
            }.labelsHidden().radioList().accessibilityIdentifier("component-row-pick-\(column.name)")
        }
        .padding(8).background(Color.purple.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(SuggestionStyle.outline, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
    }
}

// MARK: - 2. Attributes

private struct AttributesSection: View {
    let detail: ComponentDetail
    let sheet: ComponentSheet
    @State private var showAll = false
    @Environment(\.colorScheme) private var scheme
    private static let shownCount = 5
    var body: some View {
        let shown = showAll ? sheet.attributes : Array(sheet.attributes.prefix(Self.shownCount)), hidden = sheet.attributes.dropFirst(Self.shownCount)
        SheetSection(title: "Supplier attributes with no column", subtitle: "Store in: none, a new column, or any existing column.") {
            ForEach(shown) { row($0) }
            if !hidden.isEmpty {
                Button(showAll ? "Show fewer" : "Show \(hidden.count) more (\(hidden.prefix(3).map(\.proposal.title).joined(separator: ", "))\(hidden.count > 3 ? ", …" : ""))") { showAll.toggle() }
                    .buttonStyle(.plain).foregroundStyle(.tint).font(.callout).accessibilityIdentifier("component-attributes-more")
            }
        }
    }
    private func row(_ attribute: ComponentSheet.Attribute) -> some View {
        let proposal = attribute.proposal
        let current = proposal.column == nil ? "None" : proposal.column == attribute.newColumn ? "New column “\(proposal.column ?? "")”" : (proposal.column ?? "None")
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { name(proposal).frame(width: 220, alignment: .leading); store(attribute, current: current) }
            VStack(alignment: .leading, spacing: 4) { name(proposal); store(attribute, current: current) }
        }
        .padding(8)
        .overlay { if proposal.suggested { RoundedRectangle(cornerRadius: 6).strokeBorder(SuggestionStyle.outline, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3])) } }
        .accessibilityElement(children: .contain)
    }
    private func name(_ proposal: SupplierEnrichment.Row) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(proposal.title).font(.callout.weight(.medium))
            Text(proposal.proposed).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            if proposal.suggested { Text("suggested").font(.caption).foregroundStyle(SuggestionStyle.text(scheme)) }
        }
    }
    private func store(_ attribute: ComponentSheet.Attribute, current: String) -> some View {
        let id = attribute.proposal.id, column = attribute.proposal.column
        return Menu {
            Button { detail.setColumn(nil, for: id) } label: { if column == nil { Label("None", systemImage: "checkmark") } else { Text("None") } }
            if let split = attribute.splitColumns {
                Button { detail.splitRange(id) } label: { Text("Split into 2 new columns: “\(split.min)” and “\(split.max)”") }.accessibilityIdentifier("component-store-\(id)-split")
            }
            if let new = attribute.newColumn, !(attribute.isRange && detail.isSwiftiumConvention) {
                Button { detail.storeInNewColumn(id) } label: {
                    if column == new { Label("New column “\(new)”", systemImage: "checkmark") } else { Text("New column “\(new)”") }
                }
            }
            if attribute.isRange {
                Divider()
                Menu("Split into existing columns") {
                    Menu("Min into") { ForEach(sheet.storeIn, id: \.self) { name in Button(name) { detail.splitRange(id, into: (min: name, max: nil)) } } }
                    Menu("Max into") { ForEach(sheet.storeIn, id: \.self) { name in Button(name) { detail.splitRange(id, into: (min: nil, max: name)) } } }
                }
            }
            Divider()
            ForEach(sheet.storeIn, id: \.self) { name in
                Button { detail.setColumn(name, for: id) } label: { if column == name { Label(name, systemImage: "checkmark") } else { Text(name) } }
            }
        } label: { Text("Store in: " + current) }
            .fixedSize().accessibilityLabel("Store \(attribute.proposal.title) in").accessibilityValue(current).accessibilityIdentifier("component-store-\(id)")
    }
}

// MARK: - 3. Supplier links

private struct LinksSection: View {
    let model: CatalogViewModel
    let detail: ComponentDetail
    let sheet: ComponentSheet
    let focus: Focus
    @State private var adding = false
    @State private var name = ""
    @State private var number = ""
    var body: some View {
        SheetSection(title: "Supplier links", subtitle: detail.isMulti ? "Add adds the link to every record; remove takes it from every record that has it." : "Supplier n and Supplier Part Number n, in this order.") {
            ForEach(sheet.links) { row($0) }
            if sheet.links.isEmpty { Text("No supplier is linked.").font(.callout).foregroundStyle(.secondary) }
            if adding { form } else {
                Button { adding = true } label: { Label("Add a supplier link", systemImage: "plus") }.accessibilityIdentifier("component-link-add")
            }
            ForEach(sheet.unlinked) { unlinked($0) }
        }
    }
    private func row(_ link: ComponentSheet.Link) -> some View {
        HStack(spacing: 8) {
            Text("\(link.id + 1)").font(.callout.monospacedDigit()).foregroundStyle(.secondary).frame(width: 20)
            ComponentSupplierLabel(name: link.supplier).font(.callout.weight(.medium)).frame(minWidth: 90, alignment: .leading)
            if detail.isMulti {
                // Multi mode: a link is added to all or removed from the records that hold it; no number edit or order (each record has its own).
                Text(link.number.isEmpty ? "no part number" : link.number).font(.callout.monospaced()).frame(minWidth: 120, maxWidth: 240, alignment: .leading)
                if link.isMultiple { Text("not on every record").font(.caption).foregroundStyle(.secondary) }
                Spacer(minLength: 4)
            } else {
                CommitField(id: "link-\(link.id)", focus: focus, title: "\(link.supplier) part number", value: link.number, prompt: "part number", live: detail.isDraft, detail: detail) { text in await detail.setLinkNumber(link.id, text) }
                    .frame(minWidth: 120, maxWidth: 240)
                Text(link.entry?.stateText ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Spacer(minLength: 4)
                ComponentLinkHandle(detail: detail, link: link, count: sheet.links.count)
            }
            ComponentLinkButtons(model: model, detail: detail, link: link, count: sheet.links.count)
        }
        .accessibilityElement(children: .contain).accessibilityIdentifier("component-link-\(link.id + 1)")
    }
    /// A credentialed provider the record has no link to: dimmed; Add links the part number it found, if any.
    private func unlinked(_ entry: SupplierEntry) -> some View {
        HStack(spacing: 8) {
            ComponentSupplierLabel(name: entry.name).font(.callout)
            Text("not linked · " + entry.stateText).font(.caption)
            Spacer(minLength: 4)
            if let number = entry.part?.supplierPartNumber, !number.isEmpty {
                Button("Add") { Task { await detail.addLink(supplier: entry.name, number: number) } }.accessibilityLabel("Add a link to \(entry.name), part number \(number)")
            }
        }.foregroundStyle(.secondary)
    }
    private var form: some View {
        HStack(spacing: 8) {
            Menu("Provider") { ForEach(SupplierProvider.allCases, id: \.self) { provider in Button(provider.title) { name = provider.title } } }.fixedSize()
            TextField("Supplier", text: $name).textFieldStyle(.roundedBorder).focused(focus, equals: "link-add-supplier").frame(maxWidth: 160)
            TextField("Supplier part number", text: $number).textFieldStyle(.roundedBorder).focused(focus, equals: "link-add-number").frame(maxWidth: 220)
            Button("Add") {
                Task { if await detail.addLink(supplier: name.trimmingCharacters(in: .whitespaces), number: number.trimmingCharacters(in: .whitespaces)) { adding = false; name = ""; number = "" } }
            }.disabled(name.trimmingCharacters(in: .whitespaces).isEmpty).accessibilityIdentifier("component-link-add-confirm")
            Button("Cancel") { adding = false }
        }
    }
}

// MARK: - 4. Documents

/// The document kind menu (the component page's Documents section and the batch Add document sheet); the caller shows Other's text field.
struct DocumentKindPicker: View {
    @Binding var kind: DocumentKind
    let id: String
    var body: some View {
        Picker("Kind", selection: $kind) { ForEach(DocumentKind.allCases, id: \.self) { Text($0.title).tag($0) } }
            .labelsHidden().fixedSize().accessibilityLabel("Document kind").accessibilityIdentifier(id)
    }
}

private struct DocumentsSection: View {
    let model: CatalogViewModel
    let detail: ComponentDetail
    let sheet: ComponentSheet
    let focus: Focus
    @State private var adding = false
    @State private var kind = DocumentKind.datasheet
    @State private var other = ""
    @State private var url = ""
    @Environment(\.openURL) private var openURL
    var body: some View {
        SheetSection(title: "Documents") {
            ForEach(sheet.documents.filter(shown)) { row($0) }
            if adding { form } else {
                Button { adding = true } label: { Label("Add a document or link", systemImage: "plus") }.accessibilityIdentifier("component-document-add")
            }
        }
    }
    /// A web link opens as is, a file link through the catalog's granted folders (`CatalogViewModel.openDocument`, held while the catalog is open).
    private func open(_ link: String) {
        #if os(macOS)
        model.openDocument(link) { _ = NSWorkspace.shared.open($0) }
        #else
        model.openDocument(link) { openURL($0) }
        #endif
    }
    /// Free ComponentLink pairs (both cells empty) are not rows; the Datasheet row always is.
    private func shown(_ document: ComponentSheet.Document) -> Bool {
        if case .link = document.kind { return document.url != nil || document.description != nil }
        return true
    }
    private func row(_ document: ComponentSheet.Document) -> some View {
        HStack(spacing: 8) {
            switch document.kind {
            case .datasheet: Text("Datasheet").font(.callout.weight(.medium)).frame(width: 110, alignment: .leading)
            case let .link(n): linkFields(document, n)
            case .shared: Text(document.description ?? "Document").font(.callout.weight(.medium)).lineLimit(1).frame(width: 110, alignment: .leading)
            case let .suggested(provider): Text("\(provider.title) lists a datasheet link too:").font(.callout).foregroundStyle(.secondary).lineLimit(2).frame(width: 220, alignment: .leading)
            }
            if case .link = document.kind {} else if let url = document.url {
                Button(url) { open(url) }.buttonStyle(.plain).foregroundStyle(.tint).lineLimit(1).truncationMode(.middle)
                    .accessibilityLabel("Open \(document.description ?? "document") \(url)")
            } else { Text(document.isMultiple ? "Multiple" : "none").font(.callout).foregroundStyle(.secondary) }
            if case .shared = document.kind, document.isMultiple { Text("not on every record").font(.caption).foregroundStyle(.secondary) }
            if case .link = document.kind {} else { Spacer(minLength: 4) }
            switch document.kind {
            case .datasheet:
                if document.url != nil || document.isMultiple, let column = detail.datasheetColumn {
                    Button { Task { await detail.setValue(nil, column: column) } } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless).accessibilityLabel("Clear the datasheet")
                }
            case let .link(n):
                Button { Task { await detail.clearDocument(n) } } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless)
                    .accessibilityLabel("Remove \(document.description ?? "document \(n)")")
            case .shared:
                Button { Task { await detail.removeDocument(document) } } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless)
                    .accessibilityLabel("Remove \(document.description ?? "document") from every record")
            case let .suggested(provider):
                if let url = document.url { Button("Add") { Task { await detail.addSuggested(url: url, provider: provider) } }.accessibilityLabel("Add the \(provider.title) datasheet link") }
            }
        }
        .accessibilityElement(children: .contain).accessibilityIdentifier("component-document-" + { if case let .link(n) = document.kind { n } else { document.id } }())
    }
    /// A ComponentLink pair row: kind picker (Other shows its text), then the editable URL and an open button; each change writes that pair's cells at once.
    @ViewBuilder private func linkFields(_ document: ComponentSheet.Document, _ n: String) -> some View {
        let read = DocumentKind.read(document.description)
        DocumentKindPicker(kind: Binding(get: { read.kind }, set: { new in Task { await detail.setDocument(n, description: new.description(other: read.other)) } }), id: "component-document-kind-" + n)
        if read.kind == .other {
            CommitField(id: "document-other-" + n, focus: focus, title: "Description", value: read.other, prompt: "description", live: detail.isDraft, detail: detail) { await detail.setDocument(n, description: $0.trimmingCharacters(in: .whitespaces)) }
                .frame(maxWidth: 160)
        }
        CommitField(id: "document-url-" + n, focus: focus, title: "URL", value: document.url ?? "", prompt: "URL", live: detail.isDraft, detail: detail) { await detail.setDocument(n, url: $0.trimmingCharacters(in: .whitespaces)) }
            .accessibilityLabel("\(read.kind == .other ? read.other : read.kind.title) URL").accessibilityIdentifier("component-document-url-" + n)
        if let url = document.url, !url.isEmpty {
            Button { open(url) } label: { Image(systemName: "arrow.up.right.square") }.buttonStyle(.borderless).accessibilityLabel("Open \(url)")
        }
    }
    private var form: some View {
        HStack(spacing: 8) {
            DocumentKindPicker(kind: $kind, id: "component-document-add-kind")
            if kind == .other { TextField("Description", text: $other).textFieldStyle(.roundedBorder).focused(focus, equals: "document-add-description").frame(maxWidth: 200) }
            TextField("URL", text: $url).textFieldStyle(.roundedBorder).focused(focus, equals: "document-add-url").frame(maxWidth: 320)
            Button("Add") {
                Task { if await detail.addDocument(kind: kind, other: other, url: url.trimmingCharacters(in: .whitespaces)) { adding = false; kind = .datasheet; other = ""; url = "" } }
            }.disabled(url.trimmingCharacters(in: .whitespaces).isEmpty).accessibilityIdentifier("component-document-add-confirm")
            Button("Cancel") { adding = false }
        }
    }
}
