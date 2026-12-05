import Foundation
import SwiftiumModel

/// A Layer Stack Manager `.stackup` export: an optional UTF-8 BOM, then one line `|KEY=VALUE|KEY=VALUE...` starting
/// with `STACKUPVERSION=1`. The key families are Board6's `LAYER_V8_<i>`, `LAYERMASTERSTACK_V8`, `LAYERSUBSTACK_V8_<i>`, so the
/// stack decodes with `PcbLayerStack(properties:)`. Entries keep file order, spelling, duplicates and unknown keys: `data` of a
/// file read gives its bytes back.
public struct StackupText: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        public var key: String
        /// Nil for a segment without `=`, kept as saved.
        public var value: String?
        public init(key: String, value: String?) { self.key = key; self.value = value }
    }
    /// A via span (`VIASPAN_V8_{G}_<i>`) or back-drill span (`DRILLPAIR_V8_{G}_<i>`); layers by name when found.
    public struct Span: Sendable, Codable, Equatable {
        public var name: String?
        /// `Thru`, `Blind`, `Buried`, `Back drill` or `Type <n>`.
        public var kind: String
        public var first: String?, last: String?
        public init(name: String?, kind: String, first: String?, last: String?) { self.name = name; self.kind = kind; self.first = first; self.last = last }
    }

    public var entries: [Entry]
    public var hasBOM: Bool
    /// The line ends with `|` (some exports do, some do not).
    public var endsWithBar: Bool

    public init(data: Data) throws {
        hasBOM = data.starts(with: [0xEF, 0xBB, 0xBF])
        guard let text = String(data: data.dropFirst(hasBOM ? 3 : 0), encoding: .utf8) else { throw LibraryError.malformed("Stackup file is not UTF-8 text") }
        guard text.hasPrefix("|STACKUPVERSION=") else { throw LibraryError.malformed("Not a .stackup file: no leading |STACKUPVERSION=") }
        var parts = text.dropFirst().split(separator: "|", omittingEmptySubsequences: false)
        endsWithBar = parts.last == ""
        if endsWithBar { parts.removeLast() }
        entries = parts.map { part in
            guard let eq = part.firstIndex(of: "=") else { return Entry(key: String(part), value: nil) }
            return Entry(key: String(part[..<eq]), value: String(part[part.index(after: eq)...]))
        }
        guard entries[0].value == "1" else { throw LibraryError.unsupported("STACKUPVERSION=\(entries[0].value ?? "") (only 1 is known)") }
        guard self.data == data else { throw LibraryError.malformed("Stackup file does not reread to its own bytes") }
    }

    public var data: Data {
        let line = entries.map { e in e.value.map { "\(e.key)=\($0)" } ?? e.key }.joined(separator: "|")
        return Data(((hasBOM ? "\u{FEFF}" : "") + "|" + line + (endsWithBar ? "|" : "")).utf8)
    }

    /// Upper-cased keys, first occurrence wins (as for Board6).
    public var properties: [String: String] {
        var p: [String: String] = [:]
        for e in entries { if let v = e.value, p[e.key.uppercased()] == nil { p[e.key.uppercased()] = v } }
        return p
    }

    /// Physical layers (mechanical rows are skipped), stack keys and `IMPEDANCEPROFILE_V8_` / `TRACEIMPEDANCE_V8_` profiles.
    public var stack: PcbLayerStack { PcbLayerStack(properties: properties) }

    public var spans: [Span] {
        let p = properties, layers = stack.layers
        var prefixes: [String] = []
        for e in entries {
            let k = e.key.uppercased()
            guard k.hasPrefix("VIASPAN_V8_") || k.hasPrefix("DRILLPAIR_V8_"), let r = k.range(of: "}_") else { continue }
            let prefix = String(k[..<r.upperBound])
            if !prefixes.contains(prefix) { prefixes.append(prefix) }
        }
        func layer(_ guid: String?) -> String? {
            guid.map { g in layers.first { $0.guid.map(impedanceID) == impedanceID(g) }?.name ?? g }
        }
        return prefixes.flatMap { prefix in
            PcbLayerStack.rows(p, prefix: prefix, separator: "").map { _, f in
                let type = f["TYPE"] ?? ""
                return Span(name: f["NAME"], kind: prefix.hasPrefix("DRILLPAIR") ? "Back drill" : ["0": "Thru", "1": "Blind", "2": "Buried"][type] ?? "Type \(type)",
                            first: layer(f["FIRSTLAYERID"]), last: layer(f["LASTLAYERID"]))
            }
        }
    }

    /// A new file for a stack that did not come from a `.stackup` (generated or taken from a board): the newer export shape
    /// (BOM, `STACKUPDOCUMENT*`, `FEATURE_*`, one master stack and sub-stack, `LAYER_V8_` rows top to bottom without pastes,
    /// `$LSM$` properties, one thru via span, the impedance profiles). `guid` gives fresh braced GUIDs for the document and stack
    /// ids and for layers or profiles that have none. Booleans are written `False`/`True`, lengths in mil.
    public init(stack: PcbLayerStack, guid: () -> String) throws {
        var out: [Entry] = []
        func put(_ key: String, _ value: String) throws {
            guard !value.contains(where: { $0 == "|" || $0.isNewline || $0 == "\0" }) else {
                throw LibraryError.unsupported("\(key) value \(value) cannot be written to a .stackup")
            }
            out.append(Entry(key: key, value: value))
        }
        func mil(_ ticks: Int64) -> String { "\(Decimal(ticks) / 10000)mil" }
        func required<T>(_ value: T?, _ what: String, _ layer: PcbLayerStack.Layer) throws -> T {
            guard let value else { throw LibraryError.unsupported("\(layer.name) has no readable \(what); nothing is invented for a .stackup") }
            return value
        }
        func number(_ value: Double) -> String { value == value.rounded() && abs(value) < 1e15 ? String(Int64(value)) : String(value) }
        func braced(_ id: String) -> String { "{\(impedanceID(id).uppercased())}" }
        let document = guid(), substack = guid()
        let layers = stack.layers.filter { $0.kind != .paste && $0.kind != .other }
        var ids: [String] = []
        for layer in layers { ids.append(braced(layer.guid ?? guid())) }
        let profiles = stack.impedanceProfiles

        try put("STACKUPVERSION", "1")
        try put("STACKUPDOCUMENTID", document)
        try put("STACKUPDOCUMENTREVISIONID", guid())
        try put("FEATURE_0ID", "{C8939E8A-FD0E-4D52-8860-B7A98F452016}"); try put("FEATURE_0NAME", "Standard Stackup")
        if !profiles.isEmpty { try put("FEATURE_1ID", "{E3DF2B86-5F1B-49CA-B266-D1AE57F0BA6F}"); try put("FEATURE_1NAME", "Impedance Calculator") }
        for (key, value) in [("ID", document), ("TYPE", "0"), ("NAME", "Master layer stack"), ("ISFLEX", "False"), ("SHOWTOPDIELECTRIC", "False"),
                             ("SHOWBOTTOMDIELECTRIC", "False"), ("SYMMETRIC", "False"), ("LIBRARYCOMPLIED", "False")] {
            try put("LAYERMASTERSTACK_V8\(key)", value)
        }
        for (key, value) in [("ID", substack), ("NAME", "Board Layer Stack"), ("SYMMETRIC", "False"), ("ISFLEX", "False"), ("SHOWTOPDIELECTRIC", "False"),
                             ("SHOWBOTTOMDIELECTRIC", "False"), ("TYPE", "0"), ("USEDBYPRIMS", "False"), ("SERVICE", "False")] {
            try put("LAYERSUBSTACK_V8_0\(key)", value)
        }
        for (i, layer) in layers.enumerated() {
            let p = "LAYER_V8_\(i)"
            guard let layerID = layer.layerID else { throw LibraryError.unsupported("\(layer.name) has no layer id") }
            try put("\(p)LAYERID", String(layerID)); try put("\(p)ID", ids[i])
            try put("\(p)TYPEID", braced(BoardStackEditor.typeIDs[layer.kind]!))
            try put("\(p)NAME", layer.name); try put("\(p)ISHIDDEN", "False"); try put("\(p)USEDBYPRIMS", "False")
            let pullback = layer.raw.first { $0.key == "PULLBACKDISTANCE" }?.value
            switch layer.kind {
            case .signal, .plane:
                let thickness = mil(try required(layer.thicknessTicks, "thickness", layer))
                try put("\(p)COPTHICK", thickness)
                if layer.kind == .signal { try put("\(p)COMPONENTPLACEMENT", String(layer.componentPlacement ?? 0)) }
                if let pullback { try put("\(p)PULLBACKDISTANCE", pullback) }
                try put("\(p)$LSM$Thickness", thickness)
                if layer.kind == .signal { try put("\(p)$LSM$ComponentPlacement", String(layer.componentPlacement ?? 0)) }
                if let pullback { try put("\(p)$LSM$PullbackDistance", pullback) }
            case .core, .prepreg, .dielectric, .solderMask:
                let thickness = mil(try required(layer.thicknessTicks, "thickness", layer)), material = try required(layer.material, "material", layer)
                let dk = number(try required(layer.dielectricConstant, "dielectric constant", layer))
                try put("\(p)DIELTYPE", [.core: "1", .prepreg: "2", .solderMask: "3"][layer.kind] ?? "0")
                try put("\(p)DIELHEIGHT", thickness); try put("\(p)DIELCONST", dk); try put("\(p)DIELMATERIAL", material)
                try put("\(p)$LSM$Thickness", thickness); try put("\(p)$LSM$Material", material); try put("\(p)$LSM$DielectricConstant", dk)
                if let df = layer.lossTangent { try put("\(p)$LSM$LossTangent", number(df)) }
            default: break
            }
            try put("\(p)_\(substack)CONTEXT", "0"); try put("\(p)_\(substack)USEDBYPRIMS", "False"); try put("\(p)_\(substack)NAME", layer.name)
        }
        let copper = layers.indices.filter { layers[$0].kind.isCopper }
        if let top = copper.first, let bottom = copper.last {
            let p = "VIASPAN_V8_\(substack)_0"
            try put("\(p)ID", guid()); try put("\(p)NAME", "Thru 1:\(copper.count)"); try put("\(p)TYPE", "0")
            try put("\(p)FIRSTLAYERID", ids[top]); try put("\(p)LASTLAYERID", ids[bottom]); try put("\(p)SYMMETRIC", "False")
        }
        func layerGUID(_ layer: PcbLayer?) throws -> String? {
            guard let layer else { return nil }
            guard let i = layers.firstIndex(where: { $0.layerID == layer.rawValue }) else { throw LibraryError.unsupported("Impedance line on layer \(layer.rawValue) outside the stack") }
            return ids[i]
        }
        var line = 0
        for (i, profile) in profiles.enumerated() {
            let p = "IMPEDANCEPROFILE_V8_\(i)", id = braced(profile.id ?? guid())
            let (auto, custom) = profile.autoAndCustomNames
            try put("\(p)ID", id); try put("\(p)NAME", auto)
            try put("\(p)DESCRIPTION", custom)
            try put("\(p)TYPE", profile.isDifferential == true ? "1" : "0")
            if let target = profile.targetOhms { try put("\(p)IMPEDANCE", "\(number(target))ohm") }
            if let tolerance = profile.tolerancePercent { try put("\(p)TOLERANCE", "\(number(tolerance))%") }
            // The V8 family has no enabled flag: a board's disabled (V9 `ENABLED=FALSE`) lines are left out.
            for s in profile.solutions where s.enabled != false {
                let t = "TRACEIMPEDANCE_V8_\(line)"
                line += 1
                try put("\(t)PROFILEID", id); try put("\(t)SUBSTACKID", substack)
                guard let layer = try layerGUID(s.layer) else { throw LibraryError.unsupported("Impedance line without a layer") }
                try put("\(t)LAYERID", layer)
                if let top = try layerGUID(s.topReference) { try put("\(t)TOPREFID", top) }
                if let bottom = try layerGUID(s.bottomReference) { try put("\(t)BOTREFID", bottom) }
                if let name = s.structureName { try put("\(t)TLTYPENAME", name) }
                try put("\(t)CALCMODE", "1"); try put("\(t)DIFFERENTIAL", profile.isDifferential == true ? "True" : "False")
                try put("\(t)USESOLDERMASK", s.useSolderMask == true ? "True" : "False")
                if let width = s.widthTicks { try put("\(t)WIDTH", mil(width)) }
                if let gap = s.gapTicks { try put("\(t)GAP", mil(gap)) }
                if let etch = s.etchFactor { try put("\(t)ETCH", number(etch)) }
            }
        }
        entries = out; hasBOM = true; endsWithBar = false
    }
}
