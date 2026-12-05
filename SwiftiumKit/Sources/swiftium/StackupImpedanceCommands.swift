import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession

/// `stackup set FILE --layer L …`: the row's fields as native text (`0.1mm`, `4mil`, `1oz`), the name last.
/// `stackup add-layer FILE --after|--before L [--plane] [--name N]`, `stackup remove-layer FILE L`: a copper layer with its
/// dielectric. `stackup move-layer FILE --layer L --up|--down`: Move Up / Move Down.
func stackupEdit(_ arguments: ArraySlice<String>) async throws {
    switch arguments.first! {
    case "add-layer":
        let a = try editArguments(arguments.dropFirst(), usage: "stackup add-layer FILE --after|--before L [--plane] [--name N]",
                                  options: ["--after", "--before", "--name"], flags: ["--plane"])
        guard (a.one("--after") == nil) != (a.one("--before") == nil) else { throw CommandError.invalidArgument("stackup add-layer takes one of --after and --before") }
        // The notice (an impedance line the new layer separates from its reference, DF-205) follows the success line.
        var before: PcbLayerStack?, notice: String?
        try await editPcb(a, label: "Layer Stack", commands: { _, editor in
            let stack = await editor.board().layerStack; before = stack
            return [.constraints([.addLayer(of: try layerRef(a.one("--after") ?? a.one("--before")!, in: stack), below: a.one("--after") != nil,
                                            plane: a.flags.contains("--plane"), name: a.one("--name"))])]
        }, result: { editor, _ in await editor.board().layerStack }, note: { editor, _ in
            let known = Set(before?.layers.compactMap(\.guid) ?? []), after = await editor.board().layerStack
            if let added = after.layers.first(where: { $0.kind.isCopper && $0.guid.map { !known.contains($0) } == true }),
               let anchor = before?.layers.first(where: { $0.name.caseInsensitiveCompare(a.one("--after") ?? a.one("--before")!) == .orderedSame }) {
                notice = before?.addLayerNotice(anchor: anchor, below: a.one("--after") != nil, newLayer: added.name)
            }
            return nil
        })
        if let notice { print(notice) }
        return
    case "move-layer":
        let a = try editArguments(arguments.dropFirst(), usage: "stackup move-layer FILE --layer L --up|--down", options: ["--layer"], flags: ["--up", "--down"])
        guard a.flags.contains("--up") != a.flags.contains("--down") else { throw CommandError.invalidArgument("stackup move-layer takes one of --up and --down") }
        return try await editPcb(a, label: a.flags.contains("--up") ? "Move Layer Up" : "Move Layer Down", edits: { board in
            [.moveLayer(try layerRef(try a.required("--layer"), in: board.layerStack), up: a.flags.contains("--up"))]
        }, result: { await $0.board().layerStack })
    case "remove-layer":
        let rest = arguments.dropFirst()
        guard rest.count >= 2, !rest[rest.startIndex + 1].hasPrefix("--") else { throw CommandError.invalidArgument("Use stackup remove-layer FILE L") }
        let layer = rest[rest.startIndex + 1]
        let a = try editArguments([rest.first!] + rest.dropFirst(2), usage: "stackup remove-layer FILE L", options: [])
        return try await editPcb(a, label: "Layer Stack", edits: { board in [.removeLayer(try layerRef(layer, in: board.layerStack))] },
                                 result: { await $0.board().layerStack })
    default: break
    }
    let a = try editArguments(arguments.dropFirst(), usage: "stackup set FILE --layer L [--name X] [--thickness T] [--material M] [--dk N] [--df N] [--weight W] [--type core|prepreg|dielectric] [--symmetric on|off]",
                              options: ["--layer", "--name", "--thickness", "--material", "--dk", "--df", "--weight", "--type", "--symmetric"])
    try await editPcb(a, label: "Layer Stack", edits: { board in
        var edits: [PcbConstraintEdit] = []
        // The symmetry lock goes last, so it checks the edited stack; alone it needs no --layer.
        let symmetric = try a.one("--symmetric").map { value -> PcbConstraintEdit in
            guard ["on", "off"].contains(value.lowercased()) else { throw CommandError.invalidArgument("--symmetric takes on or off") }
            return .stackSymmetric(value.lowercased() == "on")
        }
        if let symmetric, a.one("--layer") == nil { return [symmetric] }
        let ref = try layerRef(try a.required("--layer"), in: board.layerStack)
        if let value = a.one("--thickness") { edits.append(.layerThickness(ref, value)) }
        if let value = a.one("--material") { edits.append(.layerMaterial(ref, value)) }
        if let value = a.one("--dk") { edits.append(.layerDielectricConstant(ref, value)) }
        if let value = a.one("--df") { edits.append(.layerLossTangent(ref, value)) }
        if let value = a.one("--weight") { edits.append(.copperWeight(ref, value)) }
        if let value = a.one("--type") {
            guard let kind = PcbConstraintEdit.dielectricKinds.first(where: { $0.rawValue.caseInsensitiveCompare(value) == .orderedSame }) else {
                throw CommandError.invalidArgument("--type takes core, prepreg or dielectric")
            }
            edits.append(.layerType(ref, kind))
        }
        if let value = a.one("--name") { edits.append(.layerName(ref, value)) }
        return edits + (symmetric.map { [$0] } ?? [])
    }, result: { await $0.board().layerStack })
}

