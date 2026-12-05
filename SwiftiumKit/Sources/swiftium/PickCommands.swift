import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession

/// One object a pick lists or inspect names: its id, its pick chooser title and the selection bar's model.
struct PickedObject: Codable {
    var id: String
    var title: String?
    var info: ObjectInfo?
}

/// What pick and inspect read, through the project session like the app's tabs: a PCB's picker, or a sheet's scene with the
/// compiled project and its channel copy (instance).
enum PickSource {
    case pcb(PCBPicker)
    case sheet(scene: PCBScene, sheet: Schematic, compiled: CompiledProject, instance: Int?, file: String)

    var document: DocumentID {
        switch self { case let .pcb(picker): picker.board.document; case let .sheet(_, sheet, _, _, _): sheet.document }
    }

    /// The selection bar's model of one object, as the app's tab shows it.
    func info(_ object: ObjectRef) -> ObjectInfo? {
        switch self {
        case let .pcb(picker): return ObjectInfo.pcb(object, in: picker, locale: cliLocale, layerName: picker.layerName)
        case let .sheet(_, sheet, compiled, instance, file):
            guard case let .schematic(id) = object else { return nil }
            return ObjectInfo.schematic(id, in: sheet, sheetName: file, compiled: compiled, file: file, instance: instance, locale: cliLocale)
        }
    }
}

/// Machine-readable measurements whatever the user's region (`0.25 mm`, never `0,25 mm`).
let cliLocale = Locale(identifier: "en_US_POSIX")

let pickOptions: Set<String> = ["--at", "--tolerance", "--layer", "--project", "--variant", "--copy", "--object"]

func pickSource(_ a: Arguments) async throws -> PickSource {
    let project: ProjectSession
    if let path = a.options["--project"] { project = try await ProjectSession.open(URL(filePath: path)) }
    else { project = try await ProjectSession.open(document: a.file) }
    switch a.file.pathExtension.lowercased() {
    case "pcbdoc":
        guard a.options["--copy"] == nil else { throw CommandError.invalidArgument("--copy requires a SchDoc") }
        return .pcb(try await project.pcbPicker(at: a.file.path).value)
    case "schdoc":
        let variant = a.options["--variant"], file = a.file.lastPathComponent
        // A lone sheet compiles as a one-file project, as the app opens it.
        let compiled = try await project.compiled(variant: variant)
        let copy = try a.options["--copy"].map { try channelCopy($0, of: file, in: compiled) }
        let built = try await project.sheetScene(at: a.file.path, variant: variant, copy: copy)
        return .sheet(scene: built.scene, sheet: built.schematic, compiled: compiled,
                      instance: copy.flatMap { compiled.instance(copy: $0, sheet: file) }, file: file)
    default: throw CommandError.invalidArgument("pick and inspect take a PcbDoc or SchDoc")
    }
}

/// `pick <file> --at x,y`: everything a click there selects, in pick chooser order (PCBPicker, SchematicPicker).
func pick(_ arguments: ArraySlice<String>) async throws {
    let a = parse(arguments, options: pickOptions.subtracting(["--object"]), flags: ["--time"])
    // Exactly two numbers: `1,junk,2` is a usage error, not 1,2.
    let fields = a.options["--at"]?.split(separator: ",", omittingEmptySubsequences: false) ?? [], at = fields.compactMap { Double($0) }
    guard fields.count == 2, at.count == 2, at.allSatisfy(\.isFinite), let tolerance = Double(a.options["--tolerance"] ?? "1"), tolerance.isFinite, tolerance >= 0 else { fail(usage) }
    // 10,000 ticks per mil on both boards and sheets.
    let point = ScenePoint(x: at[0] * 10_000, y: at[1] * 10_000), reach = tolerance * 10_000
    let source = try await pickSource(a)
    var hidden = Set<PcbLayer>()
    if let names = a.options["--layer"] {
        guard case let .pcb(picker) = source else { throw CommandError.invalidArgument("schematics have no PCB layer") }
        let shown = try names.split(separator: ",").map { name -> PcbLayer in
            if name.lowercased().hasPrefix("0x"), let raw = UInt32(name.dropFirst(2), radix: 16) { return PcbLayer(raw) }
            guard let row = picker.board.layers.ids.lazy.compactMap({ picker.board.layers[$0] }).first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })
            else { throw CommandError.invalidArgument("unknown layer \(name)") }
            return row.layer
        }
        hidden = PCBViewState.hiddenLayers(showingOnly: shown, of: picker.scene.layers.compactMap(\.pcb), copper: picker.board.copperLayers)
    }
    func run() -> [(ObjectRef, String?)] {
        switch source {
        case let .pcb(picker): return picker.candidates(at: point, tolerance: reach, hidden: hidden).map { ($0.object, $0.title) }
        case let .sheet(scene, sheet, _, _, _): return SchematicPicker.candidates(scene, sheet: sheet, at: point, tolerance: reach).map { (.schematic($0), nil) }
        }
    }
    let objects = run().map { object, title in
        let info = source.info(object)
        return PickedObject(id: object.description, title: title ?? [info?.kind, info?.title].compactMap { $0 }.joined(separator: " "), info: info)
    }
    struct Timing: Codable { var pickerMilliseconds: Double?; var pickMedianMilliseconds: Double }
    var timing: Timing?
    if a.flags.contains("--time") {
        let clock = ContinuousClock()
        var picker: Double?
        if case let .pcb(p) = source { picker = milliseconds(clock.measure { _ = PCBPicker(scene: p.scene, board: p.board, index: p.index) }) }
        let runs = (0..<100).map { _ in milliseconds(clock.measure { _ = run() }) }.sorted()
        timing = Timing(pickerMilliseconds: picker, pickMedianMilliseconds: runs[50])
    }
    struct Output: Codable { var file: String; var at: [Double]; var tolerance: Double; var candidates: [PickedObject]; var timing: Timing? }
    if a.json { return print(try jsonLine(Output(file: a.file.lastPathComponent, at: at, tolerance: tolerance, candidates: objects, timing: timing))) }
    print("\(a.file.lastPathComponent) at \(at[0]),\(at[1]) mil: \(objects.count) objects")
    for object in objects { print("\(object.id)\t\(object.title ?? "")") }
    if let timing { print("picker build \(timing.pickerMilliseconds.map { "\($0) ms" } ?? "-"), pick median \(timing.pickMedianMilliseconds) ms (100 warm runs)") }
}

