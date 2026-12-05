import ParalaXSwiftUI
import SwiftUI
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumRender
import SwiftiumSession
import UniformTypeIdentifiers

/// The title block helper (start-page S5, mockup "Title block helper"): company, logo, sheet size, orientation, fields, font and
/// file name, with the template drawn live beside them from `SheetTemplateGenerator.schematic`. Save writes
/// `Templates/<name>.SchDot` and sets it as the template's sheet template (`ProjectTemplateViewModel.generateSheetTemplate`);
/// a refusal (name taken, logo too large) shows here and keeps the sheet open. Reopened from the page, it starts from the
/// manifest's `titleBlock` (the logo from its copy beside the template).
struct TitleBlockHelperSheet: View {
    let model: ProjectTemplateViewModel
    @State private var options = SheetTemplateGenerator.Options()
    @State private var fileName = "TitleBlock"
    @State private var logoName: String?
    @State private var choosing = false
    @State private var error: String?
    @State private var saving = false
    @Environment(\.dismiss) private var dismiss
    private static let labels: [SheetTemplateGenerator.Field: String] = [.title: "Title", .project: "Project", .revision: "Revision", .author: "Author", .checked: "Checked by",
                                                                       .date: "Date", .status: "Status", .variant: "Variant", .sheet: "Sheet N of M"]

    init(model: ProjectTemplateViewModel) {
        self.model = model
        // The generated template's own settings; an older manifest without them reads as the helper's defaults.
        guard let block = model.template?.schematic.titleBlock, let path = model.template?.schematic.sheetTemplate else { return }
        var options = SheetTemplateGenerator.Options(company: block.company, size: block.size ?? model.sheetTemplateReports.first(where: \.isDefault)?.size ?? .a4, landscape: block.landscape ?? true)
        if !block.fields.isEmpty { options.fields = block.fields.compactMap(SheetTemplateGenerator.Field.init(rawValue:)) }
        options.font = block.font.flatMap(SheetTemplateGenerator.Font.init(rawValue:)) ?? .timesNewRoman
        _options = State(initialValue: options)
        _fileName = State(initialValue: ((path as NSString).lastPathComponent as NSString).deletingPathExtension)
        _logoName = State(initialValue: block.logo.map { ($0 as NSString).lastPathComponent })
    }