private func layerRef(_ name: String, in stack: PcbLayerStack) throws -> PcbConstraintEdit.LayerRef {
    guard let row = stack.layers.first(where: { $0.name == name }) ?? stack.layers.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
        throw CommandError.invalidArgument("No stack layer named \(name)")
    }
    guard let ref = PcbConstraintEdit.LayerRef(row) else { throw CommandError.refused(reason: "\(row.name) has no V9 row ID or layer ID to edit") }
    return ref
}

private func profileRef(_ name: String, in stack: PcbLayerStack) throws -> PcbConstraintEdit.ProfileRef {
    guard let profile = stack.impedanceProfiles.first(where: { [$0.displayName, $0.name, $0.id].contains { $0?.caseInsensitiveCompare(name) == .orderedSame } }),
          let ref = PcbConstraintEdit.ProfileRef(profile) else { throw CommandError.invalidArgument("No V9 impedance profile named \(name)") }
    return ref
}

/// `stackup edit FILE.stackup [--layer-name OLD=NEW]… [--thickness|--dk|--df LAYER=V]… [--profile P [--target OHM] [--tolerance PCT]]
/// [--add-layer ANCHOR[:below][:plane][=NAME]] [--remove-layer L] [--move-layer L=up|down] [--out NEW.stackup]`: `StackupFile.edit`, as the template's
/// Stackups page (only the edited values and the added or removed rows change, one staged write; a refused edit writes nothing).
/// Layers added or removed after the field edits, names last, the target after the tolerance (it may rename the profile); `--out`
/// writes a new file.
func stackupFileEdit(_ arguments: ArraySlice<String>) async throws {
    let usage = "stackup edit FILE.stackup [--layer-name OLD=NEW]... [--thickness|--dk|--df LAYER=V]... [--profile P [--target OHM] [--tolerance PCT] [--layer L] [--enabled on|off]]"
        + " [--add-layer ANCHOR[:below][:plane][=NAME]] [--remove-layer L] [--move-layer L=up|down] [--symmetric on|off] [--out NEW.stackup]"
    let a = try editArguments(arguments, usage: usage, options: ["--profile", "--target", "--tolerance", "--layer", "--enabled", "--out", "--add-layer", "--remove-layer", "--move-layer", "--symmetric"],
                              repeating: ["--layer-name", "--thickness", "--dk", "--df"])
    guard (a.one("--profile") == nil) == (a.one("--target") == nil && a.one("--tolerance") == nil && a.one("--enabled") == nil) else {
        throw CommandError.invalidArgument("--target, --tolerance and --enabled need --profile, and --profile needs one of them")
    }
    guard a.one("--layer") == nil || a.one("--enabled") != nil else { throw CommandError.invalidArgument("--layer needs --enabled") }
    let enabled = try a.one("--enabled").map { try onOff($0, "--enabled") }
    let stack = try StackupFile.read(a.file).stack
    var edits: [PcbConstraintEdit] = [], fields: [String] = []
    func layers(_ option: String, _ field: String, _ edit: (PcbConstraintEdit.LayerRef, String) -> PcbConstraintEdit) throws {
        for item in a.values[option] ?? [] {
            guard let eq = item.firstIndex(of: "="), eq != item.startIndex else { throw CommandError.invalidArgument("\(option) takes LAYER=VALUE") }
            let layer = String(item[..<eq]), value = String(item[item.index(after: eq)...])
            edits.append(edit(try layerRef(layer, in: stack), value)); fields.append("\(layer) \(field) \(value)")
        }
    }
    try layers("--thickness", "thickness", PcbConstraintEdit.layerThickness)
    try layers("--dk", "dk", PcbConstraintEdit.layerDielectricConstant)
    try layers("--df", "df", PcbConstraintEdit.layerLossTangent)
    if let item = a.one("--add-layer") {
        let eq = item.firstIndex(of: "="), name = eq.map { String(item[item.index(after: $0)...]) }
        var parts = item[..<(eq ?? item.endIndex)].split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        let plane = parts.count > 1 && parts.last == "plane"
        if plane { parts.removeLast() }
        let below = parts.count > 1 && parts.last == "below"
        if below { parts.removeLast() }
        let anchor = parts.joined(separator: ":")
        edits.append(.addLayer(of: try layerRef(anchor, in: stack), below: below, plane: plane, name: name))
        fields.append("add \(plane ? "plane" : "signal") layer \(below ? "below" : "above") \(anchor)")
    }
    if let layer = a.one("--remove-layer") { edits.append(.removeLayer(try layerRef(layer, in: stack))); fields.append("remove layer \(layer)") }
    if let item = a.one("--move-layer") {
        guard let eq = item.lastIndex(of: "="), ["up", "down"].contains(item[item.index(after: eq)...].lowercased()) else {
            throw CommandError.invalidArgument("--move-layer takes LAYER=up or LAYER=down")
        }
        let layer = String(item[..<eq]), up = item[item.index(after: eq)...].lowercased() == "up"
        edits.append(.moveLayer(try layerRef(layer, in: stack), up: up)); fields.append("move layer \(layer) \(up ? "up" : "down")")
    }
    try layers("--layer-name", "name", PcbConstraintEdit.layerName)
    if let name = a.one("--profile") {
        let ref = try profileRef(name, in: stack)
        if let value = a.one("--tolerance") { edits.append(.profileTolerance(ref, value)); fields.append("\(name) tolerance \(value)") }
        if let enabled {
            let layer = a.one("--layer")
            edits.append(.profileEnabled(ref, layer: try layer.map { try layerRef($0, in: stack) }, enabled))
            fields.append("\(name)\(layer.map { " on \($0)" } ?? "") \(enabled ? "enabled" : "disabled")")
        }
        if let value = a.one("--target") { edits.append(.profileTarget(ref, value)); fields.append("\(name) target \(value)") }
    }
    if let value = a.one("--symmetric") {
        guard ["on", "off"].contains(value.lowercased()) else { throw CommandError.invalidArgument("--symmetric takes on or off") }
        edits.append(.stackSymmetric(value.lowercased() == "on")); fields.append("symmetric \(value.lowercased())")
    }
    guard !edits.isEmpty else { throw CommandError.invalidArgument("No changes supplied; use \(usage)") }
    guard a.one("--out") == nil || a.one("--output") == nil else { throw CommandError.invalidArgument("Give --out or --output, not both") }
    let out = a.one("--out") ?? a.one("--output")
    let written = try await StackupFile.edit(a.file, edits, to: out.map { URL(filePath: $0) }) ? out ?? a.file.path : nil
    struct Output: Encodable { var saved: String?; var edits: [String] }
    if a.json { return print(try jsonLine(Output(saved: written, edits: fields))) }
    print(written.map { "\($0)\t\(fields.joined(separator: ", "))" } ?? "\(a.file.path)\tunchanged: every value is already saved; nothing written")
}

