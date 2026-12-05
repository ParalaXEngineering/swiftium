import Foundation
import SwiftiumEditorLibrary
import ParalaXSwiftUI
import SwiftUI
import SwiftiumModel
import SwiftiumSession
import UniformTypeIdentifiers
import SwiftiumEditorWorkspace

struct OutputSettingsView: View {
    let model: OutputsModel
    let output: OutputsModel.Output
    @State private var originalJob: OutputJob?
    @State private var base: VersionToken?
    @State private var name: String
    @State private var variant: OutputVariantChoice
    @State private var settings: OutputGenerationSettings
    @State private var source: String
    @State private var columns: String
    @State private var error: String?
    @State private var saving = false
    @State private var choosing = false
    @State private var pickingTemplate = false
    @State private var templates: [URL] = []
    @State private var layerBoards: [GerberBoardLayers] = []
    @State private var layerError: String?
    @State private var loadingLayers = false
    @Environment(\.dismiss) private var dismiss

    /// The library templates offered in the BOM section (the enabled libraries' Templates folders).
    var loadTemplates: () async -> [URL] = { await LibrarySettingsModel.shared.templateFiles() }

    init(model: OutputsModel, output: OutputsModel.Output, job: OutputJob?, base: VersionToken? = nil) {
        self.model = model; self.output = output; _originalJob = State(initialValue: job)
        _base = State(initialValue: base ?? model.version)
        _name = State(initialValue: output.name)
        _variant = State(initialValue: .init(job?.groups.first.flatMap { g in g.outputs.first { $0.index == output.index }.map(g.ownVariant) } ?? ""))
        _settings = State(initialValue: output.settings)
        _columns = State(initialValue: output.settings.columns.joined(separator: ", "))
        _source = State(initialValue: output.configuration["DOCUMENTPATH"].flatMap { $0.isEmpty ? nil : $0 } ?? job?.groups.first?.outputs.first { $0.index == output.index }?.documentPath ?? "")
    }
    private var kind: OutputJobPlan.Generator? { OutputsModel.kind(output) }
    private var sources: [String] {
        let pcb = kind == .gerber || kind == .drill || kind == .pickPlace || kind == .assemblyDrawing || kind == .fabricationDrawing || kind == .step
        return model.project.references.filter { $0.kind == (pcb ? "pcbdoc" : "schdoc") && $0.status == .found }
            .compactMap { $0.candidates.first }.map { OutputGenerationSettings.relativePath(URL(filePath: $0), to: model.project.url) }
    }
    var body: some View {
        ModalShell(icon: "sw.parameters", subtitle: output.name.isEmpty ? "Output settings" : output.type + " settings") { Text(output.name.isEmpty ? output.type : output.name) } trailing: {} content: {
            Form {
                Section("Output") {
                    TextField("Name", text: $name).disabled(model.authoringIssue != nil)
                    Picker("Variant", selection: $variant) {
                        Text(OutputVariantChoice.inherit.title).tag(OutputVariantChoice.inherit)
                        Text(OutputVariantChoice.base.title).tag(OutputVariantChoice.base)
                        ForEach(model.project.variantNames, id: \.self) { Text(OutputVariantChoice.named($0).title).tag(OutputVariantChoice.named($0)) }
                    }
                }
                Section {
                    if kind == .bom || kind == .wirelist {
                        // A BOM's whole project is `[Project]` (Altium expects Project there).
                        let whole = kind == .bom ? "[Project]" : "[Project Physical Documents]"
                        Picker("Documents", selection: $source) {
                            Text("Whole project").tag(whole)
                            if source != whole { Text(source.isEmpty ? "Current source" : source == "[ActiveBOM Document]" ? "ActiveBOM document" : source).tag(source) }
                        }
                    } else {
                        Picker("Documents", selection: $source) {
                            Text("All project documents").tag("[Project Physical Documents]")
                            ForEach(sources, id: \.self) { Text($0).tag($0) }
                            if !sources.contains(source), source != "[Project Physical Documents]" { Text(source.isEmpty ? "Current source" : "Not found: " + source).tag(source) }
                        }
                    }
                } header: { Text("Source") } footer: {
                    if kind == .bom || kind == .wirelist { Text("Uses every schematic of the project.") }
                    else if !source.isEmpty, !source.hasPrefix("["), !sources.contains(source) {
                        Text("Stored path is not in this project: choose a document.").foregroundStyle(.orange)
                        // A stale (e.g. Windows) path whose file name is exactly one project member: one click picks it; Apply still confirms.
                        if let match = OutputGenerationSettings.repairedSource(source, in: sources) { Button("Use \(match)") { source = match }.accessibilityIdentifier("output-settings-source-repair") }
                    }
                }
                generation
                if kind == .gerber {
                    if loadingLayers { Section { ProgressView("Reading PCB layers…") } }
                    else {
                        GerberLayerSelectionView(boards: layerBoards, settings: $settings)
                        if let issue = layerIssue { Section { Text(issue).foregroundStyle(.red).textSelection(.enabled) } }
                    }
                }
                Section {
                    TextField("File name", text: $settings.filename, prompt: Text("Output-\(output.index)"))
                    LabeledContent("Folder") {
                        HStack {
                            Text(settings.folder.isEmpty ? "Job folders" : settings.folder).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                            Button("Choose…") { pickingTemplate = false; choosing = true }.accessibilityIdentifier("output-settings-folder")
                            if !settings.folder.isEmpty { Button("Clear") { settings.folder = "" } }
                        }.buttonStyle(.borderless)
                    }
                } header: { Text("File") } footer: {
                    Text(settings.folder.isEmpty ? "Written into the job's Files media folders (see the folder tree with no output selected)." : "Overrides the job's folders for this output only.")
                }
                if let error { Section { Text(error).foregroundStyle(.red).textSelection(.enabled) } }
                Section {
                    DisclosureGroup("Original settings") {
                        Text("Kept unchanged in the OutJob; Swiftium generates with the settings above.").font(.caption).foregroundStyle(.secondary)
                        ForEach(output.configuration.keys.sorted(), id: \.self) { key in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(key).font(.caption.weight(.semibold))
                                Text(output.configuration[key] ?? "").font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }.accessibilityIdentifier("output-settings-altium")
                }
            }
            .formStyle(.grouped)
            .task(id: source) { await loadLayers() }
            .task { if kind == .bom { templates = await loadTemplates() } }
            .fileImporter(isPresented: $choosing, allowedContentTypes: pickingTemplate ? [.item] : [.folder]) { result in
                do {
                    let url = try result.get()
                    if pickingTemplate, !["xlsx", "xltx"].contains(url.pathExtension.lowercased()) { throw CommandError.invalidArgument("Choose an .xlsx or .xltx workbook template") }
                    model.grantSettingsURL(url)
                    let path = OutputGenerationSettings.relativePath(url, to: model.project.url)
                    if pickingTemplate { settings.template = path; settings.bomFormat = .xlsx } else { settings.folder = path }
                } catch { self.error = String(describing: error) }
            }
        } footer: {
            Spacer(minLength: 8)
            Button("Cancel") { dismiss() }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction).disabled(saving)
            Button("Apply") {
                saving = true
                Task {
                    do {
                        settings.columns = columns.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                        try await model.applySettings(settings, source: source, output: output.index, original: originalJob, base: base, name: name, variant: variant)
                        dismiss()
                    } catch { self.error = String(describing: error) }
                    saving = false
                }
            }.buttonStyle(ModalButtonStyle(prominent: true))
                .disabled(saving || model.running || model.busy || kind == nil || kind == .gerber && (loadingLayers || layerIssue != nil)).accessibilityIdentifier("output-settings-apply")
        }.modalSizing(.form)
    }
    /// The stored template's file, nil when it is not a readable local workbook (a Windows path from Altium is never mapped).
    private func templateURL(_ path: String) -> URL? {
        guard let url = try? OutputGenerationSettings.path(path, relativeTo: model.project.url), FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }
    private var templateChoice: Binding<String> {
        Binding { settings.template } set: { path in
            settings.template = path
            guard !path.isEmpty else { return }
            settings.bomFormat = .xlsx
            if let url = templateURL(path) { model.grantSettingsURL(url) }
        }
    }
    @ViewBuilder private var templatePicker: some View {
        let listed = templates.map { OutputGenerationSettings.relativePath($0, to: model.project.url) }
        Picker("Excel template", selection: templateChoice) {
            Text("None").tag("")
            ForEach(Array(zip(templates, listed)), id: \.1) { Text($0.0.lastPathComponent).tag($0.1) }
            if !settings.template.isEmpty, !listed.contains(settings.template) {
                Text(templateURL(settings.template) == nil ? "Not found: " + settings.template : URL(filePath: settings.template).lastPathComponent).tag(settings.template)
            }
        }.accessibilityIdentifier("output-settings-template")
        Button("Choose Template File…") { pickingTemplate = true; choosing = true }.accessibilityIdentifier("output-settings-template-file")
        if !settings.template.isEmpty, templateURL(settings.template) == nil {
            Text("Not found: \(settings.template). Choose a template.").font(.caption).foregroundStyle(.orange)
        } else if settings.template.isEmpty, let altium = output.configuration["TEMPLATEFILENAME"], !altium.isEmpty {
            Text("Template not found: \(altium). Choose a template.").font(.caption).foregroundStyle(.orange).textSelection(.enabled)
        }
    }
    private var layerIssue: String? {
        if let layerError { return layerError }
        guard !layerBoards.isEmpty else { return "Choose a resolved PCB source to select its layers." }
        do { _ = try settings.resolvedGerberLayers(layerBoards, relativeTo: model.project.url); return nil }
        catch { return OutputsModel.readable(String(describing: error)) }
    }
    private func loadLayers() async {
        guard kind == .gerber else { return }
        loadingLayers = true; layerError = nil
        let requested = source
        do {
            guard let originalJob else { throw CommandError.invalidArgument("Reopen the output settings") }
            let plan = OutputJobPlan(job: originalJob, project: model.project, sourceOverrides: [output.index: requested])
            guard let draft = plan.outputs.first(where: { $0.index == output.index }) else { throw CommandError.invalidArgument("Missing output") }
            if case let .blocked(reason) = draft.support { throw CommandError.invalidArgument(reason) }
            let boards = try await model.project.gerberLayerCatalogue(sources: draft.sources.map(\.path))
            guard !Task.isCancelled, source == requested else { return }
            if let selected = settings.gerberLayers {
                settings.gerberLayers = try selected.map { .init(board: OutputGenerationSettings.relativePath(try OutputGenerationSettings.path($0.board, relativeTo: model.project.url), to: model.project.url), layers: $0.layers) }
            }
            layerBoards = boards; loadingLayers = false
        } catch {
            guard !Task.isCancelled, source == requested else { return }
            layerBoards = []; loadingLayers = false; layerError = OutputsModel.readable(String(describing: error))
        }
    }
    @ViewBuilder private var generation: some View {
        switch kind {
        case .bom?:
            Section {
                Picker("Format", selection: $settings.bomFormat) { Text("CSV").tag(OutputGenerationSettings.BOMFormat.csv); Text("Excel (.xlsx)").tag(OutputGenerationSettings.BOMFormat.xlsx) }
                    .onChange(of: settings.bomFormat) { if settings.bomFormat == .csv { settings.template = "" } }
                templatePicker
                Toggle("Fitted components only", isOn: $settings.fittedOnly)
                TextField("Columns", text: $columns, prompt: Text("All columns"))
            } header: { Text("Bill of Materials") } footer: {
                Text("Columns, comma separated: Quantity, Designators, Library Reference, Comment, Footprint, Fitted or a parameter name. A template's Column= header row sets the layout; Field=ProjectName, Field=VariantName and project parameters are filled.")
            }
        case .wirelist?:
            Section("Netlist") { Picker("Format", selection: $settings.netlist) { Text("Wire list").tag(OutputGenerationSettings.Netlist.wirelist); Text("JSON").tag(OutputGenerationSettings.Netlist.json) } }
        case .schematicPDF?:
            Section("Schematic PDF") { Toggle("One PDF per sheet", isOn: $settings.separateSheets) }
        case .gerber?, .drill?:
            Section("Fabrication") {
                LabeledContent("Format", value: kind == .gerber ? "Gerber X2 · mm 4:6" : "Excellon · mm 4:6")
                Toggle("Absolute board origin", isOn: $settings.absoluteOrigin)
                if kind == .gerber { Toggle("Include drill files", isOn: $settings.includeDrill) }
            }
        case .pickPlace?:
            Section("Pick and Place") {
                Picker("Units", selection: $settings.pickPlaceUnits) {
                    Text("Saved job setting").tag(String?.none)
                    Text("Millimetres").tag(String?.some("mm")); Text("Mils").tag(String?.some("mil"))
                }
                Picker("Flip Y", selection: $settings.pickPlaceYFlip) {
                    Text("Saved job setting").tag(Bool?.none); Text("Yes").tag(Bool?.some(true)); Text("No").tag(Bool?.some(false))
                }
                Picker("Variant descriptions", selection: $settings.pickPlaceVariations) {
                    Text("Saved job setting").tag(Bool?.none); Text("Yes").tag(Bool?.some(true)); Text("No").tag(Bool?.some(false))
                }
            }
        case .assemblyDrawing?:
            Section("Assembly drawing") { Text("One PDF per board: Top and Bottom (mirrored) pages with the board outline, component outlines, designators and title block.") }
        case .fabricationDrawing?:
            Section {
                TextField("Notes", text: Binding(get: { settings.fabNotes?.joined(separator: "\n") ?? "" },
                                                 set: { settings.fabNotes = $0.isEmpty ? nil : $0.components(separatedBy: "\n") }),
                          prompt: Text("Default notes"), axis: .vertical).lineLimit(3...12)
            } header: { Text("Fabrication drawing") } footer: {
                Text("One note per line; empty prints the default notes (material, thickness, copper, mask, finish, hole tolerances). The drawing also has the outline dimensions, drill symbols and table and the layer stack.")
            }
        case .step?:
            Section("STEP") { Text("One STEP file per board: the board body with its holes and every 3D body (its STEP model, else its extruded envelope). No copper or silkscreen; the job's export options Swiftium cannot apply are listed when it runs.") }
        case nil: Section { Text("This output type is not generated by Swiftium.") }
        }
    }
}
