import AltiumContainer
import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumFileIO
import SwiftiumModel

/// A standalone Layer Stack Manager `.stackup` file: read (bytes kept, so an unmodified file writes back identical),
/// taken from a board, or one of our generated starter stacks.
public struct StackupFile: Sendable {
    public var text: StackupText
    /// The file `text` was read from and its bytes; nil for generated and extracted stacks.
    public let source: URL?
    let readBytes: Data?

    public var stack: PcbLayerStack { text.stack }
    /// The file's via and back-drill span kinds (`Thru`, `Blind`, `Buried`, `Back drill`, `Type <n>`), for callers without AltiumFormats.
    public var spanKinds: [String] { text.spans.map(\.kind) }
    /// The same spans as drill pairs in the stack's Board6 `LAYERPAIR` token form (`TOP - MID1`, `MIDn` the copper layer id
    /// 0x01000001 + n), for the Drills page; an end that is no copper layer of the stack keeps its saved name (or `?`).
    public var drillPairs: [String] {
        let copper = stack.layers.filter(\.kind.isCopper)
        func token(_ name: String?) -> String {
            guard let id = copper.first(where: { $0.name == name })?.layerID, (0x0100_0001...0x0100_FFFF).contains(id) else { return name ?? "?" }
            return id == 0x0100_0001 ? "TOP" : id == 0x0100_FFFF ? "BOTTOM" : "MID\(id - 0x0100_0001)"
        }
        return text.spans.map { "\(token($0.first)) - \(token($0.last))" }
    }

    public init(text: StackupText) { self.text = text; source = nil; readBytes = nil }

    /// A new file for `stack` (generated or a board's): fresh document and stack ids, the layer GUIDs the stack has.
    public init(stack: PcbLayerStack) throws { try self.init(text: StackupText(stack: stack, guid: { "{\(UUID().uuidString)}" })) }

    public static func read(_ url: URL) throws -> StackupFile {
        let bytes = try InterruptedSave.read(url, backups: SafeWrite.backupDirectory)
        return StackupFile(text: try StackupText(data: bytes), source: url, readBytes: bytes)
    }

    private init(text: StackupText, source: URL, readBytes: Data) { self.text = text; self.source = source; self.readBytes = readBytes }

    /// The physical stack and impedance profiles of a binary PcbDoc's Board6, with one thru via span. Refused rather than
    /// written lossy: several substacks (rigid-flex) and blind, buried or back-drill spans (drill pairs not Top to Bottom), in
    /// Board6 keys or the embedded stack XML.
    public static func extract(fromPcbDoc url: URL) async throws -> StackupFile {
        let document = try await PcbDocument(contentsOf: url), stack = document.board.layerStack, name = url.lastPathComponent
        if let why = document.stackXMLRefusal { throw LibraryError.unsupported("\(name): \(why); only one rigid stack with a thru span can be extracted") }
        guard stack.copperLayerCount > 0 else { throw CommandError.refused(reason: "\(name) has no decoded layer stack") }
        let substacks = [#"^V9_SUBSTACK\d+_ID$"#, #"^LAYERSUBSTACK_V8_\d+ID$"#].map { pattern in
            stack.raw.count { $0.key.range(of: pattern, options: .regularExpression) != nil }
        }.max()!
        guard substacks <= 1 else { throw LibraryError.unsupported("\(name) has \(substacks) layer substacks (rigid-flex); only one rigid stack can be extracted") }
        let spans = stack.raw.filter { $0.key.hasPrefix("VIASPAN_") || $0.key.hasPrefix("DRILLPAIR_") }
        guard stack.drillPairs.allSatisfy({ $0.uppercased() == "TOP - BOTTOM" }),
              !spans.contains(where: { $0.key.hasPrefix("DRILLPAIR_") || ($0.key.hasSuffix("TYPE") && $0.value.trimmingCharacters(in: .whitespaces) != "0") }) else {
            throw LibraryError.unsupported("\(name) has blind, buried or back-drill spans; only a thru span can be extracted")
        }
        return try StackupFile(stack: stack)
    }

