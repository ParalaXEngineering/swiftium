import Foundation
import SwiftiumModel

/// Contract C5 (pcb-editor-contracts): the per-kind record encoders the PcbDoc preserving writer and the PcbLib footprint writer
/// share. `raw`: the row's own record (an edit), a template (clone and patch: a sibling's or the PcbLib footprint's bytes) or nil
/// (the PcbLib minimal form). `original`: the row `raw` encodes; nil for a new record (every field written). The PcbLib writer
/// maps `PcbWriteError.unsupported` to `LibraryError.unsupported` with the same text.
enum PcbRecordCodec {
    /// Which writer's rules a record follows. `.preserving`: the PcbDoc writer's patch of an opened row's own record: a via's
    /// span is always rewritten, a record too short for a Mechanical 17+ layer refuses, a
    /// changed hole shape sets the pad's square-hole byte, a text's box follows its frame. `.authoring`: the PcbLib writer's
    /// rules, also for a board row written from a template or from nothing (batch B structural saves, the S1 recipes): the row
    /// is validated as a new primitive, a short track, arc, fill or
    /// 226-byte text record grows for its V7 layer, a framed or inverted text refuses unless it clones a template with the same
    /// box (`text(keepingBox:)`: the box bytes stay the template's and follow a changed frame as `.preserving` does, DF-832).
    /// In both modes, via lands equal to the old diameter follow the new one.
    /// ponytail: the two rule sets are kept exactly as the writers had them (C5: bytes unchanged); unify once a native pair
    /// decides the growth rules.
    enum Mode { case preserving, authoring }

    /// Runs `body`, whose throws are `PcbWriteError` or a `LibraryError` from the library helpers, as a typed throw.
    private static func typed<T>(_ body: () throws -> T) throws(PcbWriteError) -> T {
        do { return try body() } catch let error as PcbWriteError { throw error } catch LibraryError.unsupported(let text) { throw .unsupported(text) } catch { throw .unsupported(String(describing: error)) }
    }

    /// `raw`, or the minimal form: the layer byte, the flags, 10 bytes of `FF` (no net, polygon or component, four opaque), zeros.
    static func encoder(_ raw: Data?, kind: UInt8, length: Int, header: PrimitiveHeader) throws -> RecordEncoder {
        if let raw { return RecordEncoder(bytes: raw) }
        guard let legacy = header.layer.legacyByte else { throw PcbWriteError.unsupported("Layer lacks legacy encoding") }
        var payload = Data(count: length)
        payload[0] = legacy; payload.replaceSubrange(1..<3, with: libraryLE(header.flags)); payload.replaceSubrange(3..<13, with: Data(repeating: 255, count: 10))
        return RecordEncoder(bytes: Data([kind]) + libraryLE(UInt32(length)) + payload)
    }

    /// The payload offset of sub-block `block` (after its length word) of a multi-block record (pads, texts).
    static func blockOffset(_ data: Data, block: Int) throws -> Int {
        var at = 1
        for _ in 0..<block {
            guard at + 4 <= data.count else { throw PcbWriteError.unsupported("PCB sub-block prefix") }
            let n = data.withUnsafeBytes { Int($0.le(at, UInt32.self)) }
            guard n <= data.count - at - 4 else { throw PcbWriteError.unsupported("PCB sub-block length") }
            at += 4 + n
        }
        guard at + 4 <= data.count else { throw PcbWriteError.unsupported("PCB sub-block prefix") }
        return at + 4
    }

    static func track(_ r: Track, original o: Track?, raw: Data?, mode: Mode = .authoring) throws(PcbWriteError) -> Data {
        try typed {
            if mode == .authoring { guard r.width > 0 else { throw PcbWriteError.unsupported("Track width must be positive") } }
            var e = try encoder(raw, kind: 4, length: 45, header: r.header)
            try e.header(r.header, original: o?.header ?? r.header, v7At: 41, upgrade: mode == .authoring)
            for (at, v) in [(13, r.startX), (17, r.startY), (21, r.endX), (25, r.endY), (29, r.width)] { try e.coord(v, at: at) }
            return e.bytes
        }
    }

    static func arc(_ r: Arc, original o: Arc?, raw: Data?, mode: Mode = .authoring) throws(PcbWriteError) -> Data {
        try typed {
            if mode == .authoring { guard r.radius > 0, r.width > 0 else { throw PcbWriteError.unsupported("Arc radius/width must be positive") } }
            var e = try encoder(raw, kind: 1, length: 56, header: r.header)
            try e.header(r.header, original: o?.header ?? r.header, v7At: 52, upgrade: mode == .authoring)
            for (at, v) in [(13, r.centerX), (17, r.centerY), (21, r.radius), (41, r.width)] { try e.coord(v, at: at) }
            try e.double(r.startAngle, at: 25); try e.double(r.endAngle, at: 33)
            return e.bytes
        }
    }

