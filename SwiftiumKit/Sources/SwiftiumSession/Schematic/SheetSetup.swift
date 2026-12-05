import Foundation
import AltiumContainer
import SwiftiumDerived
import AltiumFormats
import SwiftiumModel

extension Schematic {
    mutating func setSheetParameters(_ values: [String: String]) throws(CommandError) {
        guard let root = drawingOrder.first else { throw .invalidArgument("Missing sheet") }
        for (name,value) in values.sorted(by: { $0.key < $1.key }) {
            guard !name.isEmpty, !name.contains(where: { "|=\0".contains($0) }), !value.contains(where: { "|\0".contains($0) }) else { throw .invalidArgument("Invalid sheet parameter") }
            if let id = drawingOrder.first(where: { nodes[$0]?.parent == root && nodes[$0]?.record == .parameter && nodes[$0]?.properties["NAME"]?.caseInsensitiveCompare(name) == .orderedSame }) {
                var node = nodes[id]!; node.content = .text(value); node.properties["TEXT"] = value
                try nodes.update(id, to: node)
            } else {
                var node = SchematicNode.altiumDefault(.parameter); node.parent = root; node.hidden = true
                node.properties["NAME"] = name; node.properties["TEXT"] = value; node.content = .text(value)
                try add(node)
            }
        }
    }

