import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession
import UniformTypeIdentifiers

struct OutputStructureView: View {
    let model: OutputsModel
    @State private var draft: OutputJobDraft?
    @State private var editor: OutputStructurePage?
    @State private var working = false
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss
    private var group: OutputJob.Group? { draft?.job.groups.first }
    var body: some View {
        ModalShell(icon: "sw.run-output-job", subtitle: "Groups, outputs and media") { Text("Output Job Structure") } trailing: {} content: {
            Form {
                if let group {
                    Section("Output group") {
                        LabeledContent("Name", value: group.name)
                        LabeledContent("Description", value: group.description ?? "")
                        LabeledContent("Default variant", value: group.variantName.isEmpty || group.variantName == "[No Variations]" ? OutputVariantChoice.base.title : OutputVariantChoice.named(group.variantName).title)
                        LabeledContent("Target medium", value: group.targetMedium)
                        Button("Group Settings…") { editor = .group }
                    }
                    Section {
                        ForEach(group.outputs) { output in
                            HStack {
                                Button("\(output.index). \(output.name) · \(output.type)") { editor = .output(output.index) }
                                Spacer()
                                orderButtons(index: output.index, count: group.outputs.count) { destination in await change([.moveOutput(output: output.index, to: destination)]) }
                                Button("Delete", role: .destructive) { Task { await change([.deleteOutput(output.index)]) } }
                            }.disabled(OutputJobGenerator(rawValue: output.type) == nil)
                        }
                        Button("Add Output…") { editor = .output(nil) }
                    } header: { Text("Output definition order") } footer: {
                        Text("Definitions determine default filenames such as Output-1. Reordering or deleting renumbers them. Old generated files remain on disk; choose a fresh output folder after changing definitions.")
                    }
                    Section {
                        ForEach(group.media) { medium in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Button("\(medium.index). \(medium.name) · \(medium.type)") { editor = .medium(medium.index) }
                                    Spacer()
                                    orderButtons(index: medium.index, count: group.media.count) { destination in await change([.moveMedium(medium: medium.index, to: destination)]) }
                                    Button("Delete", role: .destructive) { Task { await change([.deleteMedium(medium.index)]) } }
                                }.disabled(medium.type != "GeneratedFiles")
                                Text(linkedOutputs(medium.index, in: group).map { "\($0.index). \($0.name)" }.joined(separator: " → ")).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Button("Add Files Medium…") { editor = .medium(nil) }
                    } header: { Text("Destination media and generation order") } footer: {
                        Text("Each Files medium has its own ordered output links. This order is independent of definition order. Other native medium kinds remain read only.")
                    }
                } else if error == nil { ProgressView("Preparing output job…") }
                if let error { Section { Text(error).foregroundStyle(.red).textSelection(.enabled) } }
            }
            .formStyle(.grouped).buttonStyle(.borderless).disabled(working)
            .sheet(item: $editor) { page in
                if let draft, let group {
                    OutputDefinitionForm(page: page, group: group, job: draft.job, sources: draft.sources, project: model.project, grant: model.grantSettingsURL) { edits in
                        if await change(edits) { editor = nil; return nil }
                        return error ?? "Could not update the draft"
                    }
                }
            }
            .task {
                guard draft == nil else { return }
                do { draft = try await model.structureDraft() }
                catch { self.error = OutputsModel.readable(String(describing: error)) }
            }
        } footer: {
            Spacer(minLength: 8)
            Button("Cancel") { dismiss() }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction).disabled(working)
            Button("Apply") {
                guard let draft, !working else { return }; working = true
                Task {
                    do { try await model.applyStructure(draft); dismiss() }
                    catch { self.error = OutputsModel.readable(String(describing: error)) }
                    working = false
                }
            }.buttonStyle(ModalButtonStyle(prominent: true)).disabled(working || draft?.commands.isEmpty != false || model.busy)
        }.modalSizing(.wide)
    }
    @ViewBuilder private func orderButtons(index: Int, count: Int, move: @escaping (Int) async -> Void) -> some View {
        Button { Task { await move(index - 1) } } label: { Image(systemName: "arrow.up") }.disabled(index == 1).accessibilityLabel("Move up")
        Button { Task { await move(index + 1) } } label: { Image(systemName: "arrow.down") }.disabled(index == count).accessibilityLabel("Move down")
    }
    @discardableResult private func change(_ edits: [OutputJobEdit]) async -> Bool {
        guard !working, let draft else { return false }
        working = true; defer { working = false }
        do { self.draft = try await draft.applying(edits, variantNames: model.project.variantNames); error = nil; return true }
        catch { self.error = OutputsModel.readable(String(describing: error)); return false }
    }
}

