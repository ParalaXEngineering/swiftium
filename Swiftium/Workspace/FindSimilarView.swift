import ParalaXSwiftUI
import SwiftUI
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession
import SwiftiumEditorLibrary
import SwiftiumEditorSchematic
import SwiftiumEditorWorkspace

struct FindSimilarView: View {
    @Bindable var dialog: FindSimilarDialog
    let model: BoardViewModel
    var body: some View {
        ModalShell(icon: "sw.find-similar", subtitle: dialog.seed.match.kind) { Text("Find Similar Objects") } trailing: {
            Picker("Scope", selection: $dialog.scope) { ForEach(dialog.scopes, id: \.self) { Text($0.rawValue).tag($0) } }.fixedSize()
        } content: {
            VStack(alignment: .leading, spacing: 14) {
                ScrollView {
                    SimilarCriteriaView(dialog: dialog, showsScope: false)
                }.frame(minHeight: 160)
                HStack {
                    Text("\(dialog.matches.count) match\(dialog.matches.count == 1 ? "" : "es")").font(.headline).accessibilityIdentifier("find-similar-count")
                    if dialog.busy { ProgressView().controlSize(.small) }
                    Spacer()
                }
                HStack {
                    Toggle("Select matching", isOn: $dialog.select)
                    Toggle("Zoom to matching", isOn: $dialog.zoom)
                }
                HStack {
                    Toggle("Mask others", isOn: $dialog.mask)
                    Toggle("Clear existing selection", isOn: $dialog.clear)
                }
                Text("Ranges use mil or degrees. Wire widths: 0 Smallest, 1 Small, 2 Medium, 3 Large.")
                    .font(.caption).foregroundStyle(.secondary)
                if let message = dialog.message { Text(message).foregroundStyle(.red) }
                if !dialog.matches.isEmpty {
                    ScrollView {
                        LazyVStack(alignment: .leading) {
                            ForEach(Array(dialog.matches.enumerated()), id: \.offset) { _, match in
                                Button { model.jumpToSimilar(match, dialog: dialog) } label: {
                                    HStack { Text(match.name); Spacer(); Text(match.itemName ?? URL(filePath: match.path).lastPathComponent).foregroundStyle(.secondary) }
                                }.buttonStyle(.plain).padding(.vertical, 3)
                            }
                        }
                    }.frame(maxHeight: 130)
                }
            }
            .padding(20).background(Inspector.panel)
        } footer: {
            Spacer(minLength: 8)
            Button("Close") { model.findSimilar = nil }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction)
            Button("Run") { Task { await model.runFindSimilar(dialog) } }.buttonStyle(ModalButtonStyle(prominent: true))
                .keyboardShortcut(.defaultAction).disabled(dialog.busy || dialog.message != nil).accessibilityIdentifier("find-similar-run")
        }
        .font(.system(size: 12))
        .modalSizing(.form)
        .task(id: dialog.loadKey) { _ = await dialog.load(model) }
    }
}

struct SimilarCriteriaView: View {
    @Bindable var dialog: FindSimilarDialog
    var showsScope = true
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showsScope {
                Picker("Scope", selection: $dialog.scope) {
                    ForEach(dialog.scopes, id: \.self) { Text($0.rawValue).tag($0) }
                }
            }
            ForEach(SimilarCriteriaPresentation(dialog.rules).rows) { row in rule(row); Divider() }
        }
    }
    private func bound(_ i: Int, minimum: Bool) -> Binding<Double?> {
        let scale = dialog.seed.properties.first { $0.key == dialog.rules[i].key }?.kind == .length ? 10_000.0 : 1
        return Binding(get: { (minimum ? dialog.rules[i].minimum : dialog.rules[i].maximum).map { $0 / scale } }, set: { value in
            if minimum { dialog.rules[i].minimum = value.map { $0 * scale } }
            else { dialog.rules[i].maximum = value.map { $0 * scale } }
        })
    }
    private func rule(_ row: SimilarCriteriaPresentation.Row) -> some View {
        let i = row.id, key = dialog.rules[i].key
        let property = dialog.seed.properties.first { $0.key == key }, numeric = property.flatMap(FindSimilar.number) != nil
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(row.name).lineLimit(2).frame(width: 100, alignment: .leading).help(row.name)
                Group {
                    if let link = row.link { ParameterLinkValue(link: link).lineLimit(1).truncationMode(.middle) }
                    else { Text(property?.value ?? dialog.rules[i].value).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(property?.value ?? dialog.rules[i].value) }
                }.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                MatchModeControl(name: row.name, mode: $dialog.rules[i].mode, allowsRange: numeric)
                    .fixedSize().frame(width: 44).accessibilityIdentifier("find-similar-rule-" + key)
            }
            .contextMenu {
                if let description = row.description {
                    Menu("Link label matching") {
                        ForEach([FindSimilar.Mode.any, .same, .different], id: \.self) { mode in
                            Button(mode.rawValue.capitalized) { dialog.rules[description].mode = mode }
                        }
                    }
                }
            }
            if dialog.rules[i].mode == .range {
                HStack(spacing: 6) {
                    TextField("Min", value: bound(i, minimum: true), format: .number).accessibilityLabel(row.name + " minimum")
                    TextField("Max", value: bound(i, minimum: false), format: .number).accessibilityLabel(row.name + " maximum")
                }.padding(.leading, 106)
            }
        }.font(.system(size: 12))
    }
}
