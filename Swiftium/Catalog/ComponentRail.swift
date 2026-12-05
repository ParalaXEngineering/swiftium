import SwiftUI
import UniformTypeIdentifiers
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumModel
import SwiftiumSession

/// The component page's rail (plan 6a): identity, the symbol and footprint cards with their checks and Pins and pads, and the suppliers in order of trust.
struct ComponentRail: View {
    let model: CatalogViewModel
    let detail: ComponentDetail
    /// The one footprint card whose Pins and pads is open (its previews are the editor's two shared viewers).
    @State private var openPads: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            identity
            ComponentThumbnail(model: model, detail: detail)
            previews
            VStack(alignment: .leading, spacing: 10) {
                Text("Symbol and footprint").font(.headline).accessibilityAddTraits(.isHeader)
                ForEach(detail.slots) { card($0) }
            }
            suppliers
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain).accessibilityIdentifier("component-rail")
    }

    /// The symbol and the first resolved footprint, drawn under the thumbnail (owner 2026-11-22); they follow a new pick. An open Pins and pads
    /// shows its own footprint in the same shared viewers.
    private var previewSlot: ComponentDetail.Slot? {
        detail.slots.first { $0.id == openPads } ?? detail.slots.first { $0.kind == .footprint && $0.entry != nil } ?? detail.slots.first { $0.kind == .symbol }
    }
    private var previews: some View {
        let key = detail.slots.map { slot in slot.id + (slot.entry.map { "\($0.source.path)#\($0.index)" } ?? "") }.joined(separator: "|") + (openPads ?? "")
        return HStack(spacing: 8) {
            CatalogPreviewPane(model: model, title: "Symbol", viewer: model.symbolPreview, height: 150)
            CatalogPreviewPane(model: model, title: "Footprint", viewer: model.footprintPreview, height: 150)
        }
        .task(id: key) { model.previewComponent(previewSlot) }
    }

    @ViewBuilder private var identity: some View {
        if let identity = detail.identity {
            VStack(alignment: .leading, spacing: 4) {
                Text(identity.mpn ?? identity.key).font(.title2.weight(.semibold).monospaced()).textSelection(.enabled)
                if identity.mpn != nil, identity.mpn != identity.key { Text(identity.key).font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled) }
                if let manufacturer = identity.manufacturer { Text(manufacturer).font(.callout) }
                if let description = identity.description { Text(description).font(.callout).foregroundStyle(.secondary) }
            }.accessibilityElement(children: .combine).accessibilityIdentifier("component-identity")
        }
    }

    private func card(_ slot: ComponentDetail.Slot) -> some View {
        let isSymbol = slot.kind == .symbol, changeID = isSymbol ? "component-symbol-change" : slot.index == 1 ? "component-footprint-change" : "component-footprint-change-\(slot.index)"
        return VStack(alignment: .leading, spacing: 6) {
            // The name and the icon actions share one row (owner 2026-11-29, overriding "never squeeze the name" of 2026-11-22): the name is
            // middle-truncated and complete in its tooltip.
            HStack(spacing: 6) {
                // Multi mode: the records differ in this slot; Change… sets every record.
                Label(slot.isMultiple ? "Multiple" : slot.item ?? "None", icon: isSymbol ? "sw.library-symbol" : "sw.library-footprint").font(.callout.weight(.medium))
                    .lineLimit(1).truncationMode(.middle).help(slot.isMultiple ? "The records use different \(isSymbol ? "symbols" : "footprints")" : slot.item ?? "")
                Spacer(minLength: 0)
                if let entry = slot.entry {
                    EditLibraryItemButton(entry: entry, iconOnly: true)
                    DuplicateLibraryItemButton(entry: entry, resolver: detail.resolver, iconOnly: true)
                }
                Button { detail.openPicker(slot.kind, slot: slot.index) } label: { Label("Change…", systemImage: "arrow.left.arrow.right").labelStyle(.iconOnly) }
                    .help("Change the \(isSymbol ? "symbol" : "footprint")").disabled(!model.canEdit)
                    .accessibilityLabel("Change \(isSymbol ? "symbol" : slot.index == 1 ? "footprint" : "footprint \(slot.index)")")
                    .accessibilityIdentifier(changeID)
            }.buttonStyle(.borderless).controlSize(.small)
            if !slot.isMultiple, let library = slot.library, !library.isEmpty {
                Text(library).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(library)
            }
            if !slot.isMultiple {
                Text(status(slot)).font(.caption).foregroundStyle(.secondary)
                if let line = slot.line, let status = slot.status { checkLine(line, status) }
            }
            if !isSymbol { pinsAndPads(slot) }
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading).background(Inspector.field, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Inspector.separator))
        .accessibilityElement(children: .contain).accessibilityIdentifier(isSymbol ? "component-symbol" : "component-footprint-\(slot.index)")
    }
    private func status(_ slot: ComponentDetail.Slot) -> String {
        guard let resolution = slot.resolution else { return model.libraryRoot == nil ? "Grant the library folder to check" : "Checking the library…" }
        return switch resolution.status {
        case .found: "Found in the library"
        case .foundByFallback: "Found by file name"
        case .missing: "Not found in the library folder"
        case .ambiguous: "Several libraries match"
        case .outsideRoot: "Outside the library folder"
        case .unsupported: "Unsupported library file"
        case .invalid: "Invalid library path"
        case .limit: "Library limit reached"
        }
    }
    /// Text and symbol, never color alone.
    private func checkLine(_ line: String, _ status: CatalogCheckStatus) -> some View {
        let style: (icon: String, color: Color) = switch status {
        case .ok: ("checkmark.circle.fill", .green)
        case .review: ("exclamationmark.triangle.fill", .orange)
        case .error: ("xmark.octagon.fill", .red)
        }
        return Label { Text(line).font(.caption) } icon: { Image(systemName: style.icon).foregroundStyle(style.color) }
            .accessibilityLabel(line).accessibilityValue(status == .ok ? "passes" : status == .review ? "review" : "fails")
    }

    /// Q10: the pad matrix, the reasons and the two previews of the footprint's pair; the previews load when it opens.
    private func pinsAndPads(_ slot: ComponentDetail.Slot) -> some View {
        let open = Binding { openPads == slot.id } set: { on in
            openPads = on ? slot.id : (openPads == slot.id ? nil : openPads)
        }
        return DisclosureGroup("Pins and pads", isExpanded: open) {
            VStack(alignment: .leading, spacing: 8) {
                matrix(slot)
                ForEach(Array(slot.reasons.enumerated()), id: \.offset) { _, reason in Label(reason, systemImage: "info.circle").font(.caption).textSelection(.enabled) }
                ForEach(slot.pads.filter { $0.names.count > 1 }, id: \.pad) { pad in
                    Text("Pad \(pad.pad) has \(pad.names.count) different roles across symbols: \(pad.names.joined(separator: ", "))").font(.caption).foregroundStyle(.secondary)
                }
            }.padding(.top, 6)
        }
        .font(.callout).accessibilityIdentifier("component-pins-pads")
    }
    /// One line per pad: its pin names, "—" (highlighted) when no pin uses it; "not compared" when the pins were not read.
    @ViewBuilder private func matrix(_ slot: ComponentDetail.Slot) -> some View {
        if slot.matrix.isEmpty {
            Text("Pins and pads were not compared.").font(.caption).foregroundStyle(.secondary)
        } else {
            // ponytail: a fixed-height scroll keeps a BGA's hundreds of pads from stretching the rail; no search in the matrix.
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(slot.matrix, id: \.pad) { role in
                        let names = role.pins.map { $0.name.isEmpty ? $0.designator : $0.name }
                        HStack {
                            Text("Pad " + role.pad).frame(width: 70, alignment: .leading)
                            Text(names.isEmpty ? "no pin" : names.joined(separator: "/")).foregroundStyle(names.isEmpty ? Color.orange : Color.primary)
                            Spacer(minLength: 0)
                        }
                        .font(.caption.monospaced()).padding(.horizontal, 6).padding(.vertical, 2)
                        .background(names.isEmpty ? Color.orange.opacity(0.18) : Color.clear)
                        .accessibilityElement(children: .combine).accessibilityLabel("Pad \(role.pad): " + (names.isEmpty ? "no pin" : names.joined(separator: ", ")))
                    }
                }
            }.frame(maxHeight: 180).background(Inspector.panel, in: RoundedRectangle(cornerRadius: 6))
        }
    }

    @ViewBuilder private var suppliers: some View {
        let links = detail.sheet?.links ?? []
        VStack(alignment: .leading, spacing: 8) {
            Text("Suppliers · in order of trust").font(.headline).accessibilityAddTraits(.isHeader)
            if links.isEmpty { Text("No supplier is linked.").font(.callout).foregroundStyle(.secondary) }
            ForEach(links) { link in
                HStack(spacing: 6) {
                    ComponentSupplierLabel(name: link.supplier).font(.callout.weight(.medium))
                    VStack(alignment: .leading, spacing: 0) {
                        Text(link.number.isEmpty ? "no part number" : link.number).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                        Text("Supplier \(link.id + 1)").font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    if !detail.isMulti { ComponentLinkHandle(detail: detail, link: link, count: links.count) }
                    ComponentLinkButtons(model: model, detail: detail, link: link, count: links.count)
                }
                .accessibilityElement(children: .contain).accessibilityIdentifier("component-rail-link-\(link.id + 1)")
            }
            Text("Drag to reorder. A value comes from the first supplier in this list that has it, unless you pick another in its row.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The record's thumbnail (the Thumbnail column of the table, `ComponentDetail.thumbnailColumn`): the picture and Use supplier image, Choose file…, Clear.
/// The value is written as the supplier's URL or, from a file, as its `file://` URL.
// ponytail: another machine cannot open a file chosen here; a relative path needs the live catalog's stored format (unreadable on 2026-11-16).
struct ComponentThumbnail: View {
    let model: CatalogViewModel
    let detail: ComponentDetail
    @State private var choosing = false

    /// http(s) and file URLs as the table cells read them; a bare absolute path, else a path relative to the granted library folder.
    private func url(_ value: String) -> URL? {
        if let url = URL(string: value), ["http", "https", "file"].contains(url.scheme?.lowercased()) { return url }
        if value.hasPrefix("/") { return URL(fileURLWithPath: value) }
        return model.libraryRoot?.appendingPathComponent(value)
    }
    var body: some View {
        if detail.thumbnailColumn != nil {
            let multiple = detail.thumbnailColumn.map(detail.differs) ?? false, value = multiple ? nil : detail.thumbnail, photo = detail.supplierPhoto
            VStack(alignment: .leading, spacing: 6) {
                Group {
                    if let value, let url = url(value) {
                        AsyncImage(url: url) { phase in
                            if let image = phase.image { image.resizable().scaledToFit() } else { Text(value).font(.caption).lineLimit(1).truncationMode(.middle) }
                        }.accessibilityLabel("Thumbnail")
                    } else { Text(multiple ? "Multiple" : value == nil ? "No thumbnail" : value!).font(.callout).foregroundStyle(.secondary) }
                }
                .frame(maxWidth: .infinity, maxHeight: 96, alignment: .leading)
                HStack {
                    if let photo, !detail.isMulti { Button("Use supplier image") { Task { await detail.setThumbnail(photo) } }.accessibilityIdentifier("component-thumbnail-supplier") }
                    Button("Choose file…") { choosing = true }.accessibilityIdentifier("component-thumbnail-file")
                    Button("Clear") { Task { await detail.setThumbnail(nil) } }.disabled(value == nil && !multiple).accessibilityIdentifier("component-thumbnail-clear")
                }.controlSize(.small).disabled(!model.canEdit)
            }
            .fileImporter(isPresented: $choosing, allowedContentTypes: [.image]) { result in
                if case let .success(file) = result { Task { await detail.setThumbnail(file.absoluteString) } }
            }
            .accessibilityElement(children: .contain).accessibilityIdentifier("component-thumbnail")
        }
    }
}

/// A supplier name with its icon (`SupplierIcon`, else the generic `sw.supplier` asset).
struct ComponentSupplierLabel: View {
    let name: String
    var body: some View {
        Label { Text(name) } icon: { Image(SupplierIcon.asset(for: name) ?? "sw.supplier").accessibilityHidden(true) }
    }
}

extension SupplierEntry {
    /// The state of the supplier request as text (never color alone).
    var stateText: String {
        switch state {
        case .notAsked: "not asked"
        case .asked: "asking…"
        case .foundByNumber: "found by part number"
        case .foundByMPN: "found by MPN"
        case .candidates: "several candidates"
        case .notFound: "not found"
        case let .failed(reason): "failed: " + reason
        case .noAPI: "no API"
        }
    }
}

/// The drag handle of a supplier link: dragging it onto another link moves it there (`moveLink`). No animation is added, so Reduce Motion has nothing to turn off.
struct ComponentLinkHandle: View {
    let detail: ComponentDetail
    let link: ComponentSheet.Link
    let count: Int
    var body: some View {
        Image(systemName: "line.3.horizontal").foregroundStyle(.secondary).frame(width: 22, height: 22).contentShape(Rectangle())
            .draggable(String(link.id))
            .dropDestination(for: String.self) { items, _ in
                guard let from = items.first.flatMap(Int.init), from != link.id else { return false }
                Task { await detail.moveLink(from: from, to: link.id) }
                return true
            }
            .help("Drag to reorder")
            .accessibilityLabel("Reorder \(link.supplier)").accessibilityHint("Drag, or use Move up and Move down")
    }
}

/// Up, down and remove of a supplier link, and the same moves as VoiceOver actions.
struct ComponentLinkButtons: View {
    let model: CatalogViewModel
    let detail: ComponentDetail
    let link: ComponentSheet.Link
    let count: Int
    var body: some View {
        HStack(spacing: 2) {
            if !detail.isMulti {
                Button { up() } label: { Image(systemName: "arrow.up") }.disabled(link.id == 0)
                    .accessibilityLabel("Move \(link.supplier) up").accessibilityIdentifier("component-link-up-\(link.id + 1)")
                Button { down() } label: { Image(systemName: "arrow.down") }.disabled(link.id >= count - 1)
                    .accessibilityLabel("Move \(link.supplier) down").accessibilityIdentifier("component-link-down-\(link.id + 1)")
            }
            Button { Task { await detail.removeLink(at: link.id) } } label: { Image(systemName: "minus.circle") }
                .accessibilityLabel("Remove \(link.supplier)").accessibilityIdentifier("component-link-remove-\(link.id + 1)")
        }
        .buttonStyle(.borderless).disabled(!model.canEdit)
        .accessibilityAction(named: "Move up") { if !detail.isMulti, link.id > 0 { up() } }
        .accessibilityAction(named: "Move down") { if !detail.isMulti, link.id < count - 1 { down() } }
    }
    private func up() { Task { await detail.moveLink(from: link.id, to: link.id - 1) } }
    private func down() { Task { await detail.moveLink(from: link.id, to: link.id + 1) } }
}