private func linkedOutputs(_ medium: Int, in group: OutputJob.Group) -> [OutputJob.Output] {
    group.outputs.filter { ($0.mediumPositions?[medium] ?? 0) > 0 }.sorted { ($0.mediumPositions?[medium] ?? 0) < ($1.mediumPositions?[medium] ?? 0) }
}

struct OutputDefinitionForm: View {
    let page: OutputStructurePage
    let group: OutputJob.Group
    let project: ProjectSession
    let grant: (URL) -> Void
    let apply: ([OutputJobEdit]) async -> String?
    private let confirmTitle: String
    private let originalOutput: OutputJob.Output?
    private let originalSource: String
    @State private var name: String
    @State private var description: String
    @State private var generator: OutputJobGenerator
    @State private var source: String
    @State private var variant: OutputVariantChoice
    @State private var target: Int?
    @State private var folder: String
    @State private var order: [Int]
    @State private var working = false
    @State private var choosingFolder = false
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss
    init(page: OutputStructurePage, group: OutputJob.Group, job: OutputJob, sources: [Int: String], project: ProjectSession, grant: @escaping (URL) -> Void, confirmTitle: String = "Update Draft", apply: @escaping ([OutputJobEdit]) async -> String?) {
        self.page = page; self.group = group; self.project = project; self.grant = grant; self.apply = apply; self.confirmTitle = confirmTitle
        let output: OutputJob.Output? = if case let .output(index) = page { group.outputs.first { $0.index == index } } else { nil }
        let medium: OutputJob.Medium? = if case let .medium(index) = page { group.media.first { $0.index == index } } else { nil }
        let generator = output.flatMap { OutputJobGenerator(rawValue: $0.type) } ?? .gerberX2
        // The variant as it applies: under VariantScope=1 the output follows the job (B1894).
        originalOutput = output.map { var own = $0; own.variantName = group.ownVariant($0); return own }
        originalSource = output.flatMap { sources[$0.index] } ?? output?.documentPath ?? project.outputJobSourceChoices(for: generator).first ?? generator.defaultSource
        _generator = State(initialValue: generator)
        _name = State(initialValue: page == .group ? group.name : output?.name ?? medium?.name ?? (page == .medium(nil) ? "Files" : generator.displayName))
        _description = State(initialValue: group.description ?? "")
        _source = State(initialValue: originalSource)
        _variant = State(initialValue: page == .group ? (group.variantName.isEmpty || group.variantName == "[No Variations]" ? .base : .named(group.variantName)) : .init(originalOutput?.variantName ?? ""))
        _target = State(initialValue: page == .output(nil) ? nil : group.targetMediumIndex)
        let n = medium?.index ?? 0
        _folder = State(initialValue: job.sections.first { $0.name.caseInsensitiveCompare("GeneratedFilesSettings") == .orderedSame }?.value("OutputBasePath\(n)")
            ?? job.sections.first { $0.name.caseInsensitiveCompare("PublishSettings") == .orderedSame }?.value("OutputBasePath\(n)")
            ?? job.sections.first { $0.name.caseInsensitiveCompare("GeneratedFilesSettings") == .orderedSame }?.value("RelativeOutputPath\(n)")
            ?? job.sections.first { $0.name.caseInsensitiveCompare("PublishSettings") == .orderedSame }?.value("RelativeOutputPath\(n)") ?? "Project Outputs")
        _order = State(initialValue: linkedOutputs(n, in: group).map(\.index))
    }
    var body: some View {
        ModalShell(icon: "sw.run-output-job", subtitle: "Output job") { Text(navigationTitle) } trailing: {} content: {
            Form {
                TextField("Name", text: $name)
                switch page {
                case .group:
                    TextField("Description", text: $description, axis: .vertical)
                    variantPicker(inherit: false)
                    Picker("Target medium", selection: $target) {
                        Text("None selected").tag(Int?.none)
                        ForEach(group.media) { Text($0.name).tag(Int?.some($0.index)) }
                    }
                case let .output(index):
                    if index == nil {
                        Picker("Generator", selection: $generator) { ForEach(OutputJobGenerator.allCases, id: \.self) { Text($0.displayName).tag($0) } }
                            .onChange(of: generator) { name = generator.displayName; target = nil; source = project.outputJobSourceChoices(for: generator).first ?? generator.defaultSource }
                    } else { LabeledContent("Generator", value: generator.displayName) }
                    Picker("Source", selection: $source) {
                        ForEach(project.outputJobSourceChoices(for: generator), id: \.self) { Text($0 == "[Project Physical Documents]" || $0 == "[Project]" ? "Whole project schematics" : $0).tag($0) }
                        if !project.outputJobSourceChoices(for: generator).contains(source) { Text("Stored: " + source).tag(source) }
                    }
                    variantPicker(inherit: true)
                    if index == nil {
                        Picker("Medium", selection: $target) {
                            Text(OutputJobGenerator.mediumType(for: generator.rawValue) == "Publish" ? "First PDF medium (added if none)" : "Job target / first Files medium").tag(Int?.none)
                            ForEach(group.media.filter { $0.type == OutputJobGenerator.mediumType(for: generator.rawValue) }) { Text($0.name).tag(Int?.some($0.index)) }
                        }
                    }
                case let .medium(index):
                    TextField("Base folder", text: $folder, prompt: Text("Project Outputs"))
                    Button("Choose Folder…") { choosingFolder = true }
                    Text("Relative to the project folder. The medium's subfolder and each output's folder are added below it, as the Output Folders tree shows.")
                        .font(.caption).foregroundStyle(.secondary)
                    if index != nil {
                        Section("Generation link order") {
                            ForEach(order, id: \.self) { n in
                                HStack {
                                    Text(group.outputs.first { $0.index == n }?.name ?? String(n)); Spacer()
                                    Button { shift(n, by: -1) } label: { Image(systemName: "arrow.up") }.disabled(order.first == n)
                                    Button { shift(n, by: 1) } label: { Image(systemName: "arrow.down") }.disabled(order.last == n)
                                    Button("Unlink") { order.removeAll { $0 == n } }
                                }
                            }
                            ForEach(group.outputs.filter { !order.contains($0.index) }) { output in Button("Link \(output.index). \(output.name)") { order.append(output.index) } }
                        }
                    }
                }
                if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            }.formStyle(.grouped).buttonStyle(.borderless).disabled(working)
            .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
                do {
                    let url = try result.get(); grant(url)
                    folder = OutputGenerationSettings.relativePath(url, to: project.url)
                } catch { self.error = String(describing: error) }
            }
        } footer: {
            Spacer(minLength: 8)
            Button("Cancel") { dismiss() }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction).disabled(working)
            Button(confirmTitle) {
                guard !working else { return }; working = true
                Task { error = await apply(edits); working = false }
            }.buttonStyle(ModalButtonStyle(prominent: true)).disabled(working).accessibilityIdentifier("output-definition-confirm")
        }.modalSizing(.form)
    }
    private var navigationTitle: String {
        switch page {
        case .group: "Group Settings"
        case .output(nil): "Add Output"
        case .output: "Output Definition"
        case .medium(nil): "Add Files Medium"
        case .medium: "Files Medium"
        }
    }
    private func variantPicker(inherit: Bool) -> some View {
        Picker("Variant", selection: $variant) {
            if inherit { Text(OutputVariantChoice.inherit.title).tag(OutputVariantChoice.inherit) }
            Text(OutputVariantChoice.base.title).tag(OutputVariantChoice.base)
            ForEach(project.variantNames, id: \.self) { Text(OutputVariantChoice.named($0).title).tag(OutputVariantChoice.named($0)) }
        }
    }
    private func shift(_ n: Int, by offset: Int) { if let i = order.firstIndex(of: n), order.indices.contains(i + offset) { order.swapAt(i, i + offset) } }
    private var edits: [OutputJobEdit] {
        switch page {
        case .group: [.setGroup(.init(name: name, description: description, variant: variant.nativeValue, targetMedium: target))]
        case let .output(index):
            if let index {
                Self.outputEdits(index: index, original: originalOutput, originalSource: originalSource, name: name, source: source, variant: variant)
            }
            else { [.addOutput(generator: generator, name: name, source: source, medium: target), .setOutputVariant(output: group.outputs.count + 1, variant.nativeValue)] }
        case let .medium(index):
            if let index { [.renameMedium(medium: index, name), .setGeneratedFilesFolder(medium: index, folder), .setMediumOutputs(medium: index, outputs: order)] }
            else { [.addGeneratedFilesMedium(name: name, folder: folder)] }
        }
    }
    static func outputEdits(index: Int, original: OutputJob.Output?, originalSource: String, name: String, source: String, variant: OutputVariantChoice) -> [OutputJobEdit] {
        var edits: [OutputJobEdit] = []
        if name != original?.name { edits.append(.renameOutput(output: index, name)) }
        if source != originalSource { edits.append(.setSource(output: index, source)) }
        if variant != OutputVariantChoice(original?.variantName ?? "") { edits.append(.setOutputVariant(output: index, variant.nativeValue)) }
        return edits
    }
}
