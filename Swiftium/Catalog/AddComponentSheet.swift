import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditorLibrary
import SwiftiumModel
import SwiftiumSession

/// Add Component (add-component plan S1): the first step of a new-record draft, shown in the record editor's sheet until a pick or Continue.
/// From a supplier: search, results marked against the whole table (In the library: Open, no Add; Similar: Add stays). A series: the same
/// search with Add series... as the row action, or a pasted list of part numbers. From scratch: Continue opens the
/// empty form. A pick fills the draft (`CatalogDraft.pick`) and the record editor (S2) takes over.
struct AddComponentSheet: View {
    @Bindable var add: AddComponent
    let draft: CatalogDraft
    let model: CatalogViewModel
    @FocusState private var queryFocused: Bool
    @State private var submitted = false
    @State private var pasting = false
    @State private var listText = ""
    private var lookup: SupplierLookup { add.lookup }

    var body: some View {
        ModalShell(icon: "plus", subtitle: draft.table.name) { Text("Add Component · \(draft.table.schema).\(draft.table.name)") } trailing: {
            HStack {
                if lookup.isLoading { ProgressView().controlSize(.small).accessibilityLabel("Searching") }
                sourcePicker
            }
        } content: {
            if add.source == .scratch { scratch } else if add.source == .series && pasting { pasteList } else { search }
        } footer: {
            Text(add.source == .scratch ? "Then: the New record form on \(draft.table.name)"
                 : add.source == .series ? "Return opens the series of the single exact match." : "Return adds the single exact match.")
                .font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button("Cancel") { model.cancelDraft() }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("add-component-cancel")
            if add.source == .scratch {
                Button("Continue") { add.lookup.cancel(); draft.addStep = nil }.buttonStyle(ModalButtonStyle(prominent: true)).keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("add-component-continue")
            }
        }
        .modalSizing(ModalLayout(minSize: CGSize(width: 360, height: 420), maxWidth: 980))
        .accessibilityIdentifier("add-component")
        .task { await lookup.load() }
        .task(id: lookup.results.map(\.manufacturerPartNumber)) {
            await model.markResults(add)
            // Return on a single typed result not in the library goes straight to the record editor (the series page on A series).
            // A search clears the results first: the flag waits for the answer.
            if submitted, !Task.isCancelled, let part = add.directPick { if add.source == .series { model.openSeries(.part(part)) } else { draft.pick(part) } }
            if !lookup.isLoading { submitted = false }
        }
        .onChange(of: lookup.choice) { if !lookup.query.isEmpty { lookup.search() } }
        .onDisappear { lookup.cancel() }
    }

    /// Segmented at regular width, a menu at compact width (plan 12).
    private var sourcePicker: some View { SourcePicker(add: add) }
    /// Reads the width `modalSizing` granted (it is nil in the struct that applies it).
    private struct SourcePicker: View {
        @Bindable var add: AddComponent
        @Environment(\.modalWidth) private var width
        @Environment(\.horizontalSizeClass) private var sizeClass
        var body: some View {
            let picker = Picker("Source", selection: $add.source) { ForEach(AddComponent.Source.allCases, id: \.self) { Text($0.title).tag($0) } }.labelsHidden()
            if sizeClass == .compact || (width ?? .infinity) < 600 {
                picker.pickerStyle(.menu).fixedSize().accessibilityIdentifier("add-component-source")
            } else {
                picker.pickerStyle(.segmented).fixedSize().accessibilityIdentifier("add-component-source")
            }
        }
    }

