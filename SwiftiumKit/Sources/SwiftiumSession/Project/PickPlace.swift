import Foundation
import AltiumFormats
import SwiftiumModel
import SwiftiumDerived

/// Coordinates are relative to the Board6 user origin, as fabrication output. Center-X/Y is the middle of the bounding box
/// of the component's pad locations (goomba and TI native exports), or the reference point for a part without pads;
/// Ref-X/Y is the Components6 reference point. Bottom coordinates and rotation are exported as stored, without a mirror.
public enum PickPlace {
    public enum Units: String, Sendable { case mm, mil }
    /// Supported columns; `defaultColumns` is the native default set.
    public static let columns = ["Designator", "Comment", "Layer", "Footprint", "Center-X", "Center-Y", "Rotation", "Description", "Ref-X", "Ref-Y"]
    public static let defaultColumns = Array(columns.prefix(8))

    public struct Options: Sendable {
        public var units: Units = .mm
        /// CSV cell delimiter, independent of PickPlaceView's numeric Separator.
        public var separator = ","
        public var columns = PickPlace.defaultColumns
        public var showUnits = false
        public var includeStandardNoBOM = false
        /// Use the selected compile's varied comment/description; fitting always follows the requested variant.
        public var includeVariations = false
        public var yFlip = false
        public init() {}