func impedance(_ arguments: ArraySlice<String>) async throws {
    switch arguments.first {
    case "calc": try impedanceCalc(arguments.dropFirst())
    case "set": try await impedanceSet(arguments.dropFirst())
    case "add", "remove": try await impedanceProfile(arguments.first == "add", arguments.dropFirst())
    default:
        let a = try editArguments(arguments, usage: "impedance FILE [--json]", options: [])
        guard a.values.isEmpty else { throw CommandError.invalidArgument("impedance FILE takes no --output") }
        let project = try await ProjectSession.open(document: a.file)
        do {
            let rows = try await project.pcbEditor(at: a.file.path).impedanceEstimates()
            await project.close()
            if a.json { return print(try jsonLine(rows)) }
            func ohm(_ value: Double?) -> String { value.map { String(format: "%.2f ohm", $0) } ?? "—" }
            for row in rows {
                print([row.profile, row.layer, row.structure ?? "—", "Swiftium \(ohm(row.impedance))", row.method ?? row.refusal ?? "—",
                       "saved solve \(ohm(row.altium))", "target \(ohm(row.target))" + (row.tolerance.map { String(format: " ±%g %%", $0) } ?? ""),
                       "Swiftium \(row.pass.rawValue)", "saved \(row.altiumPass.rawValue)",
                       row.drivenRules.isEmpty ? "" : "drives " + row.drivenRules.joined(separator: ", "),
                       row.inputsChanged ? "inputs changed in this session" : ""].joined(separator: "\t"))
            }
            if !rows.isEmpty { print("The saved solve is the result saved in the file; Swiftium saves do not recompute it.") }
        } catch { await project.close(); throw error }
    }
}

