import Foundation
import Observation
import SwiftiumSession
import SwiftiumEditor

/// Create Project from a template tab (start-page S2): the dialog's draft over the tab's loaded template. The plan is
/// recomputed from the draft on every read; `BoardViewModel.createProject(_:)` writes it.
@MainActor @Observable public final class ProjectCreation: Identifiable {
    public let template: ProjectTemplate
    /// The template's folder (its tab's path); the write reads it again.
    public let folder: URL
    public var options: ProjectTemplate.CreateOptions
    /// The picked parent folder; nil until chosen.
    public var location: URL?
    public var openTopSheet = true
    /// Choose a template opened the template's tab for this dialog: Cancel and Change… close it again.
    public var closesTemplate = false
    public var busy = false
    /// The last refused creation, shown in the dialog.
    public var error: String?

    public init(template: ProjectTemplate, folder: URL, location: URL? = nil) {
        self.template = template; self.folder = folder; self.location = location
        options = template.defaultOptions(named: "Untitled")
        options.parameters = EditorSettings.projectParameters()
    }

    /// The Generate chip's form (the Boards page's); nil when a template board or None is chosen.
    public var generateForm: ProjectTemplateViewModel.BoardForm?

    /// The plan row's secondary line for the generated board: the standard's title, else "generated W x H mm" (the form's lengths in mm).
    public var generatedNote: String? {
        guard let generateForm, let generate = createOptions?.generate, let size = try? BoardGenerator.resolved(generate) else { return nil }
        func mm(_ value: Double) -> String { ProjectTemplateViewModel.number(value, .mm) }
        return generateForm.mode == .standard ? generateForm.standard.title : "generated \(mm(size.width)) x \(mm(size.height)) mm"
    }

    /// Picks the Generate chip (a custom size has no holes: a plain outline) or, with `false`, drops it.
    public func setGenerating(_ on: Bool) {
        guard on != (generateForm != nil) else { return }
        guard on else { generateForm = nil; return }
        var form = ProjectTemplateViewModel.BoardForm()
        form.unit = template.unit ?? .mm
        form.setHolePreset("None")
        generateForm = form
        options.board = nil
    }

    /// `options` with the Generate form's board; the form's parse error is the plan's.
    private func effective() throws -> ProjectTemplate.CreateOptions {
        var result = options
        if let generateForm { result.board = nil; result.generate = try generateForm.options() }
        return result
    }
    /// What `createProject` is given; nil while the Generate form does not parse.
    public var createOptions: ProjectTemplate.CreateOptions? { try? effective() }

    public var stackups: [ProjectTemplate.Resource] { template.stackups.filter(\.include) }
    public var boards: [ProjectTemplate.Resource] { template.boards.filter(\.include) }
    /// The "Will be created" list, or why the draft cannot be created.
    public var plan: Result<[String], any Error> { Result { try template.plan(effective(), in: folder) } }
    public var canCreate: Bool {
        guard !busy, location != nil, case .success = plan else { return false }
        return true
    }
}

/// One row of the dialog's "Will be created" list: a kind (the view picks its icon), a headline and a secondary line.
public struct PlanGroup: Equatable, Sendable {
    public enum Kind: Sendable { case project, sheets, board, stackup, rules, vias, library, git, other }
    public var kind: Kind
    public var title: String
    public var detail: String?

    /// Groups the plan's relative paths for display; every path lands in exactly one row's title or detail, complete (folders and extensions kept), in plan order
    /// of first appearance. The plan stays the authority: this only regroups it.
    public static func groups(_ paths: [String]) -> [PlanGroup] {
        func ext(_ path: String) -> String { URL(filePath: path).pathExtension.lowercased() }
        func kind(_ path: String) -> Kind {
            if path == ".git/" { return .git }
            if path == "vias.json" || ext(path) == "pvlib" { return .vias }
            if path.hasPrefix("Libraries/") { return .library }
            if path.hasPrefix("Rules/") || ext(path) == "rul" { return .rules }
            if path.hasPrefix("Stackups/") { return .stackup }
            switch ext(path) { case "prjpcb": return .project; case "schdoc", "sch": return path.contains("/") ? .other : .sheets; case "pcbdoc": return .board; default: return .other }
        }
        var order: [Kind] = [], byKind: [Kind: [String]] = [:]
        // Sheet templates travel with the sheets, as their secondary line.
        let templates = paths.filter { $0.hasPrefix("Templates/") }
        for path in paths where !path.hasPrefix("Templates/") {
            let k = kind(path)
            if byKind[k] == nil { order.append(k) }
            byKind[k, default: []].append(path)
        }
        // The board row takes the stackup as its secondary line when both exist.
        let stackups = byKind[.board] != nil ? byKind.removeValue(forKey: .stackup) ?? [] : []
        order.removeAll { byKind[$0] == nil }
        var groups = order.map { k -> PlanGroup in
            let items = byKind[k] ?? []
            switch k {
            case .sheets: return .init(kind: k, title: items.joined(separator: ", "), detail: templates.isEmpty ? nil : templates.joined(separator: ", "))
            case .board: return .init(kind: k, title: items.joined(separator: ", "), detail: stackups.isEmpty ? nil : stackups.joined(separator: ", "))
            case .rules: return .init(kind: k, title: items.count == 1 ? "1 rule file" : "\(items.count) rule files", detail: items.joined(separator: ", "))
            case .library: return .init(kind: k, title: "Libraries", detail: items.joined(separator: ", "))
            case .git: return .init(kind: k, title: "Git repository", detail: items.joined(separator: ", "))
            case .vias: return .init(kind: k, title: "Via templates", detail: items.joined(separator: ", "))
            case .other: return .init(kind: k, title: "Other files", detail: items.joined(separator: ", "))
            default: return .init(kind: k, title: items.joined(separator: ", "), detail: nil)
            }
        }
        // Templates without sheets cannot happen (a sheet template comes from a sheet), but never hide a path.
        if byKind[.sheets] == nil, !templates.isEmpty { groups.append(.init(kind: .other, title: "Other files", detail: templates.joined(separator: ", "))) }
        return groups
    }
}