    static func fill(_ r: Fill, original o: Fill?, raw: Data?, mode: Mode = .authoring) throws(PcbWriteError) -> Data {
        try typed {
            var e = try encoder(raw, kind: 6, length: 46, header: r.header)
            try e.header(r.header, original: o?.header ?? r.header, v7At: 42, upgrade: mode == .authoring)
            for (at, v) in [(13, r.x1), (17, r.y1), (21, r.x2), (25, r.y2)] { try e.coord(v, at: at) }
            try e.double(r.rotation, at: 29)
            return e.bytes
        }
    }

    /// A new via (raw nil) is Altium's current 321-byte block with its default plane and relief values,
    /// no pad/via template GUIDs, unset hole tolerances, no polygon-connect overrides and a through drill pair.
    static func via(_ r: Via, original o: Via?, raw: Data?, mode: Mode = .authoring) throws(PcbWriteError) -> Data {
        try typed {
            guard r.nativeStackMode == o?.nativeStackMode else {
                throw PcbWriteError.unsupported(mode == .authoring ? "Changing or creating native via stack mode" : "Changing native via stack mode")
            }
            guard r.nativeStackMode == nil || r.diameter == o?.diameter else { throw PcbWriteError.unsupported("Per-layer via diameters") }
            guard r.removedLands == (raw == nil ? 0 : o?.removedLands) else { throw PcbWriteError.unsupported("Changing removed via lands") }
            var raw = raw
            if mode == .authoring {
                // New or edited values only: stored records keep whatever they hold.
                guard r.header.layer == o?.header.layer || r.header.layer == PcbLayer(0x0103_000F) else { throw PcbWriteError.unsupported("A via is on Multi-Layer") }
                guard (r.diameter, r.holeSize) == (o?.diameter, o?.holeSize) || (r.holeSize > 0 && r.diameter > r.holeSize) else {
                    throw PcbWriteError.unsupported("Via hole must be positive and smaller than its diameter")
                }
                if raw == nil {
                    guard let mask = r.mask, mask.paste == 0, mask.pasteMode == 0, mask.fromHole != nil, mask.bottomSolder != nil, mask.linked != nil else {
                        throw PcbWriteError.unsupported("New via needs complete solder mask settings")
                    }
                    var e = try encoder(nil, kind: 3, length: 321, header: r.header)
                    for (at, v) in [(32, 100_000), (38, 100_000), (42, 200_000), (46, 200_000)] { try e.coord(Int64(v), at: at) }
                    e.integer(UInt8(4), at: 36); e.integer(UInt32(0x0103_000F), at: 203); e.integer(UInt32(42), at: 254)
                    e.integer(Int32.max, at: 291); e.integer(Int32.max, at: 295); e.integer(UInt32(30), at: 304); e.integer(UInt32(9), at: 308); e.integer(UInt8(1), at: 320)
                    raw = e.bytes
                }
            }
            var e = RecordEncoder(bytes: raw!)
            let length = e.bytes.withUnsafeBytes { Int($0.le(1, UInt32.self)) }
            // An opened row's mask presence is its record's: a mask added to a record without those fields refuses.
            try e.mask(r.mask, original: o == nil ? r.mask : o!.mask, via: true)
            try e.header(r.header, original: o?.header ?? r.header, v7At: 203)
            for (at, v) in [(13, r.x), (17, r.y), (21, r.diameter), (25, r.holeSize)] { try e.coord(v, at: at) }
            switch mode {
            case .preserving:
                for (offset, layer) in [(29, r.startLayer), (30, r.endLayer)] {
                    guard let legacy = (0...82).first(where: { PcbLayer(legacy: UInt8($0)) == layer }) else { throw PcbWriteError.unsupported("via span layer") }
                    e.integer(UInt8(legacy), at: offset)
                }
            case .authoring:
                if (r.startLayer, r.endLayer) != (o?.startLayer, o?.endLayer) {
                    let span = [r.startLayer, r.endLayer].map { layer in (1...32).first { PcbLayer(legacy: UInt8($0)) == layer } }
                    guard let start = span[0], let end = span[1], start < end else { throw PcbWriteError.unsupported("A via spans copper layers from its start down to its end") }
                    e.integer(UInt8(start), at: 29); e.integer(UInt8(end), at: 30)
                }
            }
            // The per-layer lands (@75) and stack entries (@254) repeat the diameter: they follow it where they held the old one, in
            // both modes (Altium 26.1.1: a board whose @21 alone changed reopens with the old 22 mil lands).
            let before = o?.diameter ?? 0
            if r.diameter != before, length >= 203 {
                guard e.bytes[5 + 74] == 0 else { throw PcbWriteError.unsupported("Per-layer via diameters") }
                for i in 0..<32 where e.bytes.withUnsafeBytes({ $0.le(5 + 75 + 4 * i, Int32.self) }) == before { try e.coord(r.diameter, at: 75 + 4 * i) }
                if length >= 254 {
                    let (count, size) = e.bytes.withUnsafeBytes { (Int($0.le(5 + 246, UInt32.self)), Int($0.le(5 + 250, UInt32.self))) }
                    guard count == 0 || size == 9, 254 + count * 9 <= length else { throw PcbWriteError.unsupported("Via stack table") }
                    for i in 0..<count where e.bytes.withUnsafeBytes({ $0.le(5 + 258 + 9 * i, Int32.self) }) == before { try e.coord(r.diameter, at: 258 + 9 * i) }
                }
            }
            return e.bytes
        }
    }

