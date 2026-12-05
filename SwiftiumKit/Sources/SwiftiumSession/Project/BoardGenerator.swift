import AltiumContainer
import AltiumFormats
import Foundation
import SwiftiumModel

/// A new, empty binary PcbDoc (plan start-page S4): a rounded-rectangle board of a given size or a standard form factor with its
/// outline on Mechanical 4 `Board`, the layers of a `.stackup` (default: the `4-layer` starter), default rules and non-plated mounting holes.
public enum BoardGenerator {
    /// Standard form factors; dimensions and hole positions in `spec`.
    public enum Standard: String, CaseIterable, Sendable, Codable {
        case rpiHat = "rpi-hat", arduinoUno = "arduino-uno", feather

        /// Size, corner radius, hole diameter and hole centres from the board's lower-left corner, in mm.
        public var spec: (width: Double, height: Double, cornerRadius: Double, holeDiameter: Double, holes: [(x: Double, y: Double)]) {
            switch self {
            // Raspberry Pi HAT board mechanical specification.
            case .rpiHat: (65, 56.5, 3, 2.75, [(3.5, 3.5), (61.5, 3.5), (3.5, 52.5), (61.5, 52.5)])
            // Arduino UNO R3 datasheet A000066.
            case .arduinoUno: (68.58, 53.34, 0, 3.2, [(13.97, 2.54), (15.24, 50.8), (66.04, 7.62), (66.04, 35.56)])
            // Adafruit Feather Specification.
            case .feather: (50.8, 22.86, 2.54, 2.54, [(2.54, 2.54), (48.26, 2.54), (2.54, 20.32), (48.26, 20.32)])
            }
        }
    }

    public struct Options: Sendable {
        /// Board size in mm; exactly one of a size and `standard`.
        public var width: Double?, height: Double?
        public var standard: Standard?
        /// Corner radius in mm; nil: the standard's, 0 for a custom size.
        public var cornerRadius: Double?
        /// Mounting hole diameter in mm; nil: the standard's holes, none for a custom size.
        public var holeDiameter: Double?
        /// Custom size: each hole centre's distance from the two nearest board edges, in mm.
        public var holeInset: Double?
        /// Default copper to board-edge clearance (Board Outline Clearance rule), in mm.
        public var edgeMargin: Double
        /// Layer stack; nil: the `4-layer` starter.
        public var stackup: StackupFile?
        /// Rule files merged in list order (`RuleMerge`) and imported in merge mode over the default rules.
        public var rules: [RuleFile]
        /// Mechanical 7 named `Templates` with the connector guides (`templateGuides`).
        public var templatesLayer: Bool
        /// The PcbDoc's display unit (Board6 `DISPLAYUNIT`); the template's unit for a template board.
        public var unit: LengthUnit

        public init(width: Double? = nil, height: Double? = nil, standard: Standard? = nil, cornerRadius: Double? = nil, holeDiameter: Double? = nil,
                    holeInset: Double? = nil, edgeMargin: Double = 0.25, stackup: StackupFile? = nil, rules: [RuleFile] = [], templatesLayer: Bool = true,
                    unit: LengthUnit = .mm) {
            self.width = width; self.height = height; self.standard = standard; self.cornerRadius = cornerRadius
            self.holeDiameter = holeDiameter; self.holeInset = holeInset; self.edgeMargin = edgeMargin; self.stackup = stackup; self.rules = rules
            self.templatesLayer = templatesLayer; self.unit = unit
        }
    }

    /// Mounting hole presets for the form (plan 3.5, ISO 273 medium clearance holes), diameter in mm; the inset default is the
    /// diameter + 1 mm (`defaultInset`).
    public static let holePresets: [(name: String, diameter: Double)] = [("M2", 2.2), ("M2.5", 2.7), ("M3", 3.2), ("M4", 4.3)]
    public static func defaultInset(diameter: Double) -> Double { diameter + 1 }