/// `--enabled on|off`.
private func onOff(_ value: String, _ option: String) throws -> Bool {
    guard ["on", "off"].contains(value.lowercased()) else { throw CommandError.invalidArgument("\(option) takes on or off") }
    return value.lowercased() == "on"
}

/// `impedance set FILE --profile P …`: width and gap first, then enabled (on `--layer`, else the whole profile), the target
/// last (it may rename the profile).
private func impedanceSet(_ arguments: ArraySlice<String>) async throws {
    let a = try editArguments(arguments, usage: "impedance set FILE --profile P [--target OHM] [--tolerance PCT] [--layer L [--width W] [--gap G]] [--enabled on|off]",
                              options: ["--profile", "--target", "--tolerance", "--layer", "--width", "--gap", "--enabled"])
    let lengths = a.one("--width") != nil || a.one("--gap") != nil
    guard a.one("--layer") == nil ? !lengths : lengths || a.one("--enabled") != nil else {
        throw CommandError.invalidArgument("--width and --gap need --layer, and --layer needs --width, --gap or --enabled")
    }
    let enabled = try a.one("--enabled").map { try onOff($0, "--enabled") }
    try await editPcb(a, label: "Impedance Profile", edits: { board in
        let stack = board.layerStack, ref = try profileRef(try a.required("--profile"), in: stack)
        var edits: [PcbConstraintEdit] = []
        let row = try a.one("--layer").map { try layerRef($0, in: stack) }
        if let row {
            if let width = a.one("--width") { edits.append(.traceWidth(ref, layer: row, width)) }
            if let gap = a.one("--gap") { edits.append(.traceGap(ref, layer: row, gap)) }
        }
        if let enabled { edits.append(.profileEnabled(ref, layer: row, enabled)) }
        if let value = a.one("--tolerance") { edits.append(.profileTolerance(ref, value)) }
        if let value = a.one("--target") { edits.append(.profileTarget(ref, value)) }
        return edits
    }, result: { try await $0.impedanceEstimates() })
}