    /// `stacks`: the board's pad stacks (`Board.padStacks`), `originalStacks` the opened ones. A new pad (raw nil) gets the
    /// PcbLib minimal form: an empty designator, the usual sub-blocks 2-4, a 63, 120 or 170-byte main block, no sub-block 6.
    static func pad(_ r: Pad, original o: Pad?, raw: Data?, stacks: [PadStack], originalStacks: [PadStack], mode: Mode = .authoring) throws(PcbWriteError) -> Data {
        try typed {
            var raw = raw
            if mode == .authoring {
                // B1926: a hole-only pad (every size 0 or below, a hole) is Altium's mounting-hole form: 67 pads of size 0 in 5
                // corpus boards, 14 non-plated of size -110000 (Einsy_Rambo, J19) and 4 of -590551 (Einsy_Rambo_Panel); none with such a size and no hole or only some.
                let sizes = [r.top.sizeX, r.top.sizeY, r.middle.sizeX, r.middle.sizeY, r.bottom.sizeX, r.bottom.sizeY]
                guard sizes.allSatisfy({ $0 > 0 }) || (sizes.allSatisfy({ $0 <= 0 }) && r.holeSize > 0), r.holeSize >= 0, r.stackMode <= 2 else {
                    throw PcbWriteError.unsupported("Invalid pad size/stack")
                }
                if raw == nil {
                    guard r.stack == nil, r.stackMode < 2, r.mask?.bottomSolder == nil, r.mask?.linked == nil else { throw PcbWriteError.unsupported("New pad needs a supported simple/top-middle-bottom stack") }
                    let length = r.mask == nil ? 63 : (r.mask?.fromHole == nil ? 120 : 170)
                    let main = try encoder(nil, kind: 2, length: length, header: r.header).bytes.dropFirst(1)
                    var generated = Data([2])
                    generated += libraryLE(UInt32(1)) + Data([0])
                    generated += libraryLE(UInt32(1)) + Data([0])
                    generated += libraryLE(UInt32(5)) + Data([4, 124, 38, 124, 48]); generated += libraryLE(UInt32(1)) + Data([0])
                    generated.append(contentsOf: main); generated += libraryLE(UInt32(0)); raw = generated
                }
            } else {
                guard r.stack == o?.stack else { throw PcbWriteError.unsupported("pad stack reassignment") }
            }
            var e = RecordEncoder(bytes: raw!)
            try e.pstring(r.designator, block: 0)
            e.payload = try blockOffset(e.bytes, block: 4)
            try e.mask(r.mask, original: o == nil ? r.mask : o!.mask, via: false)
            try e.header(r.header, original: o?.header ?? r.header, v7At: 114)
            for (at, v) in [(13, r.x), (17, r.y), (21, r.top.sizeX), (25, r.top.sizeY), (29, r.middle.sizeX), (33, r.middle.sizeY), (37, r.bottom.sizeX), (41, r.bottom.sizeY), (45, r.holeSize)] { try e.coord(v, at: at) }
            e.integer(r.top.shape, at: 49); e.integer(r.middle.shape, at: 50); e.integer(r.bottom.shape, at: 51)
            try e.double(r.rotation, at: 52)
            e.boolean(r.plated, at: 60)
            e.integer(r.stackMode, at: 62)
            if let index = r.stack {
                switch mode {
                // A copied stack (`LibraryEdit.replacePadStack`) rewrites the record's own block; adding a block is unsupported.
                case .authoring: guard Int(index) < stacks.count, o?.stack != nil else { throw PcbWriteError.unsupported("Pad stack reference/reassignment") }
                case .preserving: guard Int(index) < stacks.count else { throw PcbWriteError.unsupported("invalid pad stack reference") }
                }
                let stack = stacks[Int(index)]
                let at = try blockOffset(e.bytes, block: 5)
                e.payload = at
                try e.padStack(stack)
                // A changed hole shape sets the square-hole byte of a block of 636 bytes or more (pcb-editing `#pad-hole-stack`); a
                // record written from its row (authoring: an appended pad's own stack, DF-835) takes it from the stack's hole shape.
                // (authoring first: a PcbLib pad's own record, t21-ecofirst, names a stack of its library, not of `originalStacks`.)
                if mode == .authoring || o?.stack.map({ originalStacks[Int($0)].holeShape != stack.holeShape }) == true,
                   e.bytes.withUnsafeBytes({ Int($0.le(at - 4, UInt32.self)) }) >= 636 {
                    e.integer(RecordEncoder.squareHoleFlag(stack.holeShape), at: 261)
                }
            } else if mode == .authoring, o?.stack != nil { throw PcbWriteError.unsupported("Removing pad stack") }
            return e.bytes
        }
    }