    /// Writes `file` to `url` through a staged write. An existing file is replaced only when it is the one `file` was read from
    /// and still holds the bytes read; otherwise the destination must not exist.
    public static func write(_ file: StackupFile, to url: URL) async throws {
        guard url.pathExtension.lowercased() == "stackup" else { throw CommandError.invalidArgument("Stackup filename must end in .stackup") }
        let bytes = file.text.data
        let replacing = file.source.map { $0.standardizedFileURL.resolvingSymlinksInPath() == url.standardizedFileURL.resolvingSymlinksInPath() } ?? false
        let check: @Sendable () throws -> Void = {
            if replacing {
                guard try Data(contentsOf: url) == file.readBytes else { throw CommandError.refused(reason: "\(url.lastPathComponent) changed on disk; read it again") }
            } else if FileManager.default.fileExists(atPath: url.path) {
                throw CommandError.refused(reason: "\(url.lastPathComponent) already exists")
            }
        }
        try check()
        // Checked again when publishing, after the staged bytes are verified: a file changed meanwhile is never replaced.
        try await InterruptedSave.mapping {
            try await saveStaged(bytes, to: url, replacing: replacing, publication: { publish in try check(); try publish() }) { staged in
                guard try StackupText(data: staged).data == bytes else { throw CommandError.refused(reason: "Stackup verification failed") }
                try check()
            }
        }
    }

    /// The Layer Stack editor's `edits` written to the `.stackup` at `url`: read, applied (`StackupText.apply`: only the edited
    /// values change), then one staged write that replaces the file only if it still holds the bytes read. A refused edit
    /// writes nothing; an edit to the saved value writes nothing either (false). `destination`: the edited file goes to that
    /// path instead (`write`: refused when it exists and is not `url`), `url` stays as it was.
    @discardableResult
    public static func edit(_ url: URL, _ edits: [PcbConstraintEdit], to destination: URL? = nil) async throws -> Bool {
        var file = try read(url)
        for edit in edits { try file.text.apply(edit) }
        guard file.text.data != file.readBytes else { return false }
        try await write(file, to: destination ?? url)
        return true
    }

    /// Our generated starters, as `(name, file)`: `2-layer`, `4-layer` (a 50 ohm single-ended and a 90 ohm differential profile
    /// on the outer layers, with Altium's own solution, `altiumSolved`) and `6-layer`, each about 1.6 mm. Generic typical values
    /// (1 oz outer and 0.5 oz inner copper, FR-4 Dk 4.2-4.5, LPI solder mask). Ids are fixed, so files are reproducible.
    public static func starterProfiles() throws -> [(name: String, file: StackupFile)] {
        let outer = 0.035, inner = 0.0175
        return [
            ("2-layer", try starter(seed: 2, copper: [("Top Layer", outer), ("Bottom Layer", outer)], dielectrics: [[(.core, 1.53, 4.5)]])),
            ("4-layer", try starter(seed: 4, copper: solvedBuildUp.copper, dielectrics: solvedBuildUp.dielectrics, impedance: true)),
            ("6-layer", try starter(seed: 6, copper: [("Top Layer", outer), ("GND", inner), ("Inner Signal 1", inner), ("Inner Signal 2", inner), ("PWR", inner), ("Bottom Layer", outer)],
                                    dielectrics: [[(.prepreg, 0.1, 4.2)], [(.core, 0.36, 4.5)], [(.prepreg, 0.54, 4.4)], [(.core, 0.36, 4.5)], [(.prepreg, 0.1, 4.2)]])),
        ]
    }

    /// The 4-layer starter's build-up: the one stack Altium solved for us.
    static let solvedBuildUp: (copper: [(name: String, mm: Double)], dielectrics: [[(kind: PcbLayerStack.Kind, mm: Double, dk: Double?)]]) =
        ([("Top Layer", 0.035), ("GND", 0.0175), ("PWR", 0.0175), ("Bottom Layer", 0.035)], [[(.prepreg, 0.2, 4.4)], [(.core, 1.1, 4.5)], [(.prepreg, 0.2, 4.4)]])

