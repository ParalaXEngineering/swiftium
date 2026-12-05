import Foundation
import SwiftiumModel
import Synchronization

/// Special strings and `+` string expressions, shared by scenes, previews, compiled parts and CLI output.
/// Owner parameters (nearest first, through the sheet) precede project parameters (callers pass them with the selected
/// variant's own definitions merged in, `CompiledProject.parameters`), then system strings. Component variations are
/// supplied by the scene. `*` is unset unless no fallback exists. Unknown names display blank, as in the owner's Altium PDF.
public struct TextResolver: Sendable {
    private var values: [String: String] = [:]
    public var variant: String?
    /// Preview mappings and component variant values override defaults without changing source records.
    public var parameterOverrides: [String: String] = [:]
    /// A library symbol has nothing to resolve against: an unknown name leaves the text unresolved (drawn literally, as in
    /// Altium's SchLib editor) instead of blank (owner 2026-11-22).
    public var keepsUnknownLiteral = false
    /// When set, every upper-cased name a schematic `=Name`, sheet field or PCB special-string lookup asks for (found or not):
    /// the only project values a build read (DF-354).
    public var reads: TextReads?

    public init(projectParameters: [String: String] = [:], variant: String? = nil, now: Date = .now,
                projectName: String? = nil, documentPath: String? = nil) {
        self.variant = variant
        values["CURRENTDATE"] = now.formatted(date: .numeric, time: .omitted)
        values["CURRENTTIME"] = now.formatted(date: .omitted, time: .shortened)
        values["PROJECTNAME"] = projectName
        values["DOCUMENTFULLPATHANDNAME"] = documentPath
        for key in projectParameters.keys.sorted() {
            let name = key.uppercased(), value = projectParameters[key]!
            if value != "*" || values[name] == nil { values[name] = value }
        }
    }

    /// Resolve a text record, including a component parameter's varied value.
    public func resolve(_ node: SchematicNode, in objects: SchematicObjects, document: String? = nil,
                        variant: SchematicVariantAppearance? = nil) -> String? {
        let value: String
        if case let .text(text) = node.content { value = text }
        else if node.record == .textFrame || node.record == .note, let text = node.properties["TEXT"] { value = text }
        else { return nil }
        let varied = node.record == .parameter ? node.parent.flatMap { objects.sheet.nodes[$0] }.flatMap { component in
            node.properties["NAME"].flatMap { variant?.value($0, of: component.uniqueID) }
        } : nil
        return resolve(varied ?? value, owner: node.parent, in: objects, document: document, variant: variant)
    }

    /// Other text passes through. Unknown names are empty; malformed expressions and cycles return nil.
    public func resolve(_ text: String, owner: SchematicNodeID?, in objects: SchematicObjects, document: String? = nil,
                        variant appearance: SchematicVariantAppearance? = nil) -> String? {
        if let appearance {
            var resolver = self, current = owner
            resolver.variant = appearance.name
            while let id = current, let node = objects.sheet.nodes[id] {
                if node.record == .component {
                    resolver.parameterOverrides.merge(appearance.parameters[node.uniqueID.uppercased()] ?? [:]) { _, varied in varied }
                    break
                }
                current = node.parent
            }
            return resolver.resolve(text, owner: owner, in: objects, document: document)
        }
        guard text.first == "=" else { return text }
        var fallback = values
        if fallback["VARIANTNAME"] == nil || fallback["VARIANTNAME"] == "*" { fallback["VARIANTNAME"] = variant ?? "[No Variations]" }
        if fallback["DOCUMENTNAME"] == nil || fallback["DOCUMENTNAME"] == "*", let document { fallback["DOCUMENTNAME"] = document }
        return expression(text) { name in
            reads?.record(name)
            return parameterOverrides[name] ?? parameterOverrides.first { $0.key.uppercased() == name }?.value
                ?? objects.resolve("=" + name, owner: owner, fallback: fallback) ?? (keepsUnknownLiteral ? nil : "")
        }
    }

