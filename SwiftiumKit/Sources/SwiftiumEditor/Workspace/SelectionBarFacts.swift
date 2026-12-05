import Foundation
import SwiftiumSession

/// What the selection bar shows of an `ObjectInfo`: each fact once, parts' important parameters first, and the row and column icons.
public enum SelectionBarFacts {
    /// A snapshot prepared off the UI actor (the BOM prepares one per line before a row is selected).
    public struct Display: Sendable {
        public struct Cell: Sendable {
            public let field: ObjectInfo.Field
            public let symbol: String?
            public let wrapsWords: Bool
            public init(_ field: ObjectInfo.Field) {
                self.field = field; symbol = SelectionBarFacts.fieldSymbol(field)
                wrapsWords = field.value.contains(" ")
            }
        }
        public let info: ObjectInfo
        public let properties: [Cell]
        public let parameters: [Cell]
        public let groups: [String]
        public init(_ source: ObjectInfo, onScreen: Set<String> = []) {
            info = SelectionBarFacts.shown(LibraryProperties.compact(source), onScreen: onScreen)
            properties = info.properties.map(Cell.init)
            parameters = SelectionBarFacts.prioritizedParameters(info.parameters, kind: info.kind).map(Cell.init)
            groups = info.properties.compactMap(\.group).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
        }
    }

    /// Each fact once (editor-ux Rules): a viewer's row naming the fact its header shows (Net, Name, IO type, File, ...) with
    /// the same value as the title, subtitle or a note, a Sheet or File row naming `onScreen` (the tab's file), or a link the
    /// Links column shows, is left out; so is a note repeating the title or subtitle. Rows are matched by what they mean, not
    /// by text alone: a pin's net equal to the comment stays. Library rows (grouped) are already distinct.
    public static func shown(_ info: ObjectInfo, onScreen: Set<String> = []) -> ObjectInfo {
        var info = ParameterPresentation.applying(to: info)
        info.notes = info.notes.filter { $0 != info.title && $0 != info.subtitle }
        let header = Set(([info.title, info.subtitle].compactMap { $0 } + info.notes).filter { !$0.isEmpty })
        let links = Set(info.links.map(\.target))
        let partValue = info.kind == "Part" && !info.properties.contains(where: { $0.group != nil }) ? info.subtitle.flatMap { $0.isEmpty ? nil : $0 } : nil
        func kept(_ field: ObjectInfo.Field) -> Bool {
            let name = field.name.lowercased()
            if field.group != nil { return true }
            if let partValue, ["value", "comment"].contains(name), field.value == partValue { return false }
            if headerFacts.contains(name), header.contains(field.value) { return false }
            if ["sheet", "file"].contains(name), onScreen.contains(field.value) { return false }
            return ObjectInfo.link(name: field.name, value: field.value).map { !links.contains($0.target) } != false
        }
        info.properties = info.properties.filter(kept); info.parameters = info.parameters.filter(kept)
        return info
    }

    /// A part's parameter rank: value, part number, supplier part number, manufacturer, then the rest (below 3: important).
    public static func parameterPriority(_ field: ObjectInfo.Field) -> Int {
        let name = field.name.lowercased().filter { $0.isLetter || $0.isNumber }
        if name == "value" { return 0 }
        if partNumberSuffix(name) != nil { return 1 }
        if name.hasPrefix("supplierpartnumber") || name.hasPrefix("supplier") && name.dropFirst("supplier".count).allSatisfy({ $0.isNumber }) { return 2 }
        return name == "manufacturer" ? 3 : 4
    }
    private static func partNumberSuffix(_ name: String) -> String? {
        if ["mpn", "manufacturerpartnumber", "manufacturerpart"].contains(name) { return "" }
        for prefix in ["mpn", "manufacturerpartnumber"] where name.hasPrefix(prefix) {
            let suffix = name.dropFirst(prefix.count)
            if !suffix.isEmpty && suffix.allSatisfy(\.isNumber) { return String(suffix) }
        }
        if name.hasPrefix("manufacturer"), name.hasSuffix("partnumber") {
            let suffix = name.dropFirst("manufacturer".count).dropLast("partnumber".count)
            if !suffix.isEmpty && suffix.allSatisfy(\.isNumber) { return String(suffix) }
        }
        return nil
    }
    public static func compactParameterName(_ field: ObjectInfo.Field) -> String {
        let name = field.name.lowercased().filter { $0.isLetter || $0.isNumber }
        return partNumberSuffix(name).map { $0.isEmpty ? "MPN" : "MPN " + $0 } ?? field.name
    }
    public static func prioritizedParameters(_ fields: [ObjectInfo.Field], kind: String) -> [ObjectInfo.Field] {
        guard ["Part", "Component", "BOM line"].contains(kind) else { return fields }
        return fields.enumerated().sorted {
            let left = parameterPriority($0.element), right = parameterPriority($1.element)
            return left == right ? $0.offset < $1.offset : left < right
        }.map(\.element)
    }
    public static func prefersParameters(_ info: ObjectInfo) -> Bool {
        ["Part", "Component", "BOM line"].contains(info.kind) && info.parameters.contains { parameterPriority($0) < 3 }
    }