    /// Altium 26.1.1's update of the 4-layer starter's lines, verbatim, by
    /// `DIFFERENTIAL`: solved width, error, line type and `_ELECTRICPARAMS_` results. Never computed here.
    private static let altiumSolution: [String: (width: String, error: String, type: String, results: [(String, String)])] = [
        "False": ("0.3616969921875mm", "0.011542393063720624%", "Coated Microstrip",
                  [("Z", "49.99422880346814ohm"), ("TP", "5.96577527411698ns/m"), ("L", "298.262284365338nH/m"), ("C", "119.325698685185pF/m")]),
        "True": ("0.319352290039062mm", "0.0016205832809627434%", "Edge-Coupled Coated Microstrip",
                 [("Zdif", "89.99854147504713ohm"), ("Zo", "44.99927073752357ohm"), ("Ze", "60.948279615882115ohm"), ("TP", "5.5497190066414ns/m"),
                  ("L", "499.467682962479nH/m"), ("C", "61.6644110374892pF/m")]),
    ]

    /// `entries` with every `TRACEIMPEDANCE_V8_` line rewritten as Altium writes it after its update: after all the profiles
    /// (the writer's profile blocks end the file), keys in Altium's order, our ids, gap and mask thickness (`COATEDHEIGHT1/2`).
    static func altiumSolved(_ entries: [StackupText.Entry], mask: String) -> [StackupText.Entry] {
        var line: [String: String] = [:], out: [StackupText.Entry] = [], count = 0
        for e in entries {
            guard let r = e.key.firstMatch(of: /^TRACEIMPEDANCE_V8_(\d+)/) else { out.append(e); continue }
            line[e.key] = e.value; count = max(count, Int(r.1)! + 1)
        }
        for j in 0..<count {
            let t = "TRACEIMPEDANCE_V8_\(j)", solution = altiumSolution[line[t + "DIFFERENTIAL"] ?? ""]!
            let keys: [(String, String?)] = [("LAYERID", nil), ("SUBSTACKID", nil), ("PROFILEID", nil), ("DIFFERENTIAL", nil), ("BOTREFID", nil),
                                             ("TOPREFID", nil), ("WIDTH", solution.width), ("GAP", nil), ("CALCMODE", "1"), ("IMPEDANCEERROR", solution.error),
                                             ("TLTYPENAME", solution.type), ("HASPLATING", "False"), ("USESOLDERMASK", nil),
                                             ("COATEDHEIGHT1", mask), ("COATEDHEIGHT2", mask)] + solution.results.map { ("_ELECTRICPARAMS_\($0)", $1) }
            for (key, value) in keys { if let v = value ?? line[t + key] { out.append(.init(key: t + key, value: v)) } }
        }
        return out
    }

    private static func ticks(_ mm: Double) -> Int64 { Int64((mm / 2.54e-6).rounded()) }

