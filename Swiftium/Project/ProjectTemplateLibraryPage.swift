import SwiftUI
import SwiftiumEditorLibrary
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession
import UniformTypeIdentifiers

/// A project template tab's Library page (mockup ProjectTemplateLibrary, S7): the links bound to every new project (icon by kind,
/// Linked / Copied badge, found or missing), + Link (an enabled library of Settings > Libraries, or a chosen file), the
/// project-local library toggle and the selected link's details; its facts and the page's are the window's selection bar, with
/// the Link / Copy mode and Remove in its cluster (`ProjectTemplateViewModel.barCommands`). Edits go through `ProjectTemplateViewModel` (one at a time); a refusal shows in red.
struct ProjectTemplateLibraryPage: View {
    @Bindable var model: ProjectTemplateViewModel
    @State private var picking = false
    /// ponytail: a copy of the Session's accepted extensions (`ProjectTemplate.libraryExtensions` is internal).
    private static let extensions: Set<String> = ["schlib", "pcblib", "intlib", "dblib"]
    private var settings: LibrarySettingsModel { .shared }

    var body: some View {
        list(model.libraryRows, selected: model.selectedLibraryRow)
        .onChange(of: model.barRequest, initial: true) { _, request in
            guard request == .chooseLibraryFile else { return }
            picking = true; model.barRequest = nil
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.data]) { result in
            do {
                let url = try result.get()
                guard Self.extensions.contains(url.pathExtension.lowercased()) else { model.libraryError = "Choose a .SchLib, .PcbLib, .IntLib or .DbLib file."; return }
                Task { await model.addLibraryLink(url, mode: .link) }
            } catch { model.libraryError = error.localizedDescription }
        }
        .accessibilityIdentifier("template-library-page")
    }

    static func icon(_ row: ProjectTemplateViewModel.LibraryRow) -> String { row.isDbLib ? "sw.sql-database" : row.kind == "pcblib" ? "sw.library-footprint" : "sw.library-symbol" }
    private func badge(_ mode: ProjectTemplate.Link.Mode) -> some View {
        Text(mode == .link ? "Linked" : "Copied").font(.system(size: 11)).padding(.horizontal, 8).padding(.vertical, 2)
            .background(mode == .link ? Inspector.tint : Inspector.track, in: Capsule())
    }

    // MARK: Links

    private func list(_ rows: [ProjectTemplateViewModel.LibraryRow], selected: ProjectTemplateViewModel.LibraryRow?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Library links").font(.system(size: 13, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    Text("Bound to every new project").font(.system(size: 11)).foregroundStyle(Inspector.label)
                }
                Spacer()
                linkMenu
            }
            if rows.isEmpty {
                Text("No library links. Projects use Settings > Libraries and the project-local library.").font(.system(size: 12)).foregroundStyle(Inspector.label)
                    .padding(.top, 8).accessibilityIdentifier("template-library-empty")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(rows) { row in
                        Button { model.librarySelection = row.id } label: {
                            HStack(spacing: 8) {
                                SwiftiumIcon(Self.icon(row)).frame(width: 14, height: 14).foregroundStyle(Inspector.accent)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(row.name).font(.system(size: 12, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                                    Text(row.status.text).font(.system(size: 11)).foregroundStyle(row.status.ok ? Inspector.label : Color.red).lineLimit(1)
                                }
                                Spacer(minLength: 4)
                                badge(row.link.mode)
                            }
                            .padding(.horizontal, 8).frame(minHeight: 40).contentShape(Rectangle())
                            .background(selected?.id == row.id ? Inspector.tint : Inspector.track, in: RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain).accessibilityAddTraits(selected?.id == row.id ? .isSelected : [])
                        .accessibilityIdentifier("template-library-row-\(row.name)")
                    }
                }
            }
            Toggle("Create a library local to the project", isOn: Binding { model.template?.library.createLocalLibrary == true } set: { on in Task { await model.setCreateLocalLibrary(on) } })
                .font(.system(size: 12)).disabled(model.ruleBusy).accessibilityIdentifier("template-library-local")
        }
        .padding(12).background(Inspector.panel)
    }

    /// From Libraries settings: the enabled libraries of a kind the template can hold, then Choose file...
    private var linkMenu: some View {
        let choices = settings.libraries.map(\.library).filter { $0.enabled }.compactMap { entry in
            entry.locations[.source].flatMap { path in Self.extensions.contains((path as NSString).pathExtension.lowercased()) ? (name: entry.name, path: path) : nil }
        }
        return Menu {
            Menu("From Libraries settings") {
                if choices.isEmpty { Text("No enabled libraries") }
                ForEach(choices, id: \.path) { choice in Button(choice.name) { Task { await model.addLibraryLink(URL(filePath: choice.path), mode: .link) } } }
            }
            Button("Choose file…") { picking = true }
        } label: { Label("Link", systemImage: "plus") }
            #if os(macOS)
            .menuStyle(.borderedButton)
            #endif
            .fixedSize().disabled(model.ruleBusy).accessibilityIdentifier("template-library-add")
    }

}

/// The Library page's detail in the browser's page view: the selected link's kind, path, status and what its mode does.
struct ProjectTemplateLibraryDetail: View {
    let model: ProjectTemplateViewModel

    var body: some View { detail(model.selectedLibraryRow).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading) }

    @ViewBuilder private func detail(_ row: ProjectTemplateViewModel.LibraryRow?) -> some View {
        if let row {
            let mode = row.link.mode
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    SwiftiumIcon(ProjectTemplateLibraryPage.icon(row)).frame(width: 16, height: 16).foregroundStyle(Inspector.accent)
                    Text(row.name).font(.system(size: 16, weight: .semibold)).accessibilityAddTraits(.isHeader)
                }
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                    GridRow { Text("Kind").foregroundStyle(Inspector.label); Text(row.isDbLib ? "Database library (.DbLib)" : ".\(row.kind)") }
                    GridRow { Text("Path").foregroundStyle(Inspector.label); Text(row.link.path).textSelection(.enabled).lineLimit(2).truncationMode(.middle) }
                    GridRow { Text("Status").foregroundStyle(Inspector.label); Text(row.status.text).foregroundStyle(row.status.ok ? Color.green : Color.red) }
                }
                .font(.system(size: 12))
                Text(mode == .copy ? "Copy puts the file in the template's Library/ folder and copies it into every new project."
                     : "Link keeps the path as it is: every project uses the same \(row.name), where it lives. Use Link for a shared database library.")
                    .font(.system(size: 12)).foregroundStyle(Inspector.label)
                if let note = row.link.note {
                    Label("\(row.name) points to its database with a relative path, and creation cannot copy the database along: \(note). Projects will not find it; fix the path or use Link.",
                          systemImage: "exclamationmark.triangle").font(.system(size: 12)).foregroundStyle(.orange).accessibilityIdentifier("template-library-note")
                }
                Spacer()
            }
            .padding(16)
        } else {
            VStack(spacing: 8) {
                Text("No library links.").font(.system(size: 14, weight: .semibold))
                Text("Projects use Settings > Libraries and the project-local library.").font(.system(size: 12)).foregroundStyle(Inspector.label)
                Button("Add Link…") { model.barRequest = .chooseLibraryFile }.disabled(model.ruleBusy).accessibilityIdentifier("template-library-add-empty")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
