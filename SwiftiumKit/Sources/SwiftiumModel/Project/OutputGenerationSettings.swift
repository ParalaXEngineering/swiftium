import Foundation

/// Swiftium's executable profile, stored separately from opaque native generator records.
public struct OutputGenerationSettings: Codable, Equatable, Sendable {
    public enum BOMFormat: String, Codable, CaseIterable, Sendable { case csv, xlsx }
    public enum Netlist: String, Codable, CaseIterable, Sendable { case wirelist, json }
    public var folder = ""
    public var filename = ""
    public var bomFormat: BOMFormat = .csv
    public var template = ""
    public var columns: [String] = []
    public var fittedOnly = false
    public var netlist: Netlist = .wirelist
    public var separateSheets = false
    public var pickPlaceUnits: String?
    public var pickPlaceYFlip: Bool?
    public var pickPlaceVariations: Bool?
    public var absoluteOrigin = false
    public var includeCopper = true
    public var includeMask = true
    public var includePaste = true
    public var includeLegend = true
    public var includeMechanical = true
    public var includeProfile = true
    public var includeDrill = true
    /// Nil retains legacy category toggles; an explicit selection names each source board and its native layers.
    public var gerberLayers: [GerberBoardLayerSelection]?
    /// Fabrication drawing notes, one per line; nil prints `BoardDrawing.defaultNotes`.
    public var fabNotes: [String]?
    public init() {}

    public func validated() throws -> Self {
        guard pickPlaceUnits == nil || ["mm", "mil"].contains(pickPlaceUnits!) else { throw CommandError.invalidArgument("Unknown pick-and-place unit") }
        let paths = [folder, template]
        guard paths.allSatisfy({ !$0.contains(where: { $0.isNewline || $0 == "\0" }) }),
              filename.isEmpty || filename.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || "-_ .".unicodeScalars.contains($0) }),
              filename != ".", filename != "..", filename == filename.trimmingCharacters(in: .whitespaces),
              Set(columns.map { $0.uppercased() }).count == columns.count,
              columns.allSatisfy({ !$0.isEmpty && !$0.contains(where: { $0.isNewline || $0 == "\0" }) }) else {
            throw CommandError.invalidArgument("Invalid output filename, path or duplicate BOM columns")
        }
        if let selections = gerberLayers {
            guard Set(selections.map(\.board)).count == selections.count, selections.allSatisfy({ selection in
                let path = selection.board.replacingOccurrences(of: "\\", with: "/")
                return !path.isEmpty && path != "." && !path.hasPrefix("/") && !path.contains(":")
                    && !path.contains(where: { $0.isNewline || $0 == "\0" }) && Set(selection.layers).count == selection.layers.count
            }) else { throw CommandError.invalidArgument("Invalid or duplicate Gerber board/layer selection") }
        }
        guard template.isEmpty || bomFormat == .xlsx else { throw CommandError.invalidArgument("BOM templates require Excel (.xlsx) output") }
        return self
    }

    /// The legacy category policy is used only when the caller explicitly adopts it as a per-layer selection.
    public func gerberDefaultIncludes(_ layer: GerberLayer) -> Bool {
        switch layer.group {
        case .copper: return includeCopper
        case .mechanical: return includeMechanical
        case .contour: return includeProfile
        case .other:
            guard case let .pcb(raw) = layer.id else { return false }
            switch raw {
            case 0x0103_0006, 0x0103_0007: return includeLegend
            case 0x0103_0008, 0x0103_0009: return includePaste
            case 0x0103_000A, 0x0103_000B: return includeMask
            default: return false
            }
        }
    }

    /// Validates the saved board-qualified choice against the current catalogue before plotting or applying settings.
    public func resolvedGerberLayers(_ catalogue: [GerberBoardLayers], relativeTo project: URL) throws -> [String: Set<GerberLayerID>]? {
        guard let selections = gerberLayers else { return nil }
        var selected: [String: Set<GerberLayerID>] = [:]
        for selection in selections {
            let board = Self.relativePath(try Self.path(selection.board, relativeTo: project), to: project)
            guard selected[board] == nil else { throw CommandError.invalidArgument("Duplicate Gerber board selection") }
            selected[board] = Set(selection.layers)
        }
        guard Set(selected.keys) == Set(catalogue.map(\.board)) else { throw CommandError.invalidArgument("Gerber selection does not match the current source boards; choose layers for the current sources") }
        for board in catalogue {
            guard selected[board.board]!.isSubset(of: Set(board.layers.map(\.id))) else { throw CommandError.invalidArgument("Unknown or removed Gerber layer in \(board.board)") }
            guard !selected[board.board]!.isEmpty || includeDrill else { throw CommandError.invalidArgument("Select at least one layer for \(board.board)") }
        }
        return selected
    }
    public static func path(_ path: String, relativeTo project: URL) throws -> URL {
        let path = path.replacingOccurrences(of: "\\", with: "/")
        guard !path.isEmpty, !path.contains(":"), !path.hasPrefix("//"), !path.contains(where: { $0.isNewline || $0 == "\0" }) else {
            throw CommandError.invalidArgument("Choose a local path or a path relative to the project folder")
        }
        return (path.hasPrefix("/") ? URL(filePath: path) : project.deletingLastPathComponent().appending(path: path)).standardizedFileURL
    }
    public static func relativePath(_ url: URL, to project: URL) -> String {
        let base = project.deletingLastPathComponent().standardizedFileURL.pathComponents
        let target = url.standardizedFileURL.pathComponents
        let common = zip(base, target).prefix { $0 == $1 }.count
        let path = (Array(repeating: "..", count: base.count - common) + target.dropFirst(common)).joined(separator: "/")
        return path.isEmpty ? "." : path
    }
}

extension OutputGenerationSettings {
    /// The one project source whose file name equals the stored (e.g. Windows) path's, ignoring case and `\` or `/`; nil when none or several match.
    public static func repairedSource(_ stored: String, in sources: [String]) -> String? {
        func name(_ path: String) -> String { (path.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent.lowercased() }
        let same = sources.filter { name($0) == name(stored) }
        return same.count == 1 ? same[0] : nil
    }
}
