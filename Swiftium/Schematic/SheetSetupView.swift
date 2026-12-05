import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditorWorkspace
import SwiftiumEditor
import UniformTypeIdentifiers
import SwiftiumModel
import SwiftiumSession
import SwiftiumEditorSchematic

/// Sheet Properties in the J5 Inspector look (QM-U5), with the same commands and history as the canvas and CLI: Page (standard
/// size and orientation), Template and the sheet's parameters. Done applies everything as one edit; Cancel keeps nothing (a
/// chosen or removed template waits for Done too).
struct SheetSetupView: View {
    @Bindable var viewer: SheetViewer
    @State private var draft: SheetSetupDraft?
    @State private var choosingTemplate = false
    @State private var adding = ""
    @Environment(\.dismiss) private var dismiss
    init(viewer: SheetViewer) {
        _viewer = Bindable(viewer)
        _draft = State(initialValue: viewer.document.map { SheetSetupDraft(sheet: $0, base: viewer.setupVersion, unit: viewer.unit) })
    }
    var body: some View {
        Group { if let draft { form(draft) } else { Inspector.panel } }
        .font(.system(size: 12))
        #if os(macOS)
        .controlSize(.small)
        #endif
        .modalSizing(.form)
        .interactiveDismissDisabled(draft.map { !$0.edits.isEmpty || $0.isLoadingTemplate } ?? false)
        .task { if draft == nil, let sheet = viewer.document { draft = SheetSetupDraft(sheet: sheet, base: viewer.setupVersion, unit: viewer.unit) } }
        // A load still running when the modal goes never lands in a later one.
        .onDisappear { draft?.cancelLoads() }
        .templatePicker(isPresented: $choosingTemplate) { access in
            guard let draft else { return }
            let url = access.url, sheet = URL(filePath: viewer.tab.path), project = viewer.templateProjectFolder
            Task {
                do { try await draft.chooseTemplate(named: url.lastPathComponent, access: access) { try SchematicEdit.template(contentsOf: url, relativeTo: sheet, projectFolder: project) } }
                catch { viewer.error = String(describing: error) }
            }
        } failed: { viewer.error = String(describing: $0) }
    }
    @ViewBuilder private func form(_ draft: SheetSetupDraft) -> some View {
        ModalShell(icon: "sw.schematic-sheet", subtitle: summary(draft)) { Text("Sheet Properties") } trailing: {} content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    InspectorSection(title: "Page") {
                        let custom = draft.options.useCustom
                        InspectorLabeled(label: "Size") {
                            InspectorPopup(title: "Standard size", options: SchematicSheetSize.allCases.map(\.rawValue),
                                           selection: Binding(get: { draft.size.rawValue }, set: { draft.size = SchematicSheetSize(rawValue: $0) ?? draft.size }))
                                .frame(width: 150).accessibilityIdentifier("sheet-size")
                            Text(dimensions(draft)).font(.system(size: 11).monospacedDigit()).foregroundStyle(Inspector.label)
                        }.disabled(custom).opacity(custom ? 0.5 : 1)
                        // A custom sheet keeps its width and height as typed (no orientation swap, format 12 §5.2.2).
                        InspectorLabeled(label: "Orientation") {
                            InspectorSegmented(title: "Orientation", options: ["Landscape", "Portrait"],
                                               selection: Binding(get: { draft.portrait ? "Portrait" : "Landscape" }, set: { draft.portrait = $0 == "Portrait" }))
                                .frame(maxWidth: 240).accessibilityIdentifier("sheet-orientation")
                        }.disabled(custom).opacity(custom ? 0.5 : 1)
                        InspectorLabeled(label: "Custom") {
                            Toggle("Use custom size", isOn: option(draft, \.useCustom)).toggleStyle(InspectorCheckboxStyle()).accessibilityIdentifier("sheet-custom")
                        }
                        // Margin and zones belong to custom sheets; a standard size uses its own (Altium's style table).
                        Group {
                            InspectorLabeled(label: "Dimensions") {
                                length(draft, "Width", \.width, prefix: "W", id: "sheet-custom-width").frame(width: 160)
                                length(draft, "Height", \.height, prefix: "H", id: "sheet-custom-height").frame(width: 160)
                            }
                            InspectorLabeled(label: "Margin") { length(draft, "Margin", \.margin, id: "sheet-margin").frame(width: 120) }
                            InspectorLabeled(label: "Zones") {
                                field("X zones", option(draft, \.xZones), prefix: "X", id: "sheet-x-zones")
                                field("Y zones", option(draft, \.yZones), prefix: "Y", id: "sheet-y-zones")
                            }
                        }.disabled(!custom).opacity(custom ? 1 : 0.5)
                        if let problem = draft.optionEdit.problem {
                            Text(problem).font(.system(size: 10.5)).foregroundStyle(.red).accessibilityIdentifier("sheet-options-problem")
                        }
                    }
                    InspectorSection(title: "Template") {
                        InspectorLabeled(label: "Template") {
                            Text(draft.isLoadingTemplate ? "Loading…" : draft.pendingTemplate?.name ?? templateName).foregroundStyle(Inspector.text).lineLimit(1).truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        InspectorLabeled(label: "") {
                            Button("Choose…") { choosingTemplate = true }.accessibilityIdentifier("sheet-template-choose")
                            Button("Remove") { draft.removeTemplate() }.disabled(!draft.isLoadingTemplate && (draft.pendingTemplate?.name ?? templateName) == "None")
                                .accessibilityIdentifier("sheet-template-remove")
                        }
                    }
                    InspectorSection(title: "Border and Title Block") {
                        InspectorLabeled(label: "Border") {
                            Toggle("Show border", isOn: option(draft, \.borderOn)).toggleStyle(InspectorCheckboxStyle()).accessibilityIdentifier("sheet-border")
                        }
                        InspectorLabeled(label: "Title block") {
                            Toggle("Show", isOn: option(draft, \.titleBlockOn)).toggleStyle(InspectorCheckboxStyle()).accessibilityIdentifier("sheet-title-block")
                            InspectorSegmented(title: "Title block style", options: SheetOptionValues.titleBlockStyles, selection: style(draft, \.titleBlockStyle, SheetOptionValues.titleBlockStyles))
                                .frame(maxWidth: 180).disabled(!draft.options.titleBlockOn).opacity(draft.options.titleBlockOn ? 1 : 0.5).accessibilityIdentifier("sheet-title-block-style")
                        }
                        InspectorLabeled(label: "Reference zones") {
                            Toggle("Show", isOn: option(draft, \.referenceZonesOn)).toggleStyle(InspectorCheckboxStyle()).accessibilityIdentifier("sheet-reference-zones")
                            InspectorSegmented(title: "Reference zone style", options: SheetOptionValues.zoneStyles, selection: style(draft, \.referenceZoneStyle, SheetOptionValues.zoneStyles))
                                .frame(maxWidth: 180).disabled(!draft.options.referenceZonesOn).opacity(draft.options.referenceZonesOn ? 1 : 0.5).accessibilityIdentifier("sheet-reference-zone-style")
                        }
                        InspectorLabeled(label: "Template") {
                            Toggle("Show template graphics", isOn: option(draft, \.showTemplateGraphics)).toggleStyle(InspectorCheckboxStyle()).accessibilityIdentifier("sheet-template-graphics")
                        }
                    }
                    InspectorSection(title: "Colors") {
                        InspectorLabeled(label: "Sheet") { color(draft, "Sheet color", \.sheetColor, id: "sheet-color") }
                        InspectorLabeled(label: "Border") { color(draft, "Border color", \.borderColor, id: "sheet-border-color") }
                    }
                    InspectorSection(title: "Units") {
                        InspectorLabeled(label: "Display unit") {
                            InspectorPopup(title: "Display unit", options: SheetOptionValues.units, selection: style(draft, \.displayUnit, SheetOptionValues.units))
                                .frame(width: 150).accessibilityIdentifier("sheet-display-unit")
                        }
                    }
                    InspectorSection(title: "Parameters", note: "\(draft.parameters.count)") {
                        InspectorTable(columns: [("Name", 150), ("Value", nil)],
                                       remove: { if let name = draft.selected { draft.removeParameter(name) } }, canRemove: draft.selected.map(draft.canRemove) == true,
                                       removeTitle: "Remove Parameter", removeID: "sheet-parameter-remove") {
                            ForEach(Array(draft.parameters.keys.sorted().enumerated()), id: \.element) { n, name in
                                InspectorTableRow(index: n, selected: draft.selected == name) {
                                    Text(name).lineLimit(1).truncationMode(.middle).padding(.horizontal, 8).frame(width: 150, alignment: .leading)
                                    TextField(name, text: Binding(get: { draft.parameters[name] ?? "" }, set: { draft.parameters[name] = $0 }), prompt: Text("—"))
                                        .textFieldStyle(.plain).autocorrectionDisabled().padding(.horizontal, 8).accessibilityIdentifier("sheet-parameter-" + name)
                                }.contentShape(Rectangle()).simultaneousGesture(TapGesture().onEnded { draft.selected = name })
                            }
                        }
                        InspectorLabeled(label: "New") {
                            InspectorBox { TextField("Parameter name", text: $adding).textFieldStyle(.plain).autocorrectionDisabled().onSubmit { add(draft) } }
                            Button("Add") { add(draft) }.disabled(adding.trimmingCharacters(in: .whitespaces).isEmpty || draft.parameters[adding] != nil)
                                .accessibilityIdentifier("sheet-parameter-add")
                        }
                        Text("Title-block strings (=Title, =Revision, ...) show these values. An empty value is stored as empty; removing a stored parameter lets the project parameter of that name show again.")
                            .font(.system(size: 10.5)).foregroundStyle(Inspector.label)
                    }
                    if let error = viewer.error {
                        Text(error).font(.system(size: 11)).foregroundStyle(.red).textSelection(.enabled).padding(12)
                    }
                }
                .accessibilityElement(children: .contain).accessibilityIdentifier("sheet-properties-fields")
            }
            .background(Inspector.panel)
        } footer: {
            ModalCommitHints()
            Spacer(minLength: 8)
            Button("Cancel", role: .cancel) { dismiss() }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction)
            // A template still loading would otherwise be dropped (or land after Done).
            Button("Done") { apply(draft) }.buttonStyle(ModalButtonStyle(prominent: true)).keyboardShortcut(.defaultAction)
                .disabled(draft.isLoadingTemplate || draft.optionEdit.problem != nil).accessibilityIdentifier("sheet-done")
        }
    }
    private func apply(_ draft: SheetSetupDraft) {
        let edits = draft.edits
        guard !edits.isEmpty else { dismiss(); return }
        Task {
            let access = draft.pendingTemplate?.access
            defer { withExtendedLifetime(access) {} }
            if await viewer.perform(edits, base: draft.base, label: "Sheet properties") { dismiss() }
        }
    }
    private func option<T>(_ draft: SheetSetupDraft, _ path: WritableKeyPath<SheetOptionValues, T>) -> Binding<T> {
        Binding(get: { draft.options[keyPath: path] }, set: { draft.options[keyPath: path] = $0 })
    }
    /// A native enum value as one of its option names.
    private func style(_ draft: SheetSetupDraft, _ path: WritableKeyPath<SheetOptionValues, Int>, _ names: [String]) -> Binding<String> {
        Binding(get: { names.indices.contains(draft.options[keyPath: path]) ? names[draft.options[keyPath: path]] : "—" },
                set: { if let i = names.firstIndex(of: $0) { draft.options[keyPath: path] = i } })
    }
    /// A length as the other modals' Location rows: the value leading, the sheet's unit grey on the right.
    private func length(_ draft: SheetSetupDraft, _ title: String, _ path: WritableKeyPath<SheetOptionValues, String>, prefix: String? = nil, id: String) -> some View {
        InspectorBox(prefix: prefix, suffix: draft.unit.rawValue) {
            TextField(title, text: FootprintEditor.unitless(option(draft, path), draft.unit), prompt: Text("—")).labelsHidden().textFieldStyle(.plain)
                .autocorrectionDisabled().numericKeyboard().accessibilityLabel(title).accessibilityIdentifier(id)
        }
    }
    private func field(_ title: String, _ text: Binding<String>, prefix: String, id: String) -> some View {
        InspectorBox(prefix: prefix) {
            TextField(title, text: text, prompt: Text("—")).labelsHidden().textFieldStyle(.plain).autocorrectionDisabled().numericKeyboard()
                .accessibilityLabel(title).accessibilityIdentifier(id)
        }.frame(width: 90)
    }
    /// The colour well and hex field of the other inspectors.
    @ViewBuilder private func color(_ draft: SheetSetupDraft, _ title: String, _ path: WritableKeyPath<SheetOptionValues, String>, id: String) -> some View {
        InspectorSwatch(title: title, hex: option(draft, path), mixed: draft.options[keyPath: path].isEmpty)
        InspectorBox { TextField("Hex color", text: option(draft, path), prompt: Text("—")).labelsHidden().textFieldStyle(.plain).autocorrectionDisabled().accessibilityLabel(title).accessibilityIdentifier(id) }
            .frame(width: 80)
    }
    private func add(_ draft: SheetSetupDraft) {
        let name = adding.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, draft.parameters[name] == nil else { return }
        draft.parameters[name] = ""; adding = ""
    }
    private func summary(_ draft: SheetSetupDraft) -> String {
        ([URL(filePath: viewer.tab.path).lastPathComponent] + (draft.options.useCustom ? ["Custom"] : [draft.size.rawValue, draft.portrait ? "Portrait" : "Landscape"]))
            .joined(separator: " · ")
    }
    /// The standard size in the sheet's unit.
    private func dimensions(_ draft: SheetSetupDraft) -> String {
        let d = draft.size.dimensions, (w, h) = draft.portrait ? (d.height, d.width) : (d.width, d.height)
        return PropertyFormat.length(w, viewer.unit) + " × " + PropertyFormat.length(h, viewer.unit)
    }
    private var templateName: String { viewer.document?.drawingOrder.first.flatMap { viewer.document?.nodes[$0]?.properties["TEMPLATEFILENAME"] } ?? "None" }
    static func changed(_ values: [String:String], from baseline: [String:String]) -> [String:String] {
        values.filter { baseline[$0.key] != $0.value && !(baseline[$0.key] == nil && $0.value.isEmpty) }
    }
    /// A sheet's (or template's) standard size and orientation, from its sheet record.
    static func page(_ sheet: Schematic) -> (size: SchematicSheetSize, portrait: Bool)? {
        guard let root = sheet.drawingOrder.first, let node = sheet.nodes[root] else { return nil }
        let style = Int(node.properties["SHEETSTYLE"] ?? "0") ?? 0
        return (SchematicSheetSize.allCases.indices.contains(style) ? SchematicSheetSize.allCases[style] : .a4, node.properties["WORKSPACEORIENTATION"] == "1")
    }
    static func values(_ sheet: Schematic) -> [String:String] {
        guard let root = sheet.drawingOrder.first else { return [:] }
        var values = Dictionary(uniqueKeysWithValues: ["Title","Revision","DocumentNumber","DrawnBy","Date","CheckedBy","ApprovedBy","CompanyName","SheetNumber","SheetTotal"].map { ($0, "") })
        for id in sheet.drawingOrder {
            guard let node = sheet.nodes[id] else { continue }
            if node.parent == root, node.record == .parameter, let name = node.properties["NAME"], case let .text(value) = node.content { let key = values.keys.first { $0.caseInsensitiveCompare(name) == .orderedSame } ?? name; values[key] = value }
            if case let .text(text) = node.content, text.hasPrefix("=") {
                let name = String(text.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
                let builtins: Set<String> = ["CURRENTDATE","CURRENTTIME","DOCUMENTNAME","VARIANTNAME"]
                if !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }), !builtins.contains(name.uppercased()), !values.keys.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { values[name] = "" }
            }
        }
        return values
    }
}