    mutating func applyTemplate(_ template: Schematic?, filename: String) throws(CommandError) {
        guard let root = drawingOrder.first, var sheet = nodes[root], case let .sheet(_,_,fonts) = sheet.content else { throw .invalidArgument("Missing sheet") }
        let priorAssets = imageAssets
        let old = drawingOrder.filter { nodes[$0]?.record == .template }
        let gone = old.isEmpty ? Set<SchematicNodeID>() : Set(try selection(old, deleting: true))
        for id in gone { try nodes.remove(id); copiedRecords[id] = nil }
        drawingOrder.removeAll { gone.contains($0) }
        let liveImages = Set(drawingOrder.compactMap { id -> String? in guard nodes[id]?.record == .image else { return nil }; return nodes[id]?.properties["FILENAME"] })
        imageAssets = imageAssets.filter { liveImages.contains($0.key) }
        imageProblems = imageProblems.filter { liveImages.contains($0.key) }
        copiedImageBlocks = copiedImageBlocks.filter { liveImages.contains($0.key) }
        for key in sheet.properties.keys where key.hasPrefix("TEMPLATE") { sheet.properties[key] = nil }
        sheet.properties["TEMPLATEFILENAME"] = template == nil ? nil : filename
        sheet.properties["SHOWTEMPLATEGRAPHICS"] = template == nil ? "F" : "T"
        guard let template else { try nodes.update(root, to: sheet); return }
        guard let sourceRoot = template.drawingOrder.first, let source = template.nodes[sourceRoot], case let .sheet(width,height,sourceFonts) = source.content else { throw .invalidArgument("Template has no sheet") }
        // Sheet options follow the template, but its font IDs are remapped by insert, preserving existing document fonts.
        let optionKeys: Set<String> = ["SYSTEMFONT","SHEETSTYLE","WORKSPACEORIENTATION","USECUSTOMSHEET","CUSTOMX","CUSTOMX_FRAC","CUSTOMY","CUSTOMY_FRAC","CUSTOMXZONES","CUSTOMYZONES","CUSTOMMARGINWIDTH","CUSTOMMARGINWIDTH_FRAC","ORCADXSIZE","ORCADYSIZE","BORDERON","TITLEBLOCKON","DOCUMENTBORDERSTYLE","REFERENCEZONESON","REFERENCEZONESTYLE","SHEETNUMBERSPACESIZE","SNAPGRIDON","SNAPGRIDSIZE","SNAPGRIDSIZE_FRAC","VISIBLEGRIDON","VISIBLEGRIDSIZE","VISIBLEGRIDSIZE_FRAC","HOTSPOTGRIDON","HOTSPOTGRIDSIZE","HOTSPOTGRIDSIZE_FRAC","DISPLAY_UNIT","AREACOLOR","COLOR","USEMBCS","ISBOC"]
        for key in optionKeys { sheet.properties[key] = source.properties[key] }
        var mergedFonts = fonts
        for font in sourceFonts where !mergedFonts.contains(font) { mergedFonts.append(font) }
        if let system = Int(source.properties["SYSTEMFONT"] ?? ""), sourceFonts.indices.contains(system - 1), let index = mergedFonts.firstIndex(of: sourceFonts[system - 1]) { sheet.properties["SYSTEMFONT"] = String(index + 1) }
        sheet.properties["TEMPLATEFILENAME"] = filename; sheet.properties["SHOWTEMPLATEGRAPHICS"] = "T"
        sheet.content = .sheet(width: width, height: height, fonts: mergedFonts)
        sheet.areaColor = source.areaColor; sheet.color = source.color
        try nodes.update(root, to: sheet)
        var anchor = SchematicNode(recordKind: 39, content: .container, properties: ["FILENAME":filename,"ISNOTACCESIBLE":"T"])
        anchor.parent = root
        let anchorID = nodes.append(anchor)
        do { copiedRecords[anchorID] = try SchematicDocument.templateAnchorBlock(filename: filename) }
        catch { throw .refused(reason: String(describing: error)) }
        // The template is first after the sheet, as Altium writes it; its subtree remains contiguous.
        drawingOrder.insert(anchorID, at: 1)
        var fragment = Schematic(), parameterFragment = Schematic(), map: [SchematicNodeID: SchematicNodeID] = [:]
        var existingNames = Set(drawingOrder.compactMap { id -> String? in guard nodes[id]?.parent == root, nodes[id]?.record == .parameter else { return nil }; return nodes[id]?.properties["NAME"]?.uppercased() })
        for id in template.drawingOrder where id != sourceRoot {
            guard var node = template.nodes[id] else { continue }
            if node.record == .template { continue } // A SchDot may retain its source's old template link.
            if node.record == .parameter {
                if let name = node.properties["NAME"], existingNames.insert(name.uppercased()).inserted {
                    node.parent = nil
                    let added = parameterFragment.nodes.append(node); parameterFragment.drawingOrder.append(added)
                    parameterFragment.copiedRecords[added] = template.copiedRecords[id]
                }
                continue
            }
            guard node.record != nil, node.content != .unsupported else { throw .refused(reason: "Template contains an unsupported record") }
            node.parent = node.parent.flatMap { map[$0] }
            if node.record == .image, ["T","TRUE"].contains(node.properties["EMBEDIMAGE"]?.uppercased() ?? ""), template.imageAssets[node.properties["FILENAME"] ?? ""] == nil { throw .refused(reason: "Template embedded image bytes are missing") }
            // Linked bytes travel with the edit; save publishes them beside the destination without overwriting assets.
            if node.record == .image, let name = node.properties["FILENAME"], let bytes = template.imageAssets[name] {
                do { _ = try SceneImagePixels.shared(encoded: bytes, byteBudget: 64 * 1024 * 1024) }
                catch { throw .refused(reason: "Template image cannot be decoded: \(error)") }
                if let existingKey = liveImages.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }), let existing = imageAssets[existingKey], existing != bytes { throw .refused(reason: "Template image filename conflicts with a sheet image: \(name)") }
                // ponytail: reused linked paths with different bytes refuse even before first save; asset renaming is unsupported.
                if !["T", "TRUE"].contains(node.properties["EMBEDIMAGE"]?.uppercased() ?? ""),
                   let key = priorAssets.keys.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }), priorAssets[key] != bytes {
                    throw .refused(reason: "Template linked image filename conflicts with the previous template: \(name)")
                }
                fragment.imageAssets[name] = bytes
                fragment.copiedImageBlocks[name] = template.copiedImageBlocks[name]
            }
            let added = fragment.nodes.append(node); fragment.drawingOrder.append(added); map[id] = added
            fragment.copiedRecords[added] = template.copiedRecords[id]
        }
        if !fragment.drawingOrder.isEmpty { try insert(fragment, under: anchorID, fonts: sourceFonts) }
        let mergedAssets = imageAssets.merging(fragment.imageAssets) { _, new in new }
        guard mergedAssets.values.allSatisfy({ $0.count <= 16 * 1024 * 1024 }), mergedAssets.values.reduce(0, { $0 + $1.count }) <= 64 * 1024 * 1024 else { throw .refused(reason: "Template images exceed the sheet's 64 MiB input budget") }
        copiedImageBlocks.merge(fragment.copiedImageBlocks) { _, new in new }
        imageAssets.merge(fragment.imageAssets) { _, new in new }
        imageProblems.merge(template.imageProblems) { _, new in new }
        if !parameterFragment.drawingOrder.isEmpty { try insert(parameterFragment, under: root, fonts: sourceFonts) }
    }
}