    /// A new text's record: the 230-byte main block (no wide index, @115 = -1) and an empty 8-bit string block.
    static func minimalText(_ header: PrimitiveHeader) throws(PcbWriteError) -> Data {
        try typed {
            var e = RecordEncoder(bytes: try encoder(nil, kind: 5, length: 230, header: header).bytes + libraryLE(UInt32(1)) + Data([0]))
            e.integer(Int32(-1), at: 115)
            return e.bytes
        }
    }

    /// `string`: the text stored in block 1 (the 8-bit copy); nil keeps the stored bytes. `lossy`: the PcbLib fallback for a
    /// text outside Windows-1252 (`?` for other characters, 255 bytes), which the wide entry then carries. `wideIndex`: a
    /// WideStrings index stored at @115 (a new or newly taken entry). The writers decide both from the stored index at @115 and
    /// their wide-string streams (WideStrings6 records, the footprint's `ENCODEDTEXT<i>` block). `keepingBox` (authoring, a board
    /// clone of framed or inverted template `o` whose bytes are `raw`, DF-832): the template's box bytes (@110, @111, @123, @124,
    /// @128, @132, @230, @231, @240) are kept and the frame and snap point follow the row as in `.preserving` mode.
    static func text(_ r: PcbText, original o: PcbText?, raw: Data?, string: String?, lossy: Bool = false, wideIndex: Int32? = nil, mode: Mode = .authoring, keepingBox: Bool = false) throws(PcbWriteError) -> Data {
        try typed {
            // B1929: height 0 is stored by Altium (DM3370 J1's CONNECTOR B/C); preserving mode never checked it.
            if mode == .authoring { guard r.height >= 0, r.strokeWidth >= 0, r.kind <= 1, r.font.utf16.count <= 32 else { throw PcbWriteError.unsupported("Text kind/font/size unsupported") } }
            var e = RecordEncoder(bytes: try raw ?? minimalText(r.header))
            let length = e.bytes.withUnsafeBytes { Int($0.le(1, UInt32.self)) }
            if mode == .authoring, !keepingBox {
                let unsupported = (length > 110 && e.bytes[115] != 0) || (length > 123 && e.bytes[128] != 0) || (length > 230 && e.bytes[235] != 0)
                guard !unsupported else { throw PcbWriteError.unsupported("Inverted/framed text needs a box-aware encoder") }
            }
            let box = mode == .preserving || keepingBox
            if let wideIndex { e.integer(wideIndex, at: 115) }
            if let string { try e.pstring(string, block: 1, lossy: lossy) }
            e.integer(r.kind, at: length >= 161 ? 160 : 43)
            if length >= 161 {
                if mode == .authoring { e.boolean(r.kind == 1, at: 43) } else if r.kind != o?.kind { e.integer(UInt8(r.kind == 1 ? 1 : 0), at: 43) }
            }
            if length >= 110 {
                let units = Array(r.font.utf16)
                guard units.count <= 32 else { throw PcbWriteError.unsupported("font name too long") }
                for (i, unit) in units.enumerated() { e.integer(unit, at: 46 + 2 * i) }
                if units.count < 32 { e.integer(UInt16(0), at: 46 + 2 * units.count) }
            } else if r.font != o?.font { throw PcbWriteError.unsupported(mode == .authoring ? "Legacy text font change" : "font name absent") }
            // ponytail: a text shorter than 226 bytes also lacks font and barcode fields; it keeps refusing Mechanical 17+.
            try e.header(r.header, original: o?.header ?? r.header, v7At: 226, upgrade: mode == .authoring && length >= 226)
            for (at, v) in [(13, r.x), (17, r.y), (21, r.height), (36, r.strokeWidth)] { try e.coord(v, at: at) }
            if mode == .authoring, let font = r.strokeFont { e.integer(font, at: 25) }
            // pcb-paste C2: a new text cloned from a sibling takes its own bold and italic (a pasted stroke comment next to a bold
            // TrueType designator reread bold).
            if mode == .authoring, length > 45 { e.boolean(r.bold, at: 44); e.boolean(r.italic, at: 45) }
            try e.double(r.rotation, at: 27)
            e.boolean(r.mirrored, at: 35)
            e.boolean(r.isComment, at: 40)
            e.boolean(r.isDesignator, at: 41)
            if box, r.frame != o?.frame {
                // An inverted text's rectangle shares the box bytes (@111, @124, @128): only its justification changes.
                var kept = r.frame; kept?.justification = o?.frame?.justification ?? 0
                guard r.inverted == nil || kept == o?.frame else { throw PcbWriteError.unsupported("inverted text box") }
                try e.textFrame(r.frame, length: length)
            }
            // A framed text's snap point @244/@248 is its box's justification point J, from which Altium 26.1.1 re-derives (X, Y) on
            // load: it follows every change of position, rotation, mirroring or box, or the text jumps back.
            if box, length >= 252, let f = r.frame,
               o.map({ ($0.x, $0.y, $0.rotation, $0.mirrored) != (r.x, r.y, r.rotation, r.mirrored) || $0.frame != r.frame }) ?? true {
                let j = Int(f.justification), (col, row) = (1...9).contains(j) ? ((j - 1) / 3, (j - 1) % 3) : (0, 2)
                let dx = Double(col) / 2 * Double(f.width) * (r.mirrored ? -1 : 1), dy = Double(2 - row) / 2 * Double(f.height)
                let a = r.rotation * .pi / 180
                try e.coord(r.x + Int64((dx * cos(a) - dy * sin(a)).rounded()), at: 244)
                try e.coord(r.y + Int64((dx * sin(a) + dy * cos(a)).rounded()), at: 248)
            }
            // B1444: an unframed text with @240 = 1 is re-derived from J too (2026-11-21 re-saves: placed texts jumped to their
            // template's J, moved or turned texts back to the old one). Altium writes an unframed text either so or with
            // @240 = 0 and J = (X, Y) (63,728 of its saved texts, none moved on load). A new text (a clone, a library row) takes the
            // latter; an edit carries J with the text (its offset turned and mirrored in the text frame), the stored justification kept.
            // Authoring always writes it (inverted texts and copies on their template included); a copy loses the template's justification.
            if length >= 252, r.frame == nil,
               mode == .authoring || (r.inverted == nil && (o.map { ($0.x, $0.y, $0.rotation, $0.mirrored) != (r.x, r.y, r.rotation, r.mirrored) } ?? true)) {
                if mode == .authoring || o == nil {
                    e.integer(UInt8(0), at: 240)
                    try e.coord(r.x, at: 244); try e.coord(r.y, at: 248)
                } else if let o {
                    let j = e.bytes.withUnsafeBytes { (Double($0.le(e.payload + 244, Int32.self)) - Double(o.x), Double($0.le(e.payload + 248, Int32.self)) - Double(o.y)) }
                    let a = o.rotation * .pi / 180, b = r.rotation * .pi / 180
                    var lx = j.0 * cos(a) + j.1 * sin(a)
                    let ly = -j.0 * sin(a) + j.1 * cos(a)
                    if o.mirrored != r.mirrored { lx = -lx }
                    try e.coord(r.x + Int64((lx * cos(b) - ly * sin(b)).rounded()), at: 244)
                    try e.coord(r.y + Int64((lx * sin(b) + ly * cos(b)).rounded()), at: 248)
                }
            }
            return e.bytes
        }
    }