    /// Rendered component comments, including owned comment text when no Comment parameter exists.
    /// Prepare fallbacks once: repeated per-component text scans are expensive on full boards.
    public func componentComments(in board: Board, boardName: String? = nil) -> [UInt32: String] {
        var prepared = board
        var supplied = Set(board.componentParameters.compactMap { slot, parameters in
            parameters.keys.contains { $0.caseInsensitiveCompare("Comment") == .orderedSame } ? slot : nil
        })
        for id in board.texts.ids {
            guard let text = board.texts[id], let owner = text.header.component, board.components[owner] != nil, text.isComment,
                  text.text.caseInsensitiveCompare(".Comment") != .orderedSame, supplied.insert(owner.slot).inserted else { continue }
            prepared.componentParameters[owner.slot, default: [:]]["Comment"] = text.text
        }
        var result: [UInt32: String] = [:]
        for id in board.components.ids {
            guard let component = board.components[id] else { continue }
            if !supplied.contains(id.slot) { prepared.componentParameters[id.slot, default: [:]]["Comment"] = values["COMMENT"] ?? "" }
            result[id.slot] = resolve(PcbText(header: .init(layer: component.layer, component: id), x: component.x, y: component.y,
                height: 0, strokeWidth: 0, rotation: 0, mirrored: false, kind: 0, font: "", text: ".Comment"), in: prepared, boardName: boardName)
        }
        return result
    }

