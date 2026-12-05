import Foundation
import SwiftiumModel
import SwiftiumSession

private let viaUse = "Use template vias <template.PrjTpl> list [--json] | add [--name <Name>] --drill mm --pad mm [--middle-pad mm --bottom-pad mm] "
    + "[--description <text>] [--tenting none|top|bottom|both] [--remove-unused] [--plane-clearance mm] [--in-pad] [--ipc none|I-a|...|VII] "
    + "| set <name> [add options without --name] [--rename <Name>|--rename dynamic] [--middle-pad none] [--keep-unused] [--not-in-pad] [--plane-clearance none] "
    + "| remove <name> | include <name> | exclude <name> | default <name|none> | convert"
private let viaOptions: Set<String> = ["--drill", "--pad", "--middle-pad", "--bottom-pad", "--description", "--tenting", "--plane-clearance", "--ipc"]
private let viaFlags: Set<String> = ["--remove-unused", "--in-pad"]

/// template vias <folder.PrjTpl> list|add|set|remove|include|exclude|default|convert (`viaUse`): the template's `.PvLib`.
func viaTemplateCommand(_ arguments: ArraySlice<String>) throws {
    guard arguments.count >= 2, let source = arguments.first, let verb = arguments.dropFirst().first, !source.hasPrefix("-") else { fail(viaUse) }
    let folder = URL(filePath: source), rest = arguments.dropFirst(2)
    func report() throws -> ViaReport {
        let report = ProjectTemplate.readVias(try ProjectTemplate.load(from: folder), issues: [], in: folder)
        if let error = report.error { throw CommandError.refused(reason: error) }
        return report
    }
    switch verb {
    case "list":
        let a = parse(rest, fileRequired: false)
        guard a.path == nil else { fail(viaUse) }
        let listing = try report()
        if a.json { print(try jsonLine(listing)); return }
        for issue in listing.issues { print("\(issue.severity.rawValue)\t\(issue.message)") }
        for (path, error) in listing.stackupErrors.sorted(by: { $0.key < $1.key }) { print("stackup\t\(path)\t\(error)") }
        if let dropped = listing.conversionDrops { print("convert\t\(listing.path ?? "")\tconverted to .PvLib at the first edit" + (dropped.isEmpty ? "" : "; drops \(dropped.joined(separator: ", "))")) }
        for row in listing.vias {
            let v = row.via, sizes = ([v.pad] + [v.middlePad, v.bottomPad].compactMap { $0 }).map { "\($0)" }.joined(separator: "/")
            print([v.name, row.group.rawValue, "\(v.drill)/\(sizes) mm", "tenting \(v.tenting.rawValue)", "IPC-4761 \(v.ipc4761)", v.include ? "included" : "excluded"]
                .joined(separator: "\t") + (v.isDefault ? "\tdefault" : ""))
            for (path, c) in row.stackups.sorted(by: { $0.key < $1.key }) {
                print("\t\(path)\t\(c.status.rawValue)" + (c.ratio.map { "\t\($0):1" } ?? "") + (c.message.map { "\t\($0)" } ?? ""))
            }
        }
        for pad in listing.pads { print([pad.name, "pad", pad.smd ? "SMD \(pad.size) mm" : "\(pad.hole)/\(pad.size) mm" + (pad.plated ? "" : " non-plated"), "read only"].joined(separator: "\t")) }
    case "convert":
        guard rest.isEmpty else { fail(viaUse) }
        guard let dropped = try ProjectTemplate.convertVias(in: folder) else { print("nothing to convert"); return }
        print("converted" + (dropped.isEmpty ? "" : "; dropped \(dropped.joined(separator: ", "))"))
    case "add":
        let a = parse(rest, options: viaOptions.union(["--name"]), flags: viaFlags, fileRequired: false)
        guard a.path == nil, a.options["--drill"] != nil, a.options["--pad"] != nil else { fail(viaUse) }
        var via = ViaTemplate(name: a.options["--name"] ?? "", drill: 0, pad: 0)
        apply(a, to: &via)
        try ProjectTemplate.addVia(via, to: folder)
    case "set":
        guard let name = rest.first, !name.hasPrefix("-") else { fail(viaUse) }
        let a = parse(rest.dropFirst(), options: viaOptions.union(["--rename"]), flags: viaFlags.union(["--keep-unused", "--not-in-pad"]), fileRequired: false)
        guard a.path == nil else { fail(viaUse) }
        try ProjectTemplate.updateVia(named: name, in: folder) { apply(a, to: &$0) }
    case "remove", "include", "exclude", "default":
        guard rest.count == 1, let name = rest.first, !name.hasPrefix("-") else { fail(viaUse) }
        switch verb {
        case "remove": try ProjectTemplate.removeVia(named: name, in: folder)
        case "default": try ProjectTemplate.setDefaultVia(named: name == "none" ? nil : name, in: folder)
        default: try ProjectTemplate.setViaIncluded(named: name, verb == "include", in: folder)
        }
    default: fail(viaUse)
    }
}

/// Only the given options change `via`; a malformed value is a usage error (64).
private func apply(_ a: Arguments, to via: inout ViaTemplate) {
    guard !a.options.values.contains(where: { $0.hasPrefix("--") }) else { fail(viaUse) }
    func value<T>(_ key: String, _ convert: (String) -> T?) -> T? {
        guard let text = a.options[key] else { return nil }
        guard let converted = convert(text) else { fail(viaUse) }
        return converted
    }
    func mm(_ text: String) -> Double? { Double(text).flatMap { $0.isFinite ? $0 : nil } }
    func orNone<T>(_ none: String, _ convert: @escaping (String) -> T?) -> (String) -> T?? { { $0 == none ? .some(nil) : convert($0).map { .some($0) } } }
    if let v = value("--drill", mm) { via.drill = v }
    if let v = value("--pad", mm) { via.pad = v }
    if let v = value("--middle-pad", orNone("none", mm)) { via.middlePad = v; if v == nil { via.bottomPad = nil } }
    if let v = value("--bottom-pad", mm) { via.bottomPad = v }
    if via.middlePad != nil && via.bottomPad == nil || via.middlePad == nil && via.bottomPad != nil { fail(viaUse) }
    if let v = a.options["--description"] { via.description = v }
    if let v = value("--tenting", ViaTemplate.Tenting.init(rawValue:)) { via.tenting = v }
    if let v = value("--ipc", { ViaTemplate.ipc4761Types.contains($0) ? $0 : nil }) { via.ipc4761 = v }
    if let v = value("--plane-clearance", orNone("none", mm)) { via.planeClearance = v }
    if let v = a.options["--rename"] { via.name = v == "dynamic" ? "" : v }
    let toggles: [(on: String, off: String, key: WritableKeyPath<ViaTemplate, Bool>)] = [
        ("--remove-unused", "--keep-unused", \.removeUnusedPads), ("--in-pad", "--not-in-pad", \.inPad),
    ]
    for toggle in toggles {
        let on = a.flags.contains(toggle.on), off = a.flags.contains(toggle.off)
        if on && off { fail(viaUse) }
        if on || off { via[keyPath: toggle.key] = on }
    }
}