/// `impedance add FILE --target OHM [--differential --gap G] [--tolerance PCT] --layer L[:TOP:BOTTOM]...` and `impedance remove FILE
/// --profile P`: on a PcbDoc one transaction, on a `.stackup` one write (`StackupFile.edit`). Each `--layer` is a
/// signal layer with its references (an empty TOP or BOTTOM: none; `L` alone: the nearest copper on each side, an outer layer's
/// inward side); widths are Swiftium's solve at the target (`PcbImpedanceDetail.newProfile`).
private func impedanceProfile(_ add: Bool, _ arguments: ArraySlice<String>) async throws {
    let usage = add ? "impedance add FILE --target OHM [--differential --gap G] [--tolerance PCT] --layer L[:TOP:BOTTOM]..." : "impedance remove FILE --profile P"
    let a = try editArguments(arguments, usage: usage, options: add ? ["--target", "--gap", "--tolerance"] : ["--profile"], repeating: add ? ["--layer"] : [],
                              flags: add ? ["--differential"] : [])
    func edit(_ stack: PcbLayerStack) throws -> PcbConstraintEdit {
        guard add else { return .removeImpedanceProfile(try profileRef(try a.required("--profile"), in: stack)) }
        let differential = a.flags.contains("--differential")
        guard let target = Double(try a.required("--target")) else { throw CommandError.invalidArgument("--target needs a number of ohms") }
        let gap = try a.one("--gap").map { Int64((try millimetres($0, "--gap") / 2.54e-6).rounded()) } ?? (differential ? 78_740 : nil)  // 0.2 mm
        guard differential || a.one("--gap") == nil else { throw CommandError.invalidArgument("--gap needs --differential") }
        guard let tolerance = a.one("--tolerance").map({ Double($0) }) ?? 10 else { throw CommandError.invalidArgument("--tolerance needs a percentage") }
        let lines = try (a.values["--layer"] ?? []).map { item -> (layer: UInt32, top: UInt32?, bottom: UInt32?) in
            let parts = item.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 1 || parts.count == 3 else { throw CommandError.invalidArgument("--layer takes L or L:TOP:BOTTOM") }
            func id(_ name: String) throws -> UInt32 { try layerRef(name, in: stack).layerID }
            let layer = try id(parts[0])
            guard parts.count == 3 else { return (layer, PcbImpedanceDetail.defaultReferences(stack, layer: layer).top, PcbImpedanceDetail.defaultReferences(stack, layer: layer).bottom) }
            return (layer, parts[1].isEmpty ? nil : try id(parts[1]), parts[2].isEmpty ? nil : try id(parts[2]))
        }
        do { return try PcbImpedanceDetail.newProfile(stack, differential: differential, target: target, tolerance: tolerance, gap: gap, lines: lines) }
        catch let refusal as PcbImpedanceDetail.Refusal { throw CommandError.refused(reason: refusal.reason) }
    }
    let label = add ? "Add Profile" : "Remove Profile"
    guard a.file.pathExtension.lowercased() == "stackup" else {
        return try await editPcb(a, label: label, edits: { [try edit($0.layerStack)] }, result: { await $0.board().layerStack.impedanceProfiles.map { $0.displayName ?? $0.name ?? "" } })
    }
    let written = try await StackupFile.edit(a.file, [try edit(try StackupFile.read(a.file).stack)]) ? a.file.path : nil
    let names = try StackupFile.read(a.file).stack.impedanceProfiles.map { $0.name ?? "" }
    struct Output: Encodable { var saved: String?; var profiles: [String] }
    if a.json { return print(try jsonLine(Output(saved: written, profiles: names))) }
    print("\(written ?? a.file.path)\t\(label.lowercased()): profiles \(names.joined(separator: ", "))")
}