    /// The `Templates` layer content (positions below in mm from the board's lower-left corner), the kind a real board draws there (outlines
    /// and labels): a standard's connectors from its published spec; a custom size, a "Connectors" band 10 mm deep (less on a
    /// small board) inside the edge margin along each edge. The Arduino Uno datasheet A000066 gives only the outline and holes,
    /// so its board gets the named layer without guides.
    static func templateGuides(_ o: Options, width w: Double, height h: Double) -> [PcbDocument.NewBoardGuide] {
        func at(_ mm: Double) -> Int64 { corner + ticks(mm) }
        func box(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double) -> [PcbDocument.NewBoardGuide] {
            [(x0, y0, x1, y0), (x1, y0, x1, y1), (x1, y1, x0, y1), (x0, y1, x0, y0)].map { .line(x1: at($0.0), y1: at($0.1), x2: at($0.2), y2: at($0.3)) }
        }
        func label(_ x: Double, _ y: Double, _ text: String, rotation: Double = 0) -> PcbDocument.NewBoardGuide { .label(x: at(x), y: at(y), rotation: rotation, text: text) }
        switch o.standard {
        // Raspberry Pi HAT board mechanical specification (github.com/raspberrypi/hats, hat-board-mechanical.pdf): the 40-way GPIO
        // header centred 29 mm right of the left holes (x 32.5) on the top holes' line (y 52.5); 2 x 20 at 2.54 mm.
        case .rpiHat: return box(7.1, 49.96, 57.9, 55.04) + [label(7.1, 47.9, "GPIO 40-pin header")]
        // Adafruit Feather Specification (learn.adafruit.com/adafruit-feather/feather-specification): 16-pin strip on the bottom side
        // centred 1.0 in from the left edge, 12-pin strip on the top side centred 1.2 in, strips 0.8 in apart (0.05 in from the edges).
        case .feather: return box(5.08, 0, 45.72, 2.54) + [label(5.08, 3.3, "16-pin header")] + box(15.24, 20.32, 45.72, 22.86) + [label(15.24, 18.6, "12-pin header")]
        case .arduinoUno: return []
        case nil:
            let m = o.edgeMargin, d = min(10, (min(w, h) - 2 * m) / 4)
            guard d > 1 else { return [] }
            return box(m, m, w - m, h - m) + box(m + d, m + d, w - m - d, h - m - d)
                + [label(m + d + 2, m + d / 2 - 0.5, "Connectors"), label(m + d + 2, h - m - d / 2 - 0.5, "Connectors"),
                   label(m + d / 2 + 0.5, m + d + 2, "Connectors", rotation: 90), label(w - m - d / 2 + 0.5, m + d + 2, "Connectors", rotation: 90)]
        }
    }

    /// The board's lower-left corner, also its origin, in ticks (1000 mil).
    public static let corner: Int64 = 10_000_000

    /// Largest board side in mm that keeps `corner` + side within Int32 ticks.
    static let maxMM = Double(Int64(Int32.max) - corner) * 2.54e-6

    static func ticks(_ mm: Double) -> Int64 { Int64((mm / 2.54e-6).rounded()) }