    /// `outline` and `holes`: the region's points (the writer checks the pool references). Authoring rebuilds the vertex section
    /// (a new region from the 22-byte minimal form with its `KIND` and `V7_LAYER` properties, trailing opaque bytes kept);
    /// preserving patches the opened record in place, resizing a contour whose vertex count changed (poly-mirror U2c: beside a
    /// pending component move too).
    static func region(_ r: Region, original o: Region?, raw: Data?, outline: ArraySlice<ContourPoint>, holes: [ArraySlice<ContourPoint>], mode: Mode = .authoring) throws(PcbWriteError) -> Data {
        try typed {
            switch mode {
            case .authoring:
                guard outline.count >= 3 else { throw PcbWriteError.unsupported("Region contour requires three vertices") }
                return try outlineRecord(r.header, kind: r.kind, layerByte: r.layerByte, original: o.map { ($0.header, $0.kind, $0.layerByte) }, raw: raw,
                                         outline: libraryLE(UInt32(outline.count)) + points(outline), holes: holes, shape: false)
            case .preserving:
                guard let raw, let o else { throw PcbWriteError.unsupported("region record origin") }
                var e = RecordEncoder(bytes: raw)
                try e.outlineLayer(r.header.layer, byte: r.layerByte, resizable: true, anyMechanical: true)
                try e.outlineKind(r.kind, original: o.kind)
                try e.header(PcbDocument.outlineHeader(r.header, o.header), original: o.header)
                try outlines(&e, plain: outline, shape: nil, holes: holes, resizable: true)
                return e.bytes
            }
        }
    }