/// A length in mm: bare or `mm`, `mil`, `um`.
private func millimetres(_ text: String, _ option: String) throws -> Double {
    let units: [(String, Double)] = [("mm", 1), ("mil", 0.0254), ("um", 0.001)]
    let (suffix, scale) = units.first { text.lowercased().hasSuffix($0.0) } ?? ("", 1)
    guard let value = Double(text.dropLast(suffix.count).trimmingCharacters(in: .whitespaces)), value.isFinite else {
        throw CommandError.invalidArgument("\(option) needs a length (mm, or suffixed mil/um)")
    }
    return value * scale
}

private func impedanceCalc(_ arguments: ArraySlice<String>) throws {
    let a = try editArguments(arguments, usage: "impedance calc --structure S --w W --h H --t T --er ER [--s GAP] [--h2 H2] [--cover C] [--target OHM]",
                              options: ["--structure", "--w", "--h", "--t", "--er", "--s", "--h2", "--cover", "--target"], fileRequired: false)
    guard a.one("--output") == nil else { throw CommandError.invalidArgument("impedance calc saves no file") }
    func length(_ option: String) throws -> Double { try millimetres(try a.required(option), option) }
    guard let er = Double(try a.required("--er")) else { throw CommandError.invalidArgument("--er needs a number") }
    let w = try length("--w"), h = try length("--h"), t = try length("--t"), h2 = try a.one("--h2").map { try millimetres($0, "--h2") }
    let structure: ImpedanceStructure
    switch try a.required("--structure") {
    case "microstrip": structure = .microstrip(width: w, height: h, thickness: t, er: er)
    case "embedded": structure = .embeddedMicrostrip(width: w, height: h, thickness: t, cover: try length("--cover"), er: er)
    case "stripline": structure = .stripline(width: w, planeSpacing: h + t + (h2 ?? h), thickness: t, er: er)
    case "asymmetric": structure = .asymmetricStripline(width: w, h1: h, h2: try length("--h2"), thickness: t, er: er)
    case "diff-microstrip": structure = .differentialMicrostrip(width: w, gap: try length("--s"), height: h, thickness: t, er: er)
    case "diff-stripline": structure = .differentialStripline(width: w, gap: try length("--s"), h1: h, h2: h2 ?? h, thickness: t, er: er)
    case let other: throw CommandError.invalidArgument("Unknown --structure \(other)")
    }
    struct Output: Encodable { var impedance, effectivePermittivity: Double; var method: String; var width: Double; var target: Double? }
    var solved = structure, target: Double?
    if let text = a.one("--target") {
        guard let value = Double(text), value > 0 else { throw CommandError.invalidArgument("--target needs ohms") }
        // The narrowest valid width from 1 % of the dielectric up, to 20 times it: the bisection needs valid ends.
        let scale = h + (h2 ?? 0)
        var low = scale * 0.01
        while (try? structure.withWidth(low).impedance()) == nil, low < scale { low *= 1.1 }
        do { solved = structure.withWidth(try structure.solveWidth(target: value, in: low...(scale * 20))) }
        catch ImpedanceError.notBracketed { throw CommandError.refused(reason: "No width from \(low) to \(scale * 20) mm gives \(value) ohm") }
        catch ImpedanceError.outOfRange(let why) { throw CommandError.refused(reason: "Outside the closed form's validity: \(why)") }
        target = value
    }
    let estimate: ImpedanceEstimate
    do { estimate = try solved.impedance() }
    catch ImpedanceError.outOfRange(let why) { throw CommandError.refused(reason: "Outside the closed form's validity: \(why)") }
    let width = solved.width
    let output = Output(impedance: estimate.impedance, effectivePermittivity: estimate.effectivePermittivity, method: estimate.method, width: width, target: target)
    if a.json { return print(try jsonLine(output)) }
    print(String(format: "%.3f ohm\tεeff %.3f\twidth %.4f mm\t%@", output.impedance, output.effectivePermittivity, width, output.method))
}