    /// The resolved board: size, radius and hole centres in mm from the lower-left corner; refused when not a sensible board.
    public static func resolved(_ o: Options) throws -> (width: Double, height: Double, cornerRadius: Double, holeDiameter: Double, holes: [(x: Double, y: Double)]) {
        func bad(_ why: String) -> CommandError { .invalidArgument(why) }
        let base: (width: Double, height: Double, cornerRadius: Double, holeDiameter: Double, holes: [(x: Double, y: Double)])
        switch (o.standard, o.width, o.height) {
        case (let s?, nil, nil):
            guard o.holeInset == nil else { throw bad("A standard board has its own hole positions; --hole-inset applies to a custom size") }
            base = s.spec
        case (nil, let w?, let h?):
            guard w.isFinite, h.isFinite, w > 0, h > 0 else { throw bad("Board width and height must be positive") }
            var holes: [(x: Double, y: Double)] = []
            if let d = o.holeDiameter {
                guard let i = o.holeInset else { throw bad("Mounting holes need a hole inset") }
                guard i.isFinite, i > d / 2 else { throw bad("The hole inset must exceed the hole radius") }
                guard w - 2 * i > d, h - 2 * i > d else { throw bad("Four holes at that inset do not fit on the board") }
                holes = [(i, i), (w - i, i), (i, h - i), (w - i, h - i)]
            } else if o.holeInset != nil {
                throw bad("A hole inset needs a hole diameter")
            }
            base = (w, h, 0, o.holeDiameter ?? 0, holes)
        default:
            throw bad("Give a board width and height, or a standard")
        }
        // The corner offset plus the size must stay within the Int32 ticks the file stores; everything else lies inside the board.
        guard base.width <= maxMM, base.height <= maxMM else { throw bad("The board is too large") }
        let r = o.cornerRadius ?? base.cornerRadius, d = o.holeDiameter ?? base.holeDiameter
        guard r.isFinite, r >= 0, 2 * r <= min(base.width, base.height) else { throw bad("The corner radius must be between 0 and half the short side") }
        guard d.isFinite, d >= 0, base.holes.isEmpty || d > 0 else { throw bad("The hole diameter must be positive") }
        guard o.edgeMargin.isFinite, o.edgeMargin >= 0, 2 * o.edgeMargin < min(base.width, base.height) else { throw bad("The edge margin must be at least 0 and leave room on the board") }
        for h in base.holes {
            // Strictly inside the outline, rounded corners included.
            let dx = max(r - h.x, 0, h.x - (base.width - r)), dy = max(r - h.y, 0, h.y - (base.height - r))
            guard h.x - d / 2 > 0, h.x + d / 2 < base.width, h.y - d / 2 > 0, h.y + d / 2 < base.height,
                  dx == 0 || dy == 0 || (dx * dx + dy * dy).squareRoot() + d / 2 < r else { throw bad("A mounting hole does not fit inside the board outline") }
        }
        return (base.width, base.height, r, d, base.holes)
    }

    /// The generated PcbDoc bytes: reproducible (rule files add fresh `UNIQUEID`s only where one collides).
    public static func data(_ options: Options) async throws -> Data {
        let b = try resolved(options)
        let stack = try options.stackup?.stack ?? StackupFile.starterProfiles().first { $0.name == "4-layer" }!.file.stack
        let bytes = try PcbDocument.newBoard(x: corner, y: corner, width: ticks(b.width), height: ticks(b.height), cornerRadius: ticks(b.cornerRadius), stack: stack,
                                        holes: b.holes.map { .init(x: corner + ticks($0.x), y: corner + ticks($0.y), diameter: ticks(b.holeDiameter)) },
                                        edgeClearance: ticks(options.edgeMargin), outline: true,
                                        templates: options.templatesLayer ? templateGuides(options, width: b.width, height: b.height) : nil, mils: options.unit == .mil)
        guard !options.rules.isEmpty else { return bytes }
        let merge = try RuleMerge(options.rules.enumerated().map { .init(name: "Rules \($0.offset + 1)", file: $0.element) })
        let board = try await PcbDocument(data: bytes), edited = try board.applying([merge.importEdit(onto: board.board, replace: false)])
        // Reopened and compared with the edited rules, as a board save is.
        return try await PcbConstraintArchive(document: edited.board.document).savedData(edited)
    }

    /// Writes a new board to `url` through a staged write, verified by reopening it; the destination must not exist.
    public static func write(_ options: Options, to url: URL) async throws {
        guard url.pathExtension.lowercased() == "pcbdoc" else { throw CommandError.invalidArgument("Board filename must end in .PcbDoc") }
        let bytes = try await data(options)
        let check: @Sendable () throws -> Void = {
            if FileManager.default.fileExists(atPath: url.path) { throw CommandError.refused(reason: "\(url.lastPathComponent) already exists") }
        }
        try check()
        try await saveStaged(bytes, to: url, replacing: false, publication: { publish in try check(); try publish() }) { staged in
            guard staged == bytes, try await PcbDocument(data: staged).board.layerStack.copperLayerCount > 0 else {
                throw CommandError.refused(reason: "Board verification failed")
            }
            try check()
        }
    }
}