/// `inspect <file> --object <id>`: one object's ObjectInfo, by the id pick prints.
func inspect(_ arguments: ArraySlice<String>) async throws {
    let a = parse(arguments, options: pickOptions.subtracting(["--at", "--tolerance", "--layer"]))
    guard let id = a.options["--object"] else { fail(usage) }
    let source = try await pickSource(a)
    guard let object = ObjectRef(id, document: source.document), let info = source.info(object) else {
        throw CommandError.invalidArgument("no object \(id) in \(a.file.lastPathComponent)")
    }
    if a.json { return print(try jsonLine(PickedObject(id: id, info: info))) }
    print([info.kind, info.title, info.subtitle].compactMap { $0 }.joined(separator: " · "))
    for note in info.notes { print(note) }
    for field in info.properties + info.parameters { print("  \(field.name): \(field.value)" + (field.hidden ? " (hidden)" : "")) }
    for link in info.links { print("  link \(link.name): \(link.target)") }
}

/// `connected <PcbDoc> --seed <id>[,<id>…] --level 1|2`: the app's Tab on selected copper (`ProjectSession.connectedCopper`):
/// 1 the connected track run, 2 all copper touching it across layers, by contact, never by net name.
func connected(_ arguments: ArraySlice<String>) async throws {
    let a = parse(arguments, options: ["--seed", "--level", "--project"])
    guard let seeds = a.options["--seed"], let level = a.options["--level"].flatMap(Int.init).flatMap(PCBCopperConnectivity.Level.init(rawValue:)) else { fail(usage) }
    guard a.file.pathExtension.lowercased() == "pcbdoc" else { throw CommandError.invalidArgument("connected takes a PcbDoc") }
    let project: ProjectSession
    if let path = a.options["--project"] { project = try await ProjectSession.open(URL(filePath: path)) }
    else { project = try await ProjectSession.open(document: a.file) }
    let picker = try await project.pcbPicker(at: a.file.path).value
    let seed = try seeds.split(separator: ",").map { id in
        guard let object = ObjectRef(String(id), document: picker.board.document), PCBCopperConnectivity.isCopper(object, in: picker) else {
            throw CommandError.invalidArgument("no copper object \(id) in \(a.file.lastPathComponent)")
        }
        return object
    }
    let result = try await project.connectedCopper(at: a.file.path, from: Set(seed), level: level).value
    let ids = result.objects.map(\.description).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    struct Output: Codable { var file: String; var level: Int; var seed: [String]; var objects: [String]; var uncertainContacts: Int }
    if a.json { return print(try jsonLine(Output(file: a.file.lastPathComponent, level: level.rawValue, seed: seed.map(\.description), objects: ids, uncertainContacts: result.uncertain))) }
    print("\(a.file.lastPathComponent) level \(level.rawValue): \(ids.count) objects" + (result.uncertain > 0 ? " (\(result.uncertain) uncertain contacts excluded)" : ""))
    for id in ids { print(id) }
}