    /// Shared display/fabrication text: retain only unresolved lines literally, with their source for diagnostics.
    public func resolveLines(_ text: PcbText, in board: Board, boardName: String? = nil) -> (text: String, unresolved: [String]) {
        var lines: [String] = [], unresolved: [String] = [], line = text
        for source in text.text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n") {
            line.text = source
            if let resolved = resolve(line, in: board, boardName: boardName, requireKnownParameters: true) {
                lines.append(resolved)
            } else {
                lines.append(source)
                unresolved.append(source)
            }
        }
        return (lines.joined(separator: "\n"), unresolved)
    }

    /// PCB dot strings use component parameters, then project values and board system strings.
    /// Manufacturing/scene callers require known parameters so missing values cannot become empty artwork.
    public func resolve(_ text: PcbText, in board: Board, boardName: String? = nil, requireKnownParameters: Bool = false) -> String? {
        // Native FTI/FLIME drill notes are literal; FEDP's legend is generated by the drill plotter, not a parameter.
        if text.header.layer == PcbLayer(0x0103000E),
           text.text == "= Calculated from tool start centre position to tool end centre position." || text.text.caseInsensitiveCompare(".LEGEND") == .orderedSame {
            return text.text
        }
        if text.text.utf8.contains(13) || text.text.utf8.contains(10) {
            var lines: [String] = [], line = text
            for value in text.text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n") {
                line.text = value
                guard let resolved = resolve(line, in: board, boardName: boardName, requireKnownParameters: requireKnownParameters) else { return nil }
                lines.append(resolved)
            }
            return lines.joined(separator: "\n")
        }
        if text.text.hasPrefix("'.") || text.text.hasPrefix("\".") {
            // Native FOAK assembly films resolve '.Designator' as a whole quoted token even with isDesignator clear.
            if text.text.caseInsensitiveCompare("'.Designator'") == .orderedSame {
                guard let owner = text.header.component, let component = board.components[owner] else { return nil }
                return component.designator
            }
            // Any other whole quoted `.Name` resolves like the unquoted one (Likely, DF-183); anything else quoted refuses.
            // A double-quoted token keeps its quotes around the value (as Altium does); a single-quoted one drops them.
            let quote = text.text.first!, inner = String(text.text.dropFirst().dropLast())
            guard text.text.last == quote, text.text.count > 3, !inner.contains(quote), Self.dotReference(inner) != nil else { return nil }
            var unquoted = text
            unquoted.text = inner
            let value = resolve(unquoted, in: board, boardName: boardName, requireKnownParameters: requireKnownParameters)
            return quote == "\"" ? value.map { "\"" + $0 + "\"" } : value
        }
        // FFAST GM32 resolves a terminal unquoted `=.Count_Name`; its inline quoted revision stays literal.
        let inline = text.text.first != "=" ? text.text.range(of: "=.", options: .backwards) : nil
        guard Self.dotReference(text.text) != nil || text.text.first == "=" || inline != nil else { return text.text }
        var local: [String: String] = [:], commentOwner: ComponentID?
        if let id = text.header.component, let component = board.components[id] {
            for name in (board.componentParameters[id.slot] ?? [:]).keys.sorted() { local[name.uppercased()] = board.componentParameters[id.slot]![name] }
            local["DESIGNATOR"] = component.designator
            if local["COMMENT"] == nil { commentOwner = id }
        }
        // The owner's comment text, found by a scan of every text: only for an expression that reads COMMENT (a scene resolves
        // each component text, so a scan per text was quadratic: 36 s on the TI board's 18556 texts in Debug).
        func comment() {
            guard let id = commentOwner else { return }
            commentOwner = nil
            var visited = 0
            defer { WorkCount.record(.commentScan, board.document, count: visited) }
            for row in board.texts.ids {
                visited += 1
                guard let text = board.texts[row], text.header.component == id, text.isComment,
                      text.text.caseInsensitiveCompare(".Comment") != .orderedSame else { continue }
                local["COMMENT"] = text.text
                return
            }
            local["COMMENT"] = nil
        }
        var fallback = values
        if let boardName { fallback["BOARD_NAME"] = boardName }
        // Native FAZURE GM1 includes the extension, but never the machine's plotting path.
        if let fileName = boardName?.replacingOccurrences(of: "\\", with: "/").components(separatedBy: "/").last,
           !fileName.isEmpty {
            fallback["PCB_FILE_NAME_NO_PATH"] = "='" + fileName.replacingOccurrences(of: "'", with: "''") + "'"
        }
        fallback["PRINT_DATE"] = values["CURRENTDATE"]
        fallback["LAYER_NAME"] = board.layers.ids.lazy.compactMap { board.layers[$0] }.first { $0.layer == text.header.layer }?.name ?? String(format: "0x%08X", text.header.layer.rawValue)
        func lookup(_ name: String) -> String? {
            reads?.record(name)
            // Native FFAST counts saved primitives on every layer, including component graphics and dimension lines.
            // shortcut: only FFAST's eight-line linear dimensions qualify; other dimension forms need native counts.
            switch name {
            case "COMPONENT_COUNT": return String(board.components.count)
            case "PAD_COUNT":
                guard board.pads.ids.allSatisfy({ board.pads[$0]!.header.component.flatMap { board.components[$0] } != nil }) else {
                    return requireKnownParameters ? nil : ""
                }
                return String(board.pads.count)
            case "NET_COUNT": return String(board.nets.count)
            case "TRACK_COUNT":
                guard board.dimensionIssues.isEmpty, board.dimensions.allSatisfy({ $0.lines.count == 8 }) else {
                    return requireKnownParameters ? nil : ""
                }
                return String(board.tracks.count + board.dimensions.reduce(0) { $0 + $1.lines.count })
            case "HOLE_COUNT":
                // FFAST's holes are through vias and Multi-Layer pads; mechanical pad holes are not drill hits.
                guard board.pads.ids.allSatisfy({ id in
                    guard let pad = board.pads[id] else { return false }
                    return pad.holeSize == 0 || pad.holeSize > 0 && pad.header.layer == PcbLayer(0x0103000F)
                        && pad.header.component.flatMap { board.components[$0] } != nil
                }), board.vias.ids.allSatisfy({ id in
                    let via = board.vias[id]!
                    return via.holeSize > 0 && via.startLayer == PcbLayer(0x01000001) && via.endLayer == PcbLayer(0x0100FFFF)
                }) else {
                    return requireKnownParameters ? nil : ""
                }
                return String(board.vias.count + board.pads.ids.count { board.pads[$0]!.holeSize > 0 })
            case "VIA_COUNT", "ARC_COUNT": return requireKnownParameters ? nil : ""
            default: break
            }
            if name == "COMMENT" { comment() }
            let candidates = [local[name], fallback[name]].compactMap { $0 }
            if requireKnownParameters, candidates.isEmpty { return nil }
            let value = candidates.first { $0 != "*" } ?? candidates.first ?? ""
            return Self.dotReference(value) ?? value
        }
        if let inline {
            let name = String(text.text[inline.upperBound...]).uppercased()
            // Only matching count labels qualify; quoted prefixes, formulas and other inline grammar do not.
            guard name.contains("_COUNT") else { return text.text }
            let label = text.text[..<inline.lowerBound].replacingOccurrences(of: " ", with: "_").uppercased()
            guard name.hasSuffix("_COUNT"), name.utf8.allSatisfy({ (65...90).contains($0) || $0 == 95 }), label == name else { return nil }
            guard ["COMPONENT_COUNT", "PAD_COUNT", "NET_COUNT", "TRACK_COUNT", "HOLE_COUNT"].contains(name) else {
                return requireKnownParameters ? nil : String(text.text[..<inline.lowerBound]) + "="
            }
            guard let value = lookup(name) else { return nil }
            return String(text.text[..<inline.lowerBound]) + "=" + value
        }
        return expression(Self.dotReference(text.text) ?? text.text, lookup: lookup)
    }

    /// `.Name` as the `=Name` expression it stands for. A "." starts a reference only before a letter or underscore;
    /// otherwise (`.1uF`) the string is literal (B36, DF-10). Schematic text has no dot form: only `=` starts a reference.
    private static func dotReference(_ text: String) -> String? {
        guard text.first == ".", let next = text.dropFirst().first, next.isLetter || next == "_" else { return nil }
        return "=" + text.dropFirst()
    }

    private func expression(_ text: String, lookup: (String) -> String?) -> String? {
        var terms = 10_000
        func evaluate(_ text: String, visiting: Set<String>) -> String? {
            guard text.first == "=" else { return text }
            let expression = text.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
            var index = expression.startIndex, result = ""
            while index < expression.endIndex {
                while index < expression.endIndex, expression[index].isWhitespace { index = expression.index(after: index) }
                guard index < expression.endIndex, terms > 0 else { return nil }
                terms -= 1
                var name: String?
                if expression[index] == "'" || expression[index] == "\"" {
                    let quote = expression[index]
                    index = expression.index(after: index)
                    var closed = false, term = ""
                    while index < expression.endIndex {
                        let character = expression[index]; index = expression.index(after: index)
                        if character == quote {
                            if index < expression.endIndex, expression[index] == quote { index = expression.index(after: index) }
                            else { closed = true; break }
                        }
                        term.append(character)
                    }
                    guard closed else { return nil }
                    if quote == "'" { result += term } else { name = term.uppercased() }
                } else {
                    let start = index
                    while index < expression.endIndex, expression[index] != "+" { index = expression.index(after: index) }
                    name = expression[start..<index].trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                }
                if let name {
                    guard !name.isEmpty, !visiting.contains(name) else { return nil }
                    // ponytail: at most 32 nested names, 10,000 terms and 1 MiB of expanded text; no general formula evaluator.
                    guard visiting.count < 32 else { return nil }
                    guard let value = lookup(name) else { return nil }
                    guard let resolved = evaluate(value, visiting: visiting.union([name])) else { return nil }
                    result += resolved
                }
                guard result.utf8.count <= 1 << 20 else { return nil }
                while index < expression.endIndex, expression[index].isWhitespace { index = expression.index(after: index) }
                if index == expression.endIndex { return result }
                guard expression[index] == "+" else { return nil }
                index = expression.index(after: index)
                if index == expression.endIndex { return nil }
            }
            return nil
        }
        return evaluate(text, visiting: [])
    }

    public func field(_ name: String, sheet: SchematicNodeID, in objects: SchematicObjects) -> String? {
        reads?.record(name.uppercased())
        guard objects.resolve("=" + name, owner: sheet, fallback: values) != nil || name.uppercased() == "VARIANTNAME" else { return nil }
        return resolve("=" + name, owner: sheet, in: objects)
    }
}

/// The names a `TextResolver` looked up (`reads`), shared by its copies.
public final class TextReads: Sendable {
    private let names = Mutex<Set<String>>([])
    public init() {}
    public func record(_ name: String) { names.withLock { _ = $0.insert(name) } }
    public var all: Set<String> { names.withLock { $0 } }
}