    /// A stack from a material list: masks and overlays around `copper` (top to bottom) with `dielectrics[i]`, top to bottom,
    /// between copper `i` and `i + 1` (FR-4, Df 0.02; a nil Dk is refused by `StackupText`), named `Dielectric n` in running order; `seed`
    /// makes the fixed ids distinct per stack. The starters and the fab profiles' build-ups. `impedance` takes one dielectric
    /// beside each outer copper layer (the 4-layer starter).
    static func starter(seed: Int, copper: [(name: String, mm: Double)], dielectrics: [[(kind: PcbLayerStack.Kind, mm: Double, dk: Double?)]],
                                impedance: Bool = false) throws -> StackupFile {
        var n = 0
        func guid() -> String { n += 1; return String(format: "{%08X-5354-4B50-8000-%012X}", seed, n) }
        var layers: [PcbLayerStack.Layer] = []
        func add(_ name: String, _ id: UInt32, _ kind: PcbLayerStack.Kind, _ mm: Double?, material: String? = nil, dk: Double? = nil, df: Double? = nil, placement: Int? = nil) {
            layers.append(.init(row: layers.count, name: name, layerID: id, kind: kind, material: material, thicknessTicks: mm.map(ticks), dielectricConstant: dk,
                                componentPlacement: placement, copperOrientation: nil,
                                raw: [.init(key: "ID", value: guid())] + (df.map { [.init(key: "DIELLOSSTANGENT", value: String($0))] } ?? [])))
        }
        let mask = (mm: 0.01, dk: 3.5, df: 0.02)
        add("Top Overlay", 0x0103_0006, .overlay, nil)
        add("Top Solder", 0x0103_000A, .solderMask, mask.mm, material: "Solder Resist", dk: mask.dk, df: mask.df)
        var d = 0
        for (i, c) in copper.enumerated() {
            let last = i == copper.count - 1
            add(c.name, i == 0 ? 0x0100_0001 : last ? 0x0100_FFFF : 0x0100_0001 + UInt32(i), .signal, c.mm, placement: i == 0 ? 1 : last ? 2 : 0)
            for diel in last ? [] : dielectrics[i] {
                add("Dielectric \(d + 1)", 0x0104_0001 + UInt32(d), diel.kind, diel.mm, material: "FR-4", dk: diel.dk, df: 0.02)
                d += 1
            }
        }
        add("Bottom Solder", 0x0103_000B, .solderMask, mask.mm, material: "Solder Resist", dk: mask.dk, df: mask.df)
        add("Bottom Overlay", 0x0103_0007, .overlay, nil)
        var stack = PcbLayerStack(source: "LAYER_V8_", layers: layers, drillPairs: [], raw: [], issues: [])
        if impedance {
            // Outer microstrips over the first and last dielectric, referenced to the inner layer beside them.
            guard dielectrics[0].count == 1, dielectrics.last?.count == 1, let er = dielectrics[0][0].dk else {
                throw CommandError.invalidArgument("Impedance profiles need one dielectric of known Dk beside each outer layer")
            }
            let top = layers[2], bottom = layers[layers.count - 3], h = dielectrics[0][0].mm, t = copper[0].mm
            func profile(_ name: String, target: Double, gap: Double?) throws -> PcbLayerStack.ImpedanceProfile {
                let shape: ImpedanceStructure = gap.map { .differentialMicrostrip(width: 0.1, gap: $0, height: h, thickness: t, er: er) } ?? .microstrip(width: 0.1, height: h, thickness: t, er: er)
                let width = (try shape.solveWidth(target: target, in: 0.05...2.0) * 1000).rounded() / 1000
                var p = PcbLayerStack.ImpedanceProfile(id: guid())
                p.name = name;p.targetOhms = target; p.tolerancePercent = 10; p.isDifferential = gap != nil
                p.solutions = [(top, layers[4]), (bottom, layers[layers.count - 5])].enumerated().map { j, pair in
                    var s = PcbLayerStack.TraceSolution(id: j)
                    s.layer = PcbLayer(pair.0.layerID!)
                    if pair.0.row == top.row { s.bottomReference = PcbLayer(pair.1.layerID!) } else { s.topReference = PcbLayer(pair.1.layerID!) }
                    s.structureName = gap == nil ? "Surface Microstrip" : "Edge-Coupled Surface Microstrip"
                    s.widthTicks = ticks(width); s.gapTicks = gap.map(ticks); s.useSolderMask = false
                    return s
                }
                return p
            }
            stack.impedanceProfiles = [try profile("S50", target: 50, gap: nil), try profile("D90", target: 90, gap: 0.2)]
        }
        var text = try StackupText(stack: stack, guid: guid)
        // The layer rows are made from `copper` and `dielectrics` alone (ids aside): the same inputs are the same rows. Any other
        // stack keeps the closed-form geometry, which Altium asks to update.
        if impedance, "\(copper)" == "\(solvedBuildUp.copper)", "\(dielectrics)" == "\(solvedBuildUp.dielectrics)" {
            text.entries = altiumSolved(text.entries, mask: text.properties["LAYER_V8_1DIELHEIGHT"]!)  // row 1: Top Solder
        }
        return StackupFile(text: text)
    }
}