/// `stackup extract PCBDOC OUT.stackup`, `stackup starter FOLDER`: new standalone `.stackup` files; never replaces one.
func stackupFile(_ arguments: ArraySlice<String>) async throws {
    let rest = Array(arguments.dropFirst())
    if arguments.first == "extract" {
        guard rest.count == 2 else { throw CommandError.invalidArgument("Use stackup extract <PcbDoc> <out.stackup>") }
        let file = try await StackupFile.extract(fromPcbDoc: URL(filePath: rest[0]))
        try await StackupFile.write(file, to: URL(filePath: rest[1]))
        return print("\(rest[1])\t\(file.stack.copperLayerCount) copper layers\t\(file.stack.impedanceProfiles.count) impedance profiles")
    }
    guard rest.count == 1 else { throw CommandError.invalidArgument("Use stackup starter <folder>") }
    let folder = URL(filePath: rest[0], directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for (name, file) in try StackupFile.starterProfiles() {
        let url = folder.appending(path: "\(name).stackup")
        try await StackupFile.write(file, to: url)
        print(url.path)
    }
}

/// `stackup drills PCBDOC [--json]`: the board's via types with their kind, saved drill pair and plane clearance, the saved drill
/// pairs and back-drill data (`PcbDrills`). `stackup layers PCBDOC [--json]`: each stack row's mirror, tracks and routed
/// differential pairs, and the stack's symmetry (`PcbStackFacts`). Read-only.
func stackupFacts(_ arguments: ArraySlice<String>) async throws {
    let a = parse(arguments.dropFirst())
    let board = try await binaryBoard(a.file), stack = board.layerStack
    func name(_ id: UInt32?) -> String { id.map { id in stack.layers.first { $0.layerID == id }?.name ?? String(format: "0x%08X", id) } ?? "—" }
    func mil(_ ticks: Int64) -> String { String(format: "%.4f mil", Double(ticks) / 1e4) }
    if arguments.first == "drills" {
        let drills = PcbDrills(stack: stack, groups: ViaGroup.groups(board), rules: board.rules.rules)
        struct ViaType: Encodable {
            var kind: PcbDrills.Kind, start: UInt32, end: UInt32, startName: String, endName: String, holeTicks: Int64, diameterTicks: Int64
            var count: Int, drawn: Bool, nets: [String: Int], pair: Int?, uncovered: Bool, aspectRatio: Double?, planeClearance: String?, planeClearanceRule: String?
        }
        struct Output: Encodable { var types: [ViaType]; var pairs: [PcbDrills.Pair]; var backDrill: [String] }
        let types = drills.types.map { t in
            let g = t.group, clearance = drills.planeClearance(g)
            return ViaType(kind: t.kind, start: g.start, end: g.end, startName: name(g.start), endName: name(g.end), holeTicks: g.hole, diameterTicks: g.diameter,
                           count: g.count, drawn: g.drawn, nets: g.nets, pair: t.pair, uncovered: t.uncovered, aspectRatio: drills.aspectRatio(g),
                           planeClearance: clearance?.clearance, planeClearanceRule: clearance?.rule.name)
        }
        if a.json { return print(try jsonLine(Output(types: types, pairs: drills.pairs, backDrill: drills.backDrill))) }
        for t in types {
            let nets = t.nets.sorted { $0.key < $1.key }.map { "\($0.key.isEmpty ? "no net" : $0.key) \($0.value)" }.joined(separator: ", ")
            print([t.kind.rawValue, "\(t.startName) - \(t.endName)", "hole \(mil(t.holeTicks))", "pad \(mil(t.diameterTicks))", "\(t.count) vias", nets,
                   t.pair.map { "drill pair \(drills.pairs[$0].saved)" } ?? (t.uncovered ? "no saved drill pair spans it" : "no drill pair"),
                   t.aspectRatio.map { String(format: "aspect %.1f : 1", $0) } ?? "aspect —",
                   t.planeClearance.map { "plane clearance \($0) (\(t.planeClearanceRule ?? ""))" } ?? "", t.drawn ? "" : "not drawn"].joined(separator: "\t"))
        }
        for p in drills.pairs { print("drill pair \(p.saved)\t\(name(p.low)) - \(name(p.high))\t\(p.types) via types") }
        for item in drills.backDrill { print("back-drill \(item)") }
        return
    }
    let routing = PcbStackFacts.pairRouting(board), tracks = PcbStackFacts.trackCounts(board)
    struct Row: Encodable { var name: String, kind: PcbLayerStack.Kind, layerID: UInt32?, mirror: Int?, tracks: Int?, routedPairs: [String]?
        var copperAbove, copperBelow, planeAbove, planeBelow, dielectricAbove, dielectricBelow: String?; var profiles: [String]? }
    struct Asymmetry: Encodable { var upper: String, lower: String, difference: String }
    struct Output: Encodable { var rows: [Row]; var asymmetry: Asymmetry?; var pairs: Int; var unresolvedPairs: Int; var partial: Bool }
    let rows = stack.layers.map { l in
        let copper = l.kind.isCopper ? l.layerID : nil
        let near = PcbStackFacts.copperNeighbours(of: l, in: stack), planes = PcbStackFacts.referencePlanes(of: l, in: stack)
        let diel = l.kind.isCopper ? PcbStackFacts.dielectrics(around: l, in: stack) : (above: nil, below: nil)
        return Row(name: l.name, kind: l.kind, layerID: l.layerID,
                   mirror: PcbStackFacts.mirror(of: l, in: stack).flatMap { m in stack.layers.firstIndex { $0.id == m.id }.map { $0 + 1 } },
                   tracks: copper.map { tracks[$0] ?? 0 }, routedPairs: copper.map { routing.routed[$0] ?? [] },
                   copperAbove: near.above?.name, copperBelow: near.below?.name, planeAbove: l.kind == .signal ? planes.above?.name : nil,
                   planeBelow: l.kind == .signal ? planes.below?.name : nil, dielectricAbove: diel.above?.name, dielectricBelow: diel.below?.name, profiles: l.kind.isCopper ? PcbStackFacts.profiles(using: l, in: stack) : nil)
    }
    let asymmetry = PcbStackFacts.asymmetry(stack).map { Asymmetry(upper: $0.upper.name, lower: $0.lower.name, difference: $0.difference) }
    if a.json { return print(try jsonLine(Output(rows: rows, asymmetry: asymmetry, pairs: routing.pairs, unresolvedPairs: routing.unresolved, partial: routing.partial))) }
    for (n, r) in rows.enumerated() {
        print([String(n + 1), r.name, r.kind.rawValue, r.mirror.map { "mirror \($0)" } ?? "no mirror", r.tracks.map { "\($0) tracks" } ?? "",
               r.routedPairs.map { "pairs \($0.isEmpty ? "—" : $0.joined(separator: ", "))" } ?? "",
               "copper \(r.copperAbove ?? "—") / \(r.copperBelow ?? "—")",
               r.kind.isCopper ? "dielectrics \(r.dielectricAbove ?? "—") / \(r.dielectricBelow ?? "—")" : "",
               r.kind == .signal ? "planes \(r.planeAbove ?? "—") / \(r.planeBelow ?? "—")" : "",
               r.profiles.map { "profiles \($0.isEmpty ? "—" : $0.joined(separator: ", "))" } ?? ""].joined(separator: "\t"))
    }
    print(asymmetry.map { "not symmetric: \($0.upper) and \($0.lower) differ in \($0.difference)" } ?? "symmetric")
    print("\(routing.pairs) differential pairs\(routing.unresolved > 0 ? ", \(routing.unresolved) naming a missing net" : "")\(routing.partial ? ", partial" : "")")
}
