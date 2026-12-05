import AltiumFormats
import Foundation
import SwiftiumModel

/// The Board Templates page's Session side: a board entry's facts as read from its PcbDoc, and the edit that generates a new
/// board file and lists it in the manifest.
extension ProjectTemplate {
    /// A board entry's PcbDoc read: size, corner radius and hole diameters in mm, the layer names and whether the outline is
    /// closed; or why the file cannot be shown.
    public struct BoardRead: Sendable, Equatable {
        public struct Hole: Sendable, Equatable { public var diameter: Double }
        public var width = 0.0, height = 0.0, cornerRadius = 0.0
        public var holes: [Hole] = []
        public var copper: [String] = [], mechanical: [String] = []
        public var outlineClosed = false
        public var error: String?
        public init(error: String? = nil) { self.error = error }
    }

    /// A board entry's PcbDoc (`path` in the manifest) as the Board Templates canvas draws it.
    public static func board(at path: String, in folder: URL) async throws -> Board { try await PcbDocument(contentsOf: contained(path, in: folder)).board }

    /// Reads every board entry (a file the check reports missing, unreadable or outside the folder is not read).
    public static func readBoards(_ template: ProjectTemplate, issues: [Issue], in folder: URL) async -> [String: BoardRead] {
        var reads: [String: BoardRead] = [:]
        for entry in template.boards {
            if let issue = issues.first(where: { $0.path == entry.path && $0.isFileAccess }) { reads[entry.path] = BoardRead(error: issue.message); continue }
            do {
                let document = try await PcbDocument(contentsOf: folder.appending(path: entry.path))
                let outline = document.preview3DParameters().outline, board = document.board
                var read = BoardRead()
                // ponytail: the outline's bounding box; a free-form outline's facts read as its box (the canvas draws the real outline).
                if let minX = outline.map(\.x).min(), let maxX = outline.map(\.x).max(), let minY = outline.map(\.y).min(), let maxY = outline.map(\.y).max() {
                    func mm(_ ticks: Int64) -> Double { Double(ticks) * 2.54e-6 }
                    read.width = mm(maxX - minX); read.height = mm(maxY - minY)
                    read.cornerRadius = mm(outline.filter(\.isArc).map(\.radius).max() ?? 0)
                    read.holes = board.pads.ids.compactMap { board.pads[$0] }.filter { $0.holeSize > 0 }
                        .map { .init(diameter: mm($0.holeSize)) }
                    read.outlineClosed = outline.count > 3 && outline.first?.x == outline.last?.x && outline.first?.y == outline.last?.y
                }
                read.copper = board.layerStack.layers.filter(\.kind.isCopper).map(\.name)
                read.mechanical = board.layers.ids.compactMap { board.layers[$0] }.filter { $0.layer.rawValue >> 16 == 0x0102 && $0.mechanicalEnabled }.map(\.name)
                reads[entry.path] = read
            } catch { reads[entry.path] = BoardRead(error: String(describing: error)) }
        }
        return reads
    }

    /// Writes `Boards/<name>.PcbDoc` exclusively with `BoardGenerator`, then appends it to the manifest, included, only if the
    /// manifest still holds the bytes read at the start. The stack is `options.stackup`, else the template's default stackup when
    /// readable, else the starter. With `fab`, the profile is added first (`addFabProfile`) and the board takes its stackup, its
    /// rule file and its copper-to-edge clearance as edge margin. The PcbDoc displays the template's unit. Returns its manifest path.
    @discardableResult public static func addBoard(_ options: BoardGenerator.Options, named name: String, fab: (profile: FabProfile, layers: Int, thickness: Double?)? = nil,
                                                   buildUp: String? = nil, to folder: URL) async throws -> String {
        try checkWritable(in: folder)
        try checkName(name, "Board name")
        let path = "Boards/\(name).PcbDoc"
        func listed(_ template: ProjectTemplate) -> Bool { template.boards.contains { $0.path.lowercased() == path.lowercased() } }
        var options = options
        if let fab {
            // Refused before any fab file is written: a listed name or a board that does not resolve.
            guard try !listed(load(from: folder)) else { throw Failure(message: "The template already lists \(path)") }
            options.edgeMargin = fab.profile.rules.copperToEdge
            _ = try BoardGenerator.resolved(options)
            let items = try await addFabProfile(fab.profile, layers: fab.layers, thickness: fab.thickness, buildUp: buildUp, to: folder)
            for item in items {
                if item.kind == .stackup { options.stackup = try StackupFile.read(folder.appending(path: item.path)) }
                if item.kind == .rules { options.rules = [try RuleFile.read(folder.appending(path: item.path))] }
            }
        }
        let original = try manifestData(in: folder), template = try decode(original)
        guard !listed(template) else { throw Failure(message: "The template already lists \(path)") }
        options.unit = template.unit ?? .mm
        if options.stackup == nil, let standard = template.stackups.first(where: { $0.isDefault == true && $0.include }) {
            options.stackup = try? StackupFile.read(folder.appending(path: standard.path))
        }
        let root = folder.resolvingSymlinksInPath().standardizedFileURL.path + "/", url = folder.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path + "/").hasPrefix(root) else {
            throw Failure(message: "Boards resolves outside the template folder")
        }
        try await BoardGenerator.write(options, to: url)
        do {
            try editManifest(in: folder, reading: original) { object in
                guard var list = object["boards"] as? [[String: Any]] else { throw Failure(message: "template.json has no boards list") }
                list.append(["path": path, "include": true])
                object["boards"] = list
            }
        } catch {
            // ponytail: removes the file by name; the write was exclusive, a concurrent replacement in this instant is not guarded.
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        return path
    }
}