public enum SheetFile {
    /// Creates without replacing an existing document. A template is applied through the same commands as an existing sheet.
    /// `content` (the bytes of a SchDoc) replaces the generated empty sheet; `parameters` are set as hidden sheet parameters after the template.
    public static func create(at url: URL, size: SchematicSheetSize = .a4, template: URL? = nil, projectFolder: URL? = nil, content: Data? = nil, parameters: [String: String] = [:]) async throws {
        let name = url.lastPathComponent
        let base = name.components(separatedBy: ".")[0].trimmingCharacters(in: .whitespaces).uppercased()
        let devices = ["CON","PRN","AUX","NUL"] + ["COM","LPT"].flatMap { prefix in (1...9).map { prefix + String($0) } + ["¹","²","³"].map { prefix + $0 } }
        guard !name.hasSuffix(" "), !name.hasSuffix("."), !devices.contains(base), !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || "<>:\"/\\|?*".unicodeScalars.contains($0) }) else { throw CommandError.invalidArgument("Choose a Windows-compatible sheet filename") }
        guard url.pathExtension.lowercased() == "schdoc" else { throw CommandError.invalidArgument("Sheet filename must end in .SchDoc") }
        var document = try content.map { try SchematicDocument(data: $0) } ?? SchematicDocument.newSheet(size: size)
        if let template { document = try SchematicEdit.template(contentsOf: template, relativeTo: url, projectFolder: projectFolder).apply(to: document) }
        if !parameters.isEmpty { document = try SchematicEdit.parameters(parameters).apply(to: document) }
        let bytes = try document.preservingData(document.schematic)
        guard !FileManager.default.fileExists(atPath: url.path) else { throw CommandError.refused(reason: "Sheet destination already exists") }
        _ = try await saveLinkedAssets(document.schematic, to: url)
        try await saveStaged(bytes, to: url, replacing: false) { staged in _ = try SchematicDocument(data: staged) }
    }
}

extension SchematicEdit {
    /// Inspect records without loading sibling assets: a single-file sandbox grant cannot authorize them.
    public static func templateHasLinkedImages(contentsOf url: URL) throws -> Bool {
        let sheet = try SchematicDocument(data: Data(contentsOf: url)).schematic
        return sheet.drawingOrder.contains { id in
            guard let node = sheet.nodes[id], node.record == .image else { return false }
            return !["T", "TRUE"].contains(node.properties["EMBEDIMAGE"]?.uppercased() ?? "")
        }
    }

    public static func template(contentsOf url: URL, relativeTo sheet: URL? = nil, projectFolder: URL? = nil) throws -> SchematicEdit {
        guard url.pathExtension.lowercased() == "schdot" else { throw CommandError.invalidArgument("Choose a .SchDot template") }
        let document = try SchematicDocument(contentsOf: url)
        guard !document.isASCII else { throw CommandError.refused(reason: "ASCII templates are unsupported") }
        guard document.problems.isEmpty, Set(document.schematic.drawingOrder) == Set(document.schematic.nodes.ids) else { throw CommandError.refused(reason: "Template contains damaged or unsupported records") }
        let source = url.standardizedFileURL
        let filename: String
        let root = (projectFolder ?? sheet?.deletingLastPathComponent())?.standardizedFileURL
        if let sheet, let root, source.path.hasPrefix(root.path + "/") {
            let from = sheet.deletingLastPathComponent().standardizedFileURL.pathComponents, to = source.pathComponents
            var common = 0
            while common < min(from.count, to.count), from[common] == to[common] { common += 1 }
            filename = (Array(repeating: "..", count: from.count - common) + to.dropFirst(common)).joined(separator: "\\")
        } else { filename = source.lastPathComponent }
        return .template(document.templateSchematic, filename: filename)
    }
}


/// The external files a saved document references and the ones this publish newly created (an existing identical file is reused, not created).
public struct LinkedAssets: Sendable { var referenced: Set<URL> = [], created: [URL] = []; public init() {}; init(referenced: Set<URL>) { self.referenced = referenced } }

