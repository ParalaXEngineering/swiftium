import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession

private struct MeasurementResult: Encodable {
    let start, end: ScenePoint
    let distance, dx, dy: Double
    let unit, text: String
}

/// Coordinates are exact drawing ticks; capture uses the canvas's six-point reach.
func measure(_ args: ArraySlice<String>) async throws {
    let a = parse(args, options: ["--from", "--to", "--unit", "--item", "--ticks-per-point", "--part", "--display-mode"], flags: [])
    func point(_ option: String) throws -> ScenePoint {
        let fields = a.options[option]?.split(separator: ",", omittingEmptySubsequences: false) ?? []
        let numbers = fields.compactMap { Double($0) }
        guard fields.count == 2, numbers.count == 2, numbers.allSatisfy(\.isFinite) else { throw CommandError.invalidArgument("\(option) needs x,y in drawing ticks") }
        let point = ScenePoint(x: numbers[0], y: numbers[1])
        guard PlacementSnap.grid(point, step: 1, enabled: false) != nil else { throw CommandError.invalidArgument("Measurement exceeds drawing coordinates") }
        return point
    }
    let from = try point("--from"), to = try point("--to")
    guard let unit = LengthUnit(rawValue: a.options["--unit"] ?? "mil"),
          let scale = Double(a.options["--ticks-per-point"] ?? "1"), scale.isFinite, scale > 0 else { throw CommandError.invalidArgument("Invalid measurement unit or scale") }
    let anchors: [ScenePoint]
    guard let part = Int(a.options["--part"] ?? "1"), let mode = Int(a.options["--display-mode"] ?? "0") else {
        throw CommandError.invalidArgument("Invalid part/display mode")
    }
    if a.options["--part"] != nil || a.options["--display-mode"] != nil {
        guard a.file.pathExtension.lowercased() == "schlib" else { throw CommandError.invalidArgument("--part and --display-mode require a SchLib") }
    }
    if ["schlib", "pcblib"].contains(a.file.pathExtension.lowercased()) {
        let store = DocumentStore(), owner = DocumentStore.Owner.make(), editor = try await store.library(at: a.file, for: owner)
        let library = await editor.current.document
        await store.releaseLibraryOwner(owner)
        let id = library.order.first { a.options["--item"] == nil || library.items[$0]?.name == a.options["--item"] }
        guard let id, let item = library.items[id] else { throw CommandError.invalidArgument("Unknown library item") }
        if library.kind == .schematic { _ = try LibraryScene.build(item, part: part, displayMode: mode) }
        anchors = CanvasMeasurement.anchors(item, part: part, displayMode: mode)
    } else {
        guard a.options["--item"] == nil else { throw CommandError.invalidArgument("--item requires a library") }
        let source = try await pickSource(a)
        switch source {
        case let .pcb(picker): anchors = CanvasMeasurement.anchors(picker.board)
        case let .sheet(_, sheet, _, _, _): anchors = CanvasMeasurement.anchors(sheet)
        }
    }
    var value = CanvasMeasurement(); value.begin()
    value.click(from, anchors: anchors, ticksPerPoint: scale); value.click(to, anchors: anchors, ticksPerPoint: scale)
    let text = value.text(unit, locale: cliLocale)
    if a.json {
        print(try jsonLine(MeasurementResult(start: value.start!, end: value.end!, distance: value.distance / unit.ticks,
                                             dx: value.dx / unit.ticks, dy: value.dy / unit.ticks, unit: unit.rawValue, text: text)))
    } else { print(text) }
}