    /// Row names a viewer's header is made of (a net's or part's title, a port's IO type, a sheet symbol's file, a footprint note).
    public static let headerFacts: Set<String> = ["net", "name", "io type", "file", "comment", "component", "footprint", "library reference",
                                                  "harness type", "type", "layer", "designator", "text"]

    public static func groupSymbol(_ group: String) -> String {
        switch group {
        case "Location": "mappin.and.ellipse"
        case "Size and Shape": "sw.pad"
        case "Hole": "circle.circle"
        case "Masks": "square.on.square.dashed"
        case "Symbols": "sw.ieee-symbol"
        case "Name Font", "Designator Font": "textformat"
        default: "sw.info"
        }
    }

    public static func secondTitle(_ kind: String) -> (title: String, symbol: String) {
        switch kind {
        case "Part", "Component", "BOM line": ("Parameters", "sw.parameters")
        case "Variant part": ("Fitting", "checkmark.square")
        // A template page's facts (`ProjectTemplateViewModel.selectionInfo`).
        case "Default sheet", "Library link", "Board template", "Stackup", "Via template", "Output job", "Template page": ("Template", "sw.record")
        default: ("Record", "sw.record")
        }
    }

    /// A row icon where it helps reading; nil leaves the icon slot empty so names stay aligned.
    public static func fieldSymbol(_ field: ObjectInfo.Field) -> String? {
        if field.hidden { return "eye.slash" }
        if let link = ObjectInfo.link(name: field.name, value: field.value) { return link.isPDF ? "sw.datasheet" : "link" }
        switch field.name.lowercased() {
        case "location", "start", "end": return "mappin.and.ellipse"
        case "orientation", "rotation", "angles": return "rotate.right"
        case "layer", "span", "type": return "sw.single-layer"
        case "net": return "sw.net-label"
        case "footprint": return "sw.footprint"
        case "3d model": return "sw.3d-model"
        case "simulation", "signal integrity": return "waveform.path.ecg"
        case "library reference", "source library", "library path", "design item", "design item id", "item source": return "books.vertical"
        case "sheet", "file": return "doc.text"
        case "designators": return "sw.designator"
        case "component", "kind": return "tag"
        case "selection": return "square.on.square.dashed"
        case "width", "length", "radius", "size", "diameter", "hole", "thickness", "gap": return "sw.measure"
        case "manufacturer": return "sw.manufacturer"
        case "manufacturer part": return "sw.manufacturer-part-number"
        case "supplier", "supplier part": return "sw.supplier"
        case "quantity", "unique id", "source unique id", "catalog id", "layer id", "position": return "number"
        case "material": return "square.stack.3d.up"
        case "enabled": return "checkmark.circle"
        case "priority": return "list.number"
        case "scope 1", "scope 2": return "scope"
        case "entries": return "rectangle.portrait.and.arrow.right"
        case "format": return "doc.text"
        case "layers": return "sw.single-layer"
        case "output folder": return "sw.folder"
        case "generated": return "clock"
        case "variant": return "sw.variant"
        default: return nil
        }
    }
}