        /// The decoded PickPlaceView pipe-list, for the OutJob runner. Hidden columns are not requested output.
        public init(pickPlaceView values: [String: String]) throws {
            self.init()
            let values = Dictionary(values.map { ($0.key.uppercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
            func boolean(_ key: String, _ fallback: Bool) throws -> Bool {
                guard let value = values[key.uppercased()] else { return fallback }
                switch value.lowercased() {
                case "true": return true
                case "false": return false
                default: throw CommandError.invalidArgument("Invalid PickPlaceView \(key): \(value)")
                }
            }
            if let value = values["UNITS"] {
                switch value.lowercased() {
                case "metric", "mm": units = .mm
                case "imperial", "mil": units = .mil
                default: throw CommandError.invalidArgument("Unknown PickPlaceView Units: \(value)")
                }
            }
            // ponytail: only the decimal-point profile; other numeric formats need paired native exports.
            if let value = values["SEPARATOR"], value != "." {
                throw CommandError.invalidArgument("Unsupported PickPlaceView decimal separator: \(value)")
            }
            showUnits = try boolean("ShowUnits", showUnits)
            // A PickPlaceView without the key lists Standard (No BOM) parts, as Altium 26.1.1.
            includeStandardNoBOM = try boolean("IncludeStandardNoBOM", true)
            includeVariations = try boolean("IncludeVariations", includeVariations)
            yFlip = try boolean("YFlip", yFlip)
            guard try boolean("GenerateCSVFormat", true), try !boolean("GenerateTextFormat", false) else {
                throw CommandError.invalidArgument("Pick and Place supports CSV output only")
            }
            guard try !boolean("FilterActive", false), try !boolean("ExcludeFilterParam", false) else {
                throw CommandError.invalidArgument("Pick and Place filters are not supported")
            }
            var selected: [(position: Int, index: Int, name: String)] = []
            var hasColumns = false
            for (key, value) in values where key.hasPrefix("COLUMN#") {
                hasColumns = true
                guard let index = Int(key.dropFirst(7)) else { throw CommandError.invalidArgument("Invalid PickPlaceView column: \(key)") }
                let fields = Dictionary(value.split(separator: ",").compactMap { field -> (String, String)? in
                    let pair = field.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                    return pair.count == 2 ? (pair[0].uppercased(), String(pair[1])) : nil
                }, uniquingKeysWith: { first, _ in first })
                if fields["VISIBLE"]?.lowercased() == "false" { continue }
                guard let name = fields["NAME"], !name.isEmpty else { throw CommandError.invalidArgument("Missing PickPlaceView column name: \(key)") }
                selected.append((Int(fields["POSITION"] ?? "") ?? index, index, name))
            }
            if hasColumns { columns = selected.sorted { ($0.position, $0.index) < ($1.position, $1.index) }.map(\.name) }
            try validate()
        }

        fileprivate func validate() throws {
            guard separator.count == 1, !separator.contains("\""), separator.rangeOfCharacter(from: .newlines) == nil else {
                throw CommandError.invalidArgument("Pick and Place separator must be one character other than a quote or newline")
            }
            try PickPlace.validate(columns)
        }
    }

    public struct Row: Sendable, Equatable {
        public let designator, comment, layer, footprint, centerX, centerY, rotation, description, refX, refY: String
        fileprivate var cells: [String] { [designator, comment, layer, footprint, centerX, centerY, rotation, description, refX, refY] }
    }
    public struct Table: Sendable {
        public let rows: [Row]
        public let options: Options
        /// UTF-8, every cell quoted, CRLF, with a header even for an empty board. Coordinate headers name the unit
        /// (`Center-X(mm)`), as goomba, TI and Altium exports do; the Altium preamble is not written.
        public func csv(columns: [String]? = nil) throws -> Data {
            try options.validate()
            let columns = columns ?? options.columns
            try PickPlace.validate(columns)
            let indices = columns.map { PickPlace.columns.firstIndex(of: $0)! }
            func line(_ cells: [String]) -> String {
                cells.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: options.separator) + "\r\n"
            }
            let header = columns.map { $0.hasSuffix("-X") || $0.hasSuffix("-Y") ? "\($0)(\(options.units.rawValue))" : $0 }
            return Data((line(header) + rows.map { row in line(indices.map { row.cells[$0] }) }.joined()).utf8)
        }
    }

    private static func validate(_ names: [String]) throws {
        let unknown = names.filter { !columns.contains($0) }
        guard unknown.isEmpty else { throw CommandError.invalidArgument("Unknown Pick and Place columns: " + unknown.joined(separator: ", ")) }
        guard !names.isEmpty, Set(names).count == names.count else { throw CommandError.invalidArgument("Pick and Place columns must be nonempty and distinct") }
    }

    /// The compiled parts behind each PCB component: linked unique ID, else identity path, else the unlinked name rule. Shared by
    /// Pick and Place and the assembly drawing so both agree on what a variant fits.
    static func matchedParts(board: Board, compiled: CompiledProject?) -> (ComponentID) -> [CompiledProject.Component] {
        let parts = compiled?.components ?? []
        let linked = Dictionary(grouping: parts.filter { $0.pcbUniqueID?.isEmpty == false }, by: { $0.pcbUniqueID! })
        let paths = Dictionary(grouping: parts, by: { $0.uniqueIDPath.uppercased() })
        // Without identity paths: `unlinkedParts` (a unique source name, else the physical one); output keeps the physical name.
        let slots = board.components.ids.map { Int($0.slot) }, columns = board.components.columns
        let unlinked = Dictionary(uniqueKeysWithValues: zip(slots, compiled?.unlinkedParts(slots.map {
            (columns.uniqueID[$0], columns.sourceDesignator[$0], columns.designator[$0]) }) ?? []))
        return { id in
            let c = board.components[id]
            return (c.flatMap { !$0.uniqueID.isEmpty ? linked[$0.uniqueID] : nil })
                ?? (c.flatMap { !$0.sourceUniqueID.isEmpty ? paths[$0.sourceUniqueID.uppercased()] : nil })
                ?? unlinked[Int(id.slot)].map { $0.map { parts[$0] } }
                ?? []
        }
    }

    /// Slots of the components every matched part of which is Not Fitted in `variant`.
    static func notFittedSlots(board: Board, compiled: CompiledProject, variant: String) -> Set<UInt32> {
        guard let v = compiled.variants.firstIndex(of: variant) else { return [] }
        let match = matchedParts(board: board, compiled: compiled)
        return Set(board.components.ids.filter { let m = match($0); return !m.isEmpty && m.allSatisfy { !$0.fitting[v] } }.map(\.slot))
    }

    /// `origin` is the Board6 user origin in ticks (`PcbDocument.fabricationOrigin`).
    public static func table(board: Board, origin: (x: Int64, y: Int64) = (0, 0), compiled: CompiledProject? = nil, variant: String? = nil,
                             text: PCBTextContext = .init(), options: Options = .init()) throws -> Table {
        try options.validate()
        let variantIndex: Int?
        if let variant {
            guard let index = compiled?.variants.firstIndex(of: variant) else { throw CommandError.invalidArgument("Unknown Pick and Place variant: \(variant)") }
            variantIndex = index
        } else { variantIndex = nil }
        let parts = compiled?.components ?? []
        let match = matchedParts(board: board, compiled: compiled)
        var resolver = text.resolver; resolver.variant = variant
        let comments = resolver.componentComments(in: board, boardName: text.boardName)
        let locale = Locale(identifier: "en_US_POSIX")
        func coordinate(_ ticks: Double, from origin: Int64, flipped: Bool = false) -> String {
            let value = (ticks - Double(origin)) / 10_000 * (options.units == .mm ? 0.0254 : 1) * (flipped ? -1 : 1)
            // No locale: C printf rounding of the binary value, as native (TI 1509.8515 mil is 1509.851, not 1509.852).
            return String(format: options.units == .mm ? "%.4f" : "%.3f", value == 0 ? 0 : value)
                + (options.showUnits ? options.units.rawValue : "")
        }
        // Bounding box of each component's pad locations (not pad extents: TI differs by up to 37 mil with extents).
        var padBox: [UInt32: (minX: Int64, minY: Int64, maxX: Int64, maxY: Int64)] = [:]
        let pads = board.pads.columns, owner = board.pads.header.component
        for s in 0..<board.pads.slotCount where board.pads.isLive(s) && owner[s] != .max {
            let (x, y) = (pads.x[s], pads.y[s])
            if let b = padBox[owner[s]] { padBox[owner[s]] = (min(b.minX, x), min(b.minY, y), max(b.maxX, x), max(b.maxY, y)) }
            else { padBox[owner[s]] = (x, y, x, y) }
        }
        var rows: [Row] = []
        for id in board.components.ids {
            try Task.checkCancellation()
            guard let c = board.components[id] else { continue }
            let matching = match(id)
            if let v = variantIndex, !matching.isEmpty, matching.allSatisfy({ !$0.fitting[v] }) { continue }
            // The PCB Type decides (not the schematic kind the BOM follows): Mechanical, Graphical and Net Tie (No BOM) are never
            // placed; Standard (No BOM) follows IncludeStandardNoBOM.
            if c.pickPlaceExcluded { continue }
            if !options.includeStandardNoBOM, !c.includedInBOM { continue }
            guard c.layer == PcbLayer(0x01000001) || c.layer == PcbLayer(0x0100FFFF) else {
                throw CommandError.invalidArgument("Pick and Place component \(c.designator) is not on TopLayer or BottomLayer")
            }
            guard c.rotation.isFinite else { throw CommandError.invalidArgument("Invalid Pick and Place rotation: \(c.designator)") }
            var rotation = c.rotation.truncatingRemainder(dividingBy: 360)
            if rotation < 0 { rotation += 360 }
            rotation = (rotation * 1000).rounded() / 1000
            // Native writes a stored 360 as "360" (goomba) and a stored 0 as "0".
            if rotation >= 360 || rotation == 0 { rotation = c.rotation == 360 ? 360 : 0 }
            var angle = String(format: "%.3f", locale: locale, rotation)
            while angle.last == "0" { angle.removeLast() }
            if angle.last == "." { angle.removeLast() }
            var comment = comments[id.slot] ?? "", description = c.sourceDescription
            if options.includeVariations, let variant, !matching.isEmpty {
                guard compiled?.variant == variant else { throw CommandError.invalidArgument("Compile the selected variant before exporting varied placement values") }
                let comments = Set(matching.map(\.comment))
                guard comments.count == 1 else { throw CommandError.invalidArgument("Conflicting Pick and Place comments: \(c.designator)") }
                comment = matching[0].comment
                description = matching[0].parameters.first { $0.key.caseInsensitiveCompare("Description") == .orderedSame }?.value ?? description
            }
            let center = padBox[id.slot].map { (Double($0.minX) / 2 + Double($0.maxX) / 2, Double($0.minY) / 2 + Double($0.maxY) / 2) }
                ?? (Double(c.x), Double(c.y))
            // Native Pick and Place (and IPC-2581) writes footprint spaces as underscores (goomba `10 MSOP`).
            rows.append(.init(designator: c.designator, comment: comment, layer: c.layer == PcbLayer(0x01000001) ? "TopLayer" : "BottomLayer",
                footprint: c.pattern.replacingOccurrences(of: " ", with: "_"),
                centerX: coordinate(center.0, from: origin.x), centerY: coordinate(center.1, from: origin.y, flipped: options.yFlip),
                rotation: angle, description: description,
                refX: coordinate(Double(c.x), from: origin.x), refY: coordinate(Double(c.y), from: origin.y, flipped: options.yFlip)))
        }
        return .init(rows: rows.sorted { CompiledProject.natural($0.designator, $1.designator) }, options: options)
    }
}

extension ProjectSession {
    public func pickPlaceTable(at path: String, variant: String? = nil, options: PickPlace.Options = .init()) async throws -> PickPlace.Table {
        let document = try await pcb(at: path).current.document
        if let problem = document.problems.first(where: { $0.path.caseInsensitiveCompare("Components6/Data") == .orderedSame && $0.reason.kind != "unknownLayer" }) {
            throw CommandError.invalidArgument("Pick and Place requires complete component decoding: \(problem)")
        }
        let board = document.board
        let compiled: CompiledProject?
        if !sheets.isEmpty || variant != nil {
            try requireOutputSheets()
            compiled = try await outputCompilation(variant: variant)
        } else { compiled = nil }
        let text = pcbTextContext(at: path), origin = try document.fabricationOrigin()
        return try await cancellableDetached { try PickPlace.table(board: board, origin: origin, compiled: compiled, variant: variant, text: text, options: options) }
    }
}