    /// A new shape-based region record (the PcbDoc structural save of a region's twin): its template `raw` or the 22-byte minimal form,
    /// rebuilt as `region`'s authoring branch does, the outline as N then its N + 1 stored 37-byte vertices (`outline` holds the
    /// closing copy, as `Board.shapeOutlines` stores it), then the holes.
    static func shapeRegion(_ r: ShapeBasedRegion, original o: ShapeBasedRegion?, raw: Data?, outline: ArraySlice<ShapeVertex>, holes: [ArraySlice<ContourPoint>]) throws(PcbWriteError) -> Data {
        try typed {
            guard outline.count >= 4 else { throw PcbWriteError.unsupported("Region contour requires three vertices") }
            var vertices = libraryLE(UInt32(outline.count - 1))
            for v in outline {
                vertices.append(v.isArc ? 1 : 0)
                for value in [v.x, v.y, v.centerX, v.centerY, v.radius] {
                    guard let stored = Int32(exactly: value) else { throw PcbWriteError.outOfRange("shape vertex coordinate") }
                    vertices += libraryLE(stored)
                }
                vertices += libraryLE(v.startAngle.bitPattern) + libraryLE(v.endAngle.bitPattern)
            }
            return try outlineRecord(r.header, kind: r.kind, layerByte: r.layerByte, original: o.map { ($0.header, $0.kind, $0.layerByte) }, raw: raw, outline: vertices, holes: holes, shape: true)
        }
    }

    /// `points` as stored plain vertices (two `float64le` each).
    private static func points(_ points: ArraySlice<ContourPoint>) throws -> Data {
        var data = Data()
        for p in points {
            guard FractionalCoord(exactly: p.x.doubleValue) == p.x, FractionalCoord(exactly: p.y.doubleValue) == p.y else { throw PcbWriteError.unsupported("Fractional region point cannot be represented exactly") }
            data += libraryLE(p.x.doubleValue.bitPattern) + libraryLE(p.y.doubleValue.bitPattern)
        }
        return data
    }

    /// The authoring rebuild of a region record: `raw` (a template, on the row's layer) or the 22-byte minimal
    /// form with its `KIND` and `V7_LAYER` properties; the header, kind and hole count patched, the vertex section replaced by
    /// `outline` (count and vertices, encoded) and `holes`, the template's trailing opaque bytes kept. `shape`: the template stores
    /// N + 1 37-byte outline vertices (a shape-based region), else N 16-byte ones.
    private static func outlineRecord(_ header: PrimitiveHeader, kind: UInt8, layerByte: UInt8?, original o: (header: PrimitiveHeader, kind: UInt8, layerByte: UInt8?)?,
                                      raw: Data?, outline: Data, holes: [ArraySlice<ContourPoint>], shape: Bool) throws -> Data {
        var e: RecordEncoder
        if let raw { e = RecordEncoder(bytes: raw) } else {
            e = try encoder(nil, kind: 11, length: 22, header: header)
            guard let token = header.layer.token(preferred: "TOP", anyMechanical: true) else { throw PcbWriteError.unsupported("Region layer has no saved token") }
            let p = try libraryPropertyEdits(Data([0]), ["KIND": String(kind), "V7_LAYER": token])
            e.integer(UInt32(p.count), at: 18); e.bytes += p + libraryLE(UInt32(0))
            e.bytes.replaceSubrange(1..<5, with: libraryLE(UInt32(e.bytes.count - 5)))
        }
        if let o, header.layer != o.header.layer {
            // DF-136: a plain region (KIND 0) moves to another layer as a flip does (`RecordEncoder.outlineLayer`); a shape twin keeps its layer.
            guard raw != nil, !shape else { throw PcbWriteError.unsupported("Region layer change") }
            guard kind == 0, o.kind == 0 else { throw PcbWriteError.unsupported("Only a plain region (not a cutout) can change layer") }
            guard let byte = header.layer.legacyByte else { throw PcbWriteError.unsupported("Region layer has no saved layer byte") }
            // Without the token the reader takes the byte's layer: a layer the byte cannot name (Mechanical 17+) needs it.
            let token = e.bytes.withUnsafeBytes { Values(UnsafeRawBufferPointer(rebasing: $0[27..<min($0.count, 27 + Int($0.le(23, UInt32.self)))]), ["V7_LAYER"])[0] != nil }
            guard token || PcbLayer(legacy: byte) == header.layer else { throw PcbWriteError.unsupported("Region record has no V7_LAYER property for its layer") }
            try e.outlineLayer(header.layer, byte: byte, resizable: true, anyMechanical: true)
        } else if let o {
            // A footprint region moved back to its layer has no byte (`Library.replace`): the record keeps its own.
            guard layerByte == o.layerByte || (!shape && layerByte == nil) else { throw PcbWriteError.unsupported("Region layer change") }
        }
        try e.header(o.map { PcbDocument.outlineHeader(header, $0.header) } ?? header, original: o?.header ?? header)
        if raw != nil, let o { try e.outlineKind(kind, original: o.kind) }
        e.integer(UInt16(holes.count), at: 14)
        let endProperties = e.bytes.withUnsafeBytes { 22 + Int($0.le(23, UInt32.self)) }
        // Preserve trailing opaque bytes after the old outline and holes.
        var tail = Data()
        if let raw {
            let end = raw.withUnsafeBytes { 22 + Int($0.le(23, UInt32.self)) }
            var at = end + 4
            let count = raw.withUnsafeBytes { Int($0.le(5 + end, UInt32.self)) }; at += shape ? (count + 1) * 37 : count * 16
            let holes = raw.withUnsafeBytes { Int($0.le(19, UInt16.self)) }
            for _ in 0..<holes {
                guard 5 + at + 4 <= raw.count else { throw PcbWriteError.unsupported("Region framing") }
                let n = raw.withUnsafeBytes { Int($0.le(5 + at, UInt32.self)) }; at += 4 + n * 16
            }
            guard 5 + at <= raw.count else { throw PcbWriteError.unsupported("Region framing") }; tail = Data(raw.dropFirst(5 + at))
        }
        var record = Data(e.bytes.prefix(5 + endProperties)) + outline
        for points in holes {
            guard points.count >= 3 else { throw PcbWriteError.unsupported("Region contour requires three vertices") }
            record += libraryLE(UInt32(points.count)) + (try Self.points(points))
        }
        record += tail; record.replaceSubrange(1..<5, with: libraryLE(UInt32(record.count - 5))); return record
    }