extension SheetFile {
    /// Linked images keep their relative names and remain external, including on Save a Copy As.
    @discardableResult
    static func saveLinkedAssets(_ sheet: Schematic, to destination: URL, publish: Bool = true, publication: @escaping SafeWrite.Publication = { try $0() }) async throws -> LinkedAssets {
        let manager = FileManager.default
        let root = destination.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        var assets: [URL: Data] = [:]
        for id in sheet.drawingOrder {
            guard let node = sheet.nodes[id], node.record == .image,
                  !["T", "TRUE"].contains(node.properties["EMBEDIMAGE"]?.uppercased() ?? ""),
                  let name = node.properties["FILENAME"], let bytes = sheet.imageAssets[name] else { continue }
            let path = name.replacingOccurrences(of: "\\", with: "/")
            guard !path.isEmpty, !path.contains("://"), !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { throw CommandError.refused(reason: "Unsafe linked image path: \(name)") }
            let windows = path.count >= 3 && path.dropFirst().hasPrefix(":/")
            guard windows || !path.contains(":") else { throw CommandError.refused(reason: "Unsafe linked image path: \(name)") }
            // Legacy drive paths already resolve by local basename in the reader.
            let parts = (windows ? String(path.split(separator: "/").last ?? "") : path).split(separator: "/").map(String.init)
            guard !parts.isEmpty, !parts.contains(".") else { throw CommandError.refused(reason: "Unsafe linked image path: \(name)") }
            // Prefer the reader's already-existing destination, including a missing relative path's local basename.
            var target = root
            if windows || !manager.fileExists(atPath: root.appendingPathComponent(path).path) {
                let basename = parts.last!
                let matches = try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.caseInsensitiveCompare(basename) == .orderedSame }
                guard matches.count <= 1 else { throw CommandError.refused(reason: "Ambiguous linked image basename: \(name)") }
            }
            let resolved = try? SchematicLinkedImages.resolve(name, relativeTo: root, resolvingSymlinks: false)
            if let resolved { guard (try? manager.attributesOfItem(atPath: resolved.path)[.type]) as? FileAttributeType != .typeSymbolicLink else { throw CommandError.refused(reason: "Linked image destination is a symlink: \(name)") } }
            for (index, part) in parts.enumerated() {
                if manager.fileExists(atPath: target.path) {
                    let matches = try manager.contentsOfDirectory(at: target, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.caseInsensitiveCompare(part) == .orderedSame }
                    guard matches.count <= 1 else { throw CommandError.refused(reason: "Ambiguous linked image destination: \(name)") }
                    target.appendPathComponent(matches.first?.lastPathComponent ?? part)
                } else { target.appendPathComponent(part) }
                let attributes = try? manager.attributesOfItem(atPath: target.path)
                guard attributes?[.type] as? FileAttributeType != .typeSymbolicLink else { throw CommandError.refused(reason: "Linked image destination is a symlink: \(name)") }
                if index < parts.count - 1, let attributes {
                    guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw CommandError.refused(reason: "Linked image directory conflicts: \(name)") }
                }
            }
            if let resolved { target = resolved }
            if let key = assets.keys.first(where: { $0.path.caseInsensitiveCompare(target.path) == .orderedSame }) {
                guard key == target, assets[key] == bytes else { throw CommandError.refused(reason: "Linked image filename conflict: \(name)") }
            } else { assets[target] = bytes }
        }
        func check(_ target: URL, _ bytes: Data) throws -> Bool {
            guard target.resolvingSymlinksInPath().standardizedFileURL.path == target.path, target.path.hasPrefix(root.path + "/") else { throw CommandError.refused(reason: "Linked image destination escapes its directory") }
            guard manager.fileExists(atPath: target.path) else { return false }
            let values = try target.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, values.fileSize == bytes.count, try Data(contentsOf: target) == bytes else { throw CommandError.refused(reason: "Linked image destination conflicts: \(target.lastPathComponent)") }
            return true
        }
        // Preflight every conflict before publishing any asset. Existing files are never replaced.
        for (target, bytes) in assets { _ = try check(target, bytes) }
        var result = LinkedAssets(referenced: Set(assets.keys))
        guard publish else { return result }
        do {
            for (target, bytes) in assets {
                if try check(target, bytes) { continue }
                try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try await saveStaged(bytes, to: target, replacing: false, publication: publication) { _ in _ = try check(target, bytes) }
                result.created.append(target)
            }
        } catch {
            for target in result.created { try? manager.removeItem(at: target) }
            throw error
        }
        return result
    }
}