    private var scratch: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Opens an empty form. The manufacturer part number stays optional: a part without one is a generic part.")
                .font(.callout).foregroundStyle(.secondary)
            Spacer()
        }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A series from a list of part numbers (owner 2026-11-15): one per line or separated by commas, spaces; each is looked up on the series page.
    private var pasteList: some View {
        let count = ComponentSeries.lines(listText).lines.count
        return VStack(alignment: .leading, spacing: 8) {
            TextEditor(text: $listText).font(.body.monospaced()).frame(minHeight: 160).border(Color.secondary.opacity(0.3)).autocorrectionDisabled()
                .accessibilityLabel("Part numbers").accessibilityIdentifier("add-component-list")
            HStack {
                Text("\(count) part number\(count == 1 ? "" : "s")").font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("add-component-list-count")
                Spacer()
                Button("Find one part instead") { pasting = false }.accessibilityIdentifier("add-component-list-back")
                Button("Review \(count) part\(count == 1 ? "" : "s")") { model.openSeries(.list(listText)) }
                    .buttonStyle(.borderedProminent).disabled(count == 0).accessibilityIdentifier("add-component-list-review")
            }
        }.padding(10)
    }

    private var search: some View {
        VStack(spacing: 0) {
            HStack {
                TextField("MPN, DigiKey or Mouser number, keyword, or a DigiKey link", text: Bindable(lookup).query).textFieldStyle(.roundedBorder).autocorrectionDisabled()
                    .focused($queryFocused).onSubmit { submitted = true; lookup.search() }.accessibilityIdentifier("add-component-query")
                Picker("Supplier", selection: Bindable(lookup).choice) {
                    Text("All").tag(SupplierLookup.Choice.all)
                    ForEach(SupplierProvider.allCases, id: \.self) { provider in
                        let held = lookup.providers.contains(provider)
                        SupplierNameLabel(name: held ? provider.title : "\(provider.title) · Add a credential in Settings > Suppliers")
                            .tag(SupplierLookup.Choice.one(provider)).selectionDisabled(!held)
                    }
                }.labelsHidden().pickerStyle(.menu).fixedSize().accessibilityIdentifier("add-component-provider")
                Button("Search") { lookup.search() }.disabled(lookup.providers.isEmpty || lookup.query.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityIdentifier("add-component-search")
            }.padding(10)
            HStack {
                Text((add.source == .series ? "A member's MPN, or a series name and package. " : "") + "Only the typed keyword or part number is sent")
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer()
                if add.source == .series { Button("Paste a list…") { pasting = true }.buttonStyle(.borderless).font(.caption2).accessibilityIdentifier("add-component-paste-list") }
            }.padding(.horizontal, 10)
            if let message = lookup.message { Text(message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled).padding(10).frame(maxWidth: .infinity, alignment: .leading) }
            Divider().padding(.top, 6)
            if let query = lookup.searchedQuery, !query.isEmpty, !lookup.isLoading, lookup.results.isEmpty, lookup.message == nil {
                VStack(spacing: 8) {
                    Text("Nothing found for \u{201C}\(query)\u{201D}").font(.headline)
                    Button("Add from scratch instead") { add.source = .scratch }.accessibilityIdentifier("add-component-scratch-instead")
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // ponytail: up to 20 per provider in a plain list; a lazy list if the cap grows.
                List(Array(lookup.results.enumerated()), id: \.offset) { index, part in row(part, index) }.listStyle(.plain)
            }
        }
    }

    private func row(_ part: SupplierPart, _ index: Int) -> some View {
        let mark = add.marks[index], exact = mark?.exact.first, similar = mark?.similar.first
        return HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(part.manufacturerPartNumber).font(.body.monospaced()).fontWeight(.medium).lineLimit(1)
                    Text(part.manufacturer).foregroundStyle(.secondary).lineLimit(1)
                }
                if !part.description.isEmpty { Text(part.description).font(.callout).foregroundStyle(.secondary).lineLimit(2) }
                HStack(spacing: 6) {
                    SupplierNameLabel(name: part.provider.title)
                    if part.lifecycle != .unknown { LifecyclePill(lifecycle: part.lifecycle) }
                }.font(.caption2).foregroundStyle(.secondary)
                if let similar, exact == nil {
                    Text("\(similar.key): \(similar.mpn) and \(part.manufacturerPartNumber)").font(.caption2.monospaced()).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
            if let exact {
                Text("In the library · \(exact.key)").font(.caption).foregroundStyle(.secondary)
                Button("Open") { model.cancelDraft(); model.openComponent(exact.record) }.accessibilityIdentifier("add-component-open-\(index)")
            } else {
                if let similar { Text("Similar · \(similar.key)").font(.caption).foregroundStyle(.orange) }
                if add.source == .supplier {
                    Button("Add") { draft.pick(part) }.buttonStyle(.borderedProminent).accessibilityIdentifier("add-component-add-\(index)")
                }
                if add.source == .series {
                    Button("Add series…") { model.openSeries(.part(part)) }.buttonStyle(.borderedProminent).accessibilityIdentifier("add-component-series-\(index)")
                } else {
                    Button("Add series…") { model.openSeries(.part(part)) }.accessibilityIdentifier("add-component-series-\(index)")
                }
            }
        }
        .padding(.vertical, 2).accessibilityIdentifier("add-component-result-\(index)")
    }

}

/// The lifecycle as a tinted pill (Add Component rows and the series page).
struct LifecyclePill: View {
    let lifecycle: SupplierLifecycle
    var body: some View {
        let color: Color = switch lifecycle { case .active: .green; case .nrnd, .lastTimeBuy: .orange; case .obsolete: .red; case .unknown: .secondary }
        Text(lifecycle.rawValue).padding(.horizontal, 6).background(color.opacity(0.15), in: Capsule())
    }
}