    /// The PcbDoc writer's in-place outline patch: `plain` points or `shape` vertices, then `holes`.
    /// `resizable`: an outline whose vertex count changed resizes the record (count updated) instead of refusing.
    static func outlines(_ e: inout RecordEncoder, plain: ArraySlice<ContourPoint>?, shape: ArraySlice<ShapeVertex>?, holes: [ArraySlice<ContourPoint>], resizable: Bool = false) throws {
        var at = e.bytes.withUnsafeBytes { 22 + Int($0.le(e.payload + 18, UInt32.self)) }
        let count = e.bytes.withUnsafeBytes { Int($0.le(e.payload + at, UInt32.self)) }
        at += 4
        /// Resizes the outline's `stored` vertices of `size` bytes to `new`, writing `newCount` as the count before them.
        func resize(stored: Int, new: Int, size: Int, count newCount: Int) throws {
            guard resizable else { throw PcbWriteError.unsupported(shape == nil ? "contour vertex count changed" : "shape vertex count changed") }
            guard new > 0, let n = UInt32(exactly: newCount) else { throw PcbWriteError.unsupported("empty outline") }
            // Each vertex starts from the stored bytes at its index (the closing one from the stored closing one), else zero.
            let old = e.bytes.subdata(in: e.payload + at..<e.payload + at + size * stored)
            var grown = Data()
            for i in 0..<new {
                let from = shape != nil && i == new - 1 ? stored - 1 : i
                grown += from < stored ? old.subdata(in: from * size..<(from + 1) * size) : Data(count: size)
            }
            e.bytes.replaceSubrange(e.payload + at..<e.payload + at + size * stored, with: grown)
            e.integer(n, at: at - 4)
            let length = e.bytes.withUnsafeBytes { Int($0.le(e.payload - 4, UInt32.self)) }
            e.integer(UInt32(length + size * (new - stored)), at: -4)
        }
        func contour(_ points: ArraySlice<ContourPoint>, count: Int, outline: Bool = false) throws {
            if outline, points.count != count { try resize(stored: count, new: points.count, size: 16, count: points.count) }
            guard points.count == count || outline else { throw PcbWriteError.unsupported("contour vertex count changed") }
            for point in points {
                guard FractionalCoord(exactly: point.x.doubleValue) == point.x,
                      FractionalCoord(exactly: point.y.doubleValue) == point.y else {
                    throw PcbWriteError.outOfRange("fractional coordinate cannot be represented exactly")
                }
                try e.double(point.x.doubleValue, at: at); try e.double(point.y.doubleValue, at: at + 8)
                at += 16
            }
        }
        if let shape {
            let points = shape
            if points.count != count + 1 { try resize(stored: count + 1, new: points.count, size: 37, count: points.count - 1) }
            for point in points {
                // Preserve noncanonical booleans when their meaning is unchanged.
                if (e.bytes[e.payload + at] != 0) != point.isArc { e.integer(UInt8(point.isArc ? 1 : 0), at: at) }
                for (offset, value) in [(1, point.x), (5, point.y), (9, point.centerX), (13, point.centerY), (17, point.radius)] { try e.coord(value, at: at + offset) }
                try e.double(point.startAngle, at: at + 21); try e.double(point.endAngle, at: at + 29)
                at += 37
            }
        } else if let plain { try contour(plain, count: count, outline: resizable) }
        let holeCount = e.bytes.withUnsafeBytes { Int($0.le(e.payload + 14, UInt16.self)) }
        guard holes.count == holeCount else { throw PcbWriteError.unsupported("hole count changed") }
        for hole in holes {
            let n = e.bytes.withUnsafeBytes { Int($0.le(e.payload + at, UInt32.self)) }; at += 4
            try contour(hole, count: n)
        }
    }
}