    var body: some View {
        ModalShell(icon: "sw.schematic-sheet", subtitle: "Writes Templates/\(fileName).SchDot and sets it as the sheet template") { Text("Title block helper") } trailing: {} content: {
            HStack(spacing: 0) {
                ScrollView { form.padding(16) }.frame(width: 400)
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    // The block alone, fit to its own bounds (about real size at this width): the sheet's frame and zones left out.
                    Text("TITLE BLOCK").font(.system(size: 11, weight: .semibold)).foregroundStyle(Inspector.label)
                    SheetTemplatePreview(key: options, height: 110, blockOnly: true) { [options] in try SheetTemplateGenerator.schematic(options) }
                        .accessibilityIdentifier("title-block-zoom")
                    Text("WHOLE SHEET · \(options.size.rawValue) \(options.landscape ? "LANDSCAPE" : "PORTRAIT")").font(.system(size: 11, weight: .semibold)).foregroundStyle(Inspector.label)
                    SheetTemplatePreview(key: options, height: 250) { [options] in try SheetTemplateGenerator.schematic(options) }
                    Text("Fields are =Name special strings filled from the project parameters.").font(.system(size: 11.5)).foregroundStyle(Inspector.label)
                    Spacer(minLength: 0)
                }
                .padding(16).frame(maxWidth: .infinity, alignment: .topLeading).background(Inspector.field)
            }
        } footer: {
            if saving { ProgressView().controlSize(.small); Text("Writing \(fileName).SchDot…").font(.system(size: 12)).foregroundStyle(Inspector.label) }
            else if let error { Text(error).font(.system(size: 12)).foregroundStyle(.red).lineLimit(2).textSelection(.enabled).accessibilityIdentifier("title-block-error") }
            ModalCommitHints(confirm: "Save")
            Spacer(minLength: 8)
            Button("Cancel") { dismiss() }.buttonStyle(ModalButtonStyle()).keyboardShortcut(.cancelAction).disabled(saving).accessibilityIdentifier("title-block-cancel")
            Button("Save") { save() }.buttonStyle(ModalButtonStyle(prominent: true)).keyboardShortcut(.defaultAction)
                .disabled(saving || model.stackupBusy || fileName.isEmpty).accessibilityIdentifier("title-block-save")
        }
        .modalSizing(.wide)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.png, .jpeg, .bmp]) { result in chooseLogo(result) }
        .task { await loadLogo() }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 12) {
            row("Company") { TextField("Company", text: $options.company).labelsHidden().textFieldStyle(.roundedBorder).accessibilityIdentifier("title-block-company") }
            row("Logo") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Button("Choose…") { choosing = true }.accessibilityIdentifier("title-block-logo-choose")
                        Button("Clear") { options.logo = nil; logoName = nil }.disabled(options.logo == nil).accessibilityIdentifier("title-block-logo-clear")
                    }
                    Text(options.logo == nil ? "PNG, JPEG or BMP, up to 2 MB and \(SheetTemplateGenerator.logoPixelLimit) px" : "\(logoName ?? "Logo") · embedded in the sheet template")
                        .font(.system(size: 11)).foregroundStyle(Inspector.label)
                }
            }
            row("Sheet size") { InspectorPopup(title: "Sheet size", options: SchematicSheetSize.allCases.map(\.rawValue),
                                               selection: Binding { options.size.rawValue } set: { options.size = SchematicSheetSize(rawValue: $0) ?? options.size })
                .frame(width: 150).accessibilityIdentifier("title-block-size") }
            row("Orientation") { InspectorSegmented(title: "Orientation", options: ["Landscape", "Portrait"],
                                                    selection: Binding { options.landscape ? "Landscape" : "Portrait" } set: { options.landscape = $0 == "Landscape" })
                .frame(maxWidth: 240).accessibilityIdentifier("title-block-orientation") }
            row("Fields") {
                LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)], alignment: .leading, spacing: 6) {
                    ForEach(SheetTemplateGenerator.Field.allCases, id: \.self) { field in
                        // Sheet N of M is always drawn.
                        Toggle(Self.labels[field] ?? field.rawValue, isOn: Binding { field == .sheet || options.fields.contains(field) } set: { on in
                            options.fields.removeAll { $0 == field }
                            if on { options.fields.append(field) }
                        }).disabled(field == .sheet).accessibilityIdentifier("title-block-field-\(field.rawValue)")
                    }
                }
            }
            row("Font") { InspectorSegmented(title: "Font", options: ["Times New Roman", "System"],
                                             selection: Binding { options.font == .system ? "System" : "Times New Roman" } set: { options.font = $0 == "System" ? .system : .timesNewRoman })
                .frame(maxWidth: 260).accessibilityIdentifier("title-block-font") }
            row("File name") {
                HStack(spacing: 2) {
                    TextField("File name", text: $fileName).labelsHidden().textFieldStyle(.roundedBorder).font(.system(size: 12, design: .monospaced)).accessibilityIdentifier("title-block-name")
                    Text(".SchDot").font(.system(size: 12, design: .monospaced)).foregroundStyle(Inspector.label)
                }
            }
        }
        .font(.system(size: 12))
    }

    private func row<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(title).font(.system(size: 11.5)).foregroundStyle(Inspector.label).frame(width: 76, alignment: .trailing).padding(.top, 4)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// The reopened logo: the manifest's copy beside the template.
    private func loadLogo() async {
        guard options.logo == nil, let logo = model.template?.schematic.titleBlock?.logo else { return }
        let url = model.url.appending(path: logo)
        let data = await Task.detached { try? Data(contentsOf: url) }.value
        if options.logo == nil { options.logo = data }
    }

    /// The generator's own limits (bytes, pixels, format) refuse here, with its reason, before the image is kept.
    private func chooseLogo(_ result: Result<URL, any Error>) {
        do {
            let url = try result.get()
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let size = (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size <= SheetTemplateGenerator.logoByteLimit else { error = "\(url.lastPathComponent) is refused: \(size / 1024) KB. Use an image up to 2 MB and \(SheetTemplateGenerator.logoPixelLimit) px."; return }
            let data = try Data(contentsOf: url)
            var probe = options; probe.logo = data
            _ = try SheetTemplateGenerator.schematic(probe)
            options.logo = data; logoName = url.lastPathComponent; error = nil
        } catch { self.error = "\(error)" }
    }

    private func save() {
        // Same main-actor turn as the model's busy check, so the edit below cannot return early.
        guard !model.stackupBusy else { return }
        saving = true; error = nil
        Task {
            await model.generateSheetTemplate(options, fileName: fileName)
            saving = false
            if let refusal = model.sheetTemplateError { error = refusal } else { dismiss() }
        }
    }
}

/// A sheet template drawn at fit through the sheet scene (`SchematicSceneBuilder`, as the property modals' previews are):
/// built off the main actor after a short pause, so typing in the helper does not rebuild per key. A build failure shows its reason.
struct SheetTemplatePreview<Key: Equatable & Sendable>: View {
    let key: Key
    var height: CGFloat = 360
    /// Draws only the records the sheet holds (the generated block's lines, labels and logo), not the sheet record's frame and zones.
    var blockOnly = false
    let load: @Sendable () throws -> SwiftiumModel.Schematic
    @State private var drawn: (objects: [PCBSceneObject], paper: SceneColor)?
    @State private var failure: String?

    var body: some View {
        Group {
            if let failure { Text(failure).font(.system(size: 12)).foregroundStyle(.red).textSelection(.enabled).frame(maxWidth: .infinity, minHeight: height, alignment: .center) }
            else if let drawn { PropertyScenePreview(objects: drawn.objects, paper: drawn.paper, opacity: 1, label: "Sheet template preview", height: height) }
            else { ProgressView().frame(maxWidth: .infinity, minHeight: height) }
        }
        .task(id: key) {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            let theme = DisplaySettings.theme, load = load, blockOnly = blockOnly
            let result = await Task.detached { () -> Result<[PCBSceneObject], any Error> in
                Result {
                    let sheet = try load(), objects = SchematicSceneBuilder.build(sheet, theme: theme).objects
                    return blockOnly ? objects.filter { $0.identity.schematic != sheet.drawingOrder.first } : objects
                }
            }.value
            guard !Task.isCancelled else { return }
            switch result {
            case .success(let objects): drawn = (objects, theme.paper); failure = nil
            case .failure(let error): failure = "\(error)"
            }
        }
    }
}