/// Side streams keyed by primitive ordinals (the 0-based record position in a stream), renumbered after records were removed
/// or appended: the PcbLib footprint storages (one `Data` stream, global ordinals) and the PcbDoc board streams (one stream per
/// kind, ordinals per kind: `PrimitiveGuids` type ids, `PRIMITIVEOBJECTID` words). The per-file rule is the `renumber` closure.
enum PcbSideStreams {
    /// `PrimitiveGuids/Data`: 24-byte entries (kind id, ordinal, 16 identity bytes).
    /// `renumber(kind, ordinal)` gives an entry's new ordinal (nil drops it; the same value keeps its bytes); `added` entries go last.
    static func guids(_ data: Data, renumber: (UInt32, Int) throws -> Int?, added: [(kind: UInt32, ordinal: Int, identity: Data)] = []) throws -> Data {
        guard data.count % 24 == 0 else { throw PcbWriteError.unsupported("Primitive GUID framing") }
        var out = Data()
        out.reserveCapacity(data.count + 24 * added.count)
        for at in stride(from: 0, to: data.count, by: 24) {
            let entry = data[data.startIndex + at..<data.startIndex + at + 24]
            let kind = entry.withUnsafeBytes { $0.le(0, UInt32.self) }, old = entry.withUnsafeBytes { Int($0.le(4, UInt32.self)) }
            guard let new = try renumber(kind, old) else { continue }
            if new == old { out += entry } else { var copy = Data(entry); copy.replaceSubrange(4..<8, with: libraryLE(UInt32(new))); out += copy }
        }
        for entry in added { out += libraryLE(entry.kind) + libraryLE(UInt32(entry.ordinal)) + entry.identity }
        return out
    }

    /// A property side table (`UniqueIDPrimitiveInformation`, `ExtendedPrimitiveInformation`, the PcbLib mask and shape
    /// tables): `records` (each a propblock with its length word) with their `properties`; each record's `PRIMITIVEINDEX`
    /// renumbered by `renumber(properties, index)` (nil drops the record, the same value keeps its bytes), then `added` blocks.
    /// Returns the records (no count word) and their number.
    static func table(_ data: Data, records: [Range<Int>], properties: [[String: String]], path: String, renumber: ([String: String], Int) throws -> Int?, added: [Data] = []) throws -> (data: Data, count: Int) {
        try withoutActuallyEscaping(renumber) { renumber in
            try self.records(data, records: records, properties: properties, edit: indexEdit(path: path, renumber: renumber), added: added)
        }
    }

    /// The `records` edit of a `PRIMITIVEINDEX` table: the index renumbered by `renumber(properties, index)` (nil drops the record).
    static func indexEdit(path: String, renumber: @escaping ([String: String], Int) throws -> Int?) -> ([String: String]) throws -> [String: String]? {
        { properties in
            guard let index = Int(properties["PRIMITIVEINDEX"] ?? "") else { throw PcbWriteError.unsupported("Auxiliary primitive ordinal: \(path)") }
            guard let new = try renumber(properties, index) else { return nil }
            return index == new ? [:] : ["PRIMITIVEINDEX": String(new)]
        }
    }

    /// Property records (`records`, each a propblock with its length word) with their `properties`: `edit(properties)` gives the
    /// values a record changes (nil drops the record; none keeps its bytes), then `added` blocks. Returns the records (no count
    /// word) and their number.
    static func records(_ data: Data, records: [Range<Int>], properties: [[String: String]], edit: ([String: String]) throws -> [String: String]?, added: [Data] = []) throws -> (data: Data, count: Int) {
        var out = Data(), count = 0
        for (range, properties) in zip(records, properties) {
            guard let edits = try edit(properties) else { continue }
            let raw = Data(data[data.startIndex + range.lowerBound..<data.startIndex + range.upperBound])
            out += edits.isEmpty ? raw : try libraryEditedBlock(raw, edits.mapValues { Optional($0) }); count += 1
        }
        for block in added { out += block; count += 1 }
        return (out, count)
    }
}
