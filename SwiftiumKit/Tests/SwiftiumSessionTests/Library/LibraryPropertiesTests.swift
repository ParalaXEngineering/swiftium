import Foundation
import Testing
import AltiumFormats
import SwiftiumDerived
import SwiftiumModel
import SwiftiumTestSupport
@testable import SwiftiumSession

private let us = Locale(identifier: "en_US")

@Test func propertyLengthsRoundToFourMillimetreAndTwoMilDecimalsWithTheUnit() {
    #expect(PropertyFormat.length(10_000, .mil, locale: us) == "1 mil")
    #expect(PropertyFormat.length(12_345, .mil, locale: us) == "1.23 mil")
    #expect(PropertyFormat.length(-12_355, .mil, locale: us) == "-1.24 mil")
    #expect(PropertyFormat.length(600_000, .mm, locale: us) == "1.524 mm")
    #expect(PropertyFormat.length(1, .mm, locale: us) == "0 mm" && PropertyFormat.length(-1, .mil, locale: us) == "0 mil")
    #expect(PropertyFormat.length(393_701, .mm, locale: us) == "1 mm")
    #expect(PropertyFormat.angle(90, locale: us) == "90°" && PropertyFormat.angle(1.0 / 3, locale: us) == "0.333°")
    #expect(PropertyFormat.length(12_345, .mil, locale: Locale(identifier: "fr_FR")) == "1,23 mil")
    // Typed text: the current unit, or the unit it names; the locale's separator or a point.
    #expect(PropertyFormat.parseLength("8", .mil) == 80_000 && PropertyFormat.parseLength("0.254mm", .mil) == 100_000)
    #expect(PropertyFormat.parseLength("1,5 mil", .mm, locale: Locale(identifier: "fr_FR")) == 15_000)
    #expect(PropertyFormat.parseLength("−2 mil", .mm) == -20_000 && PropertyFormat.parseLength("wide", .mil) == nil)
    #expect(PropertyFormat.parse("45°", suffix: "°") == 45)
}

private var context: LibraryPropertyContext { LibraryPropertyContext(unit: .mil, locale: us, layers: [PcbLayer(0x0100_0001), PcbLayer(0x0103_000F)],
                                             layerName: { [0x0100_0001: "Top Layer", 0x0103_000F: "Multi-Layer"][$0.rawValue] ?? "Other" },
                                             fonts: [.init(name: "Arial", size: 10)], partCount: 2, editingSymbol: true) }

/// One value of every primitive kind and every symbol record the editor draws or preserves.
private func everyKind() -> [LibraryObject] {
    let h = PrimitiveHeader(layer: .init(0x0100_0001)), shape = PadShape(shape: 2, sizeX: 600_000, sizeY: 400_000)
    var objects: [LibraryObject] = [
        .init(.track(.init(header: h, startX: 0, startY: 0, endX: 300_000, endY: 400_000, width: 100_000))),
        .init(.arc(.init(header: h, centerX: 0, centerY: 0, radius: 100_000, startAngle: 0, endAngle: 90, width: 10_000))),
        .init(.pad(.init(header: h, designator: "1", x: 0, y: 0, top: shape, middle: shape, bottom: shape, holeSize: 0, rotation: 0, plated: true, stackMode: 0, mask: .init()))),
        .init(.via(.altiumDefault())),
        .init(.fill(.init(header: h, x1: 0, y1: 0, x2: 100_000, y2: 200_000, rotation: 45))),
        .init(.text(.init(header: h, x: 0, y: 0, height: 500_000, strokeWidth: 60_000, rotation: 0, mirrored: false, kind: 1, font: "Arial", text: "Label"))),
        .init(.region(header: h, kind: 0, outline: [.init(), .init(x: 100_000), .init(x: 100_000, y: 100_000)], holes: [])),
    ]
    let contents: [(SchematicRecord, SchematicContent)] = [
        (.pin, .pin(length: 300_000, conglomerate: 0x18, name: "EN", designator: "3")), (.line, .path([.init(), .init(x: 100_000)], closed: false)),
        (.polyline, .path([.init(), .init(x: 100_000), .init(y: 100_000)], closed: false)), (.polygon, .path([.init(), .init(x: 100_000), .init(y: 100_000)], closed: true)),
        (.bezier, .path([.init(), .init(x: 100_000), .init(y: 100_000), .init(x: 200_000)], closed: false)), (.rectangle, .rectangle(.init(x: 100_000, y: 100_000))),
        (.roundRectangle, .rectangle(.init(x: 100_000, y: 100_000))), (.arc, .arc(radiusX: 100_000, radiusY: 100_000, start: 0, end: 90)),
        (.ellipticalArc, .arc(radiusX: 100_000, radiusY: 50_000, start: 0, end: 90)), (.pie, .arc(radiusX: 100_000, radiusY: 100_000, start: 0, end: 90)),
        (.ellipse, .ellipse(radiusX: 100_000, radiusY: 50_000)), (.label, .text("Text")), (.parameter, .text("Value")), (.designator, .text("U?")),
        (.textFrame, .rectangle(.init(x: 100_000, y: 100_000))), (.image, .image(corner: .init(x: 100_000, y: 100_000))), (.ieeeSymbol, .unsupported),
    ]
    for (record, content) in contents { var n = SchematicNode(recordKind: record.rawValue, content: content); n.part = 1; objects.append(.init(.node(n))) }
    return objects
}

@Test func everyLibraryObjectKindHasAGroupedSchemaWhoseEditsRoundTrip() throws {
    let editable: Set<String> = ["Track", "Arc", "Pad", "Via", "Fill", "Text", "Region", "Pin", "Line", "Polyline", "Polygon", "Rectangle", "Elliptical Arc", "Ellipse", "Parameter", "Designator",
                                  "Bezier", "Round Rectangle", "Pie", "Text Frame", "Image"]
    for object in everyKind() {
        let kind = LibraryProperties.kind(object), fields = LibraryProperties.fields(object, context)
        #expect(!fields.isEmpty && kind != "Symbol Object", "\(kind)")
        #expect(Set(fields.map(\.key)).count == fields.count && fields.allSatisfy { !$0.group.isEmpty }, "\(kind)")
        #expect(fields.contains(where: \.editable) == editable.contains(kind), "\(kind)")
        // Every length shows its unit and no long decimals.
        for field in fields where field.kind == .length { #expect(field.value.hasSuffix(" mil") && !field.value.contains(where: { $0 == "e" }), "\(kind) \(field.key)") }
        // Writing back each shown value leaves the object as it was.
        for field in fields where field.editable {
            var copy = object; try LibraryProperties.set(field.key, field.value, in: &copy, context)
            #expect(copy == object, "\(kind) \(field.key)")
        }
    }
}

@Test func aPadShowsItsGroupsLayerNamesAndMaskValues() async throws {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".PcbLib")
    try LibraryFixture.pcb(stackPads: true).write(to: url); defer { try? FileManager.default.removeItem(at: url) }
    let board = try await PcbLibrary(contentsOf: url).footprint(named: "Footprint").board
    let pad = try #require(Array(board.pads.ids).first.flatMap { board.pads[$0] })
    let object = LibraryObject(.pad(pad), stack: pad.stack.map { board.padStacks[Int($0)] })
    var c = context; c.unit = .mm
    let fields = Dictionary(uniqueKeysWithValues: LibraryProperties.fields(object, c).map { ($0.key, $0) })
    #expect(Set(fields.values.map { $0.group }) == Set(["General", "Size and Shape", "Hole", "Masks"]))
    #expect(fields["Layer"]?.value == "Multi-Layer" && fields["Shape"]?.value == "Rounded Rectangle" && fields["Size X"]?.value == "1.524 mm")
    #expect(fields["Corner radius"]?.value == "25%" && fields["Hole shape"]?.value == "Slot" && fields["Slot length"]?.value == "1.524 mm" && fields["Slot rotation"]?.value == "90°")
    #expect(fields["Solder mask"]?.value == "Manual" && fields["Solder expansion"]?.value == "0.1016 mm" && fields["Paste mask"]?.value == "Rule" && fields["Paste expansion"] == nil)
    #expect(fields["Tented top"]?.value == "No" && fields["Stack mode"]?.value == "Simple")
    let info = LibraryProperties.info(object, c)
    #expect(info.kind == "Pad" && info.title == "1")
    #expect(info.properties.prefix(3) == [.init("Kind", "Pad", group: "General"), .init("Designator", "1", group: "General"), .init("Layer", "Multi-Layer", group: "General")])
    #expect(info.properties.first { $0.name == "Hole size" } == .init("Hole size", "0.762 mm", group: "Hole"))
    #expect(pad.top.shape == 1 && object.topPadShape?.shape == 9)
    var edited = object
    try LibraryProperties.set("Shape", "Rectangular", in: &edited, c)
    #expect(edited.topPadShape?.shape == 2)
    try LibraryProperties.set("Shape", "Rounded Rectangle", in: &edited, c)
    try LibraryProperties.set("Corner radius", "40%", in: &edited, c)
    #expect(edited.topPadShape?.shape == 9)
    #expect(LibraryProperties.fields(edited, c).first { $0.key == "Corner radius" }?.value == "40%")
}

/// B55: an unflagged stack's per-layer bytes are defaults (round); making only the top rounded seeds the other slots from their
/// main shapes before setting the flag, so the middle and bottom layers keep their shapes as `resolvedPadShape` draws them.
@Test func roundingOneLayerKeepsTheOtherLayersShapes() throws {
    let rect = PadShape(shape: 2, sizeX: 1_000_000, sizeY: 1_000_000), octagon = PadShape(shape: 3, sizeX: 1_000_000, sizeY: 1_000_000)
    let pad = Pad(header: .init(layer: PcbLayer(0x0103_000F)), designator: "1", x: 0, y: 0, top: rect, middle: rect, bottom: octagon,
                  holeSize: 300_000, rotation: 0, plated: true, stackMode: 1)
    let defaults = PadStack(innerSizeX: [], innerSizeY: [], innerShape: [], holeShape: 0, slotLength: 0, slotRotation: 0, offsetX: [], offsetY: [],
                            roundedRectangle: false, alternativeShape: Array(repeating: 1, count: 32), cornerRadius: Array(repeating: 0, count: 32), removed: [], entries: [])
    var object = LibraryObject(.pad(pad), stack: defaults)
    try LibraryProperties.set("Top shape", "Rounded Rectangle", in: &object, context)
    guard case let .pad(edited) = object.primitive, let stack = object.stack else { Issue.record("not a pad"); return }
    let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF)
    #expect(stack.roundedRectangle)
    #expect([0, 1, 31].map { resolvedPadShape(edited, stack: stack, slot: $0, layer: $0 == 0 ? top : $0 == 31 ? bottom : PcbLayer(0x0100_0002), top: top, bottom: bottom)?.shape.shape } == [9, 2, 3])
}

@Test func padStackEditsSaveThroughOneTransactionAndCopyASharedStack() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "Fixture.PcbLib"); try LibraryFixture.pcb(stackPads: true).write(to: url)
    let store = DocumentStore(), owner = DocumentStore.Owner.make(), session = try await store.library(at: url, for: owner), current = await session.current
    let item = current.document.order[0], board = try #require(current.document.items[item]?.board)
    let ids = Array(board.pads.ids), first = try #require(board.pads[ids[0]])
    #expect(ids.count == 2 && first.stack != nil && board.pads[ids[1]]?.stack == first.stack)
    var object = LibraryObject(.pad(first), stack: board.padStacks[Int(first.stack!)])
    try LibraryProperties.set("Hole shape", "Square", in: &object, context)
    try LibraryProperties.set("Size X", "70", in: &object, context)
    try LibraryProperties.set("Corner radius", "40%", in: &object, context)
    try LibraryProperties.set("Solder expansion", "5", in: &object, context)
    try LibraryProperties.set("Tented top", "Yes", in: &object, context)
    guard case let .pad(edited) = object.primitive, let stack = object.stack else { Issue.record("pad expected"); return }
    #expect(stack.entries[0].sizeX == 700_000 && stack.entries[0].cornerRadius == 40 && stack.holeShape == 1)
    _ = try await session.apply([.replaceObject(item, .pad(ids[0]), .pad(edited)), .replacePadStack(item, ids[0], stack)], base: current.token)
    #expect(await session.state().undoCount == 1)
    try await session.save()
    let saved = try await PcbLibrary(contentsOf: url).footprint(named: "Footprint").board
    let pads = saved.pads.ids.compactMap { saved.pads[$0] }
    #expect(pads.count == 2 && pads[0].top.sizeX == 700_000 && pads[0].mask?.solder == 50_000 && pads[0].header.flags & 0x20 != 0)
    #expect(saved.padStacks[Int(pads[0].stack!)] == stack && saved.padStacks[Int(pads[1].stack!)].holeShape == 2 && pads[1].top.sizeX == 600_000)
    _ = try await session.undo(); #expect(await session.state().dirty)
    await store.releaseLibraryOwner(owner)
}

/// DF-136: the Layer of two selected footprint regions is one choice; the edit is one undoable transaction (undo to clean), saves
/// with the regions on the new layer, and moved back the saved file is the opened one.
@Test func aRegionLayerEditIsOneTransactionThatSavesAndUndoesToClean() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "Fixture.PcbLib"); try LibraryFixture.pcb().write(to: url)
    let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF)
    var c = context; c.layers = [top, bottom]; c.layerName = { $0 == top ? "Top Layer" : $0 == bottom ? "Bottom Layer" : "Other" }
    let outline: [SchematicPoint] = [.init(), .init(x: 100_000), .init(x: 100_000, y: 100_000)]
    do {
        let store = DocumentStore(), owner = DocumentStore.Owner.make(), session = try await store.library(at: url, for: owner), current = await session.current
        let item = current.document.order[0]
        _ = try await session.apply([0, 200_000].map { dx in .insertObject(item, .region(header: .init(layer: top), kind: 0, outline: outline.map { .init(x: $0.x + dx, y: $0.y) }, holes: [])) }, base: current.token)
        try await session.save(); await store.releaseLibraryOwner(owner)
    }
    let opened = try Data(contentsOf: url)
    let store = DocumentStore(), owner = DocumentStore.Owner.make(), session = try await store.library(at: url, for: owner)
    func edit(_ layer: String) async throws {
        let current = await session.current, item = current.document.order[0], entry = try #require(current.document.items[item])
        let ids = try #require(entry.board).regions.ids.map { LibraryObjectID.region($0) }
        let objects = try ids.map { LibraryObject(try #require(LibraryInteraction.primitive($0, in: entry))) }
        let shared = try #require(LibraryProperties.common(objects.map { LibraryProperties.fields($0, c) }).first { $0.key == "Layer" })
        #expect(shared.editable && shared.kind == .choice(["Top Layer", "Bottom Layer"]))
        let edits = try zip(ids, objects).flatMap { id, object in
            var value = object; try LibraryProperties.set("Layer", layer, in: &value, c)
            return LibraryProperties.edits(value, original: object, item: item, object: id)
        }
        _ = try await session.apply(edits, base: current.token)
    }
    try await edit("Bottom Layer")
    #expect(await session.state().undoCount == 1)
    _ = try await session.undo(); #expect(await !session.state().dirty)
    try await edit("Bottom Layer"); try await session.save()
    let saved = try await PcbLibrary(contentsOf: url).footprint(named: "Footprint").board
    #expect(saved.regions.ids.map { saved.regions[$0]!.header.layer } == [bottom, bottom])
    try await edit("Top Layer"); try await session.save()
    #expect(try Data(contentsOf: url) == opened)
    await store.releaseLibraryOwner(owner)
}

/// A non-rounded stack whose whole-stack entry stores a radius (50): a size edit updates an entry equal to the old top part and keeps its
/// radius; an entry that differs stays; the saved PcbLib reopens with both.
@Test func aSizeEditSyncsTheWholeStackEntryOfANonRoundedStackAndKeepsItsRadius() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "Fixture.PcbLib"); try LibraryFixture.pcb(stackPads: true).write(to: url)
    let store = DocumentStore(), owner = DocumentStore.Owner.make(), session = try await store.library(at: url, for: owner), current = await session.current
    let item = current.document.order[0], board = try #require(current.document.items[item]?.board), ids = Array(board.pads.ids)
    let first = try #require(board.pads[ids[0]])
    func plain(_ entryShape: UInt8, _ size: Int64) -> PadStack {
        var stack = board.padStacks[Int(first.stack!)]
        (stack.roundedRectangle, stack.alternativeShape, stack.cornerRadius) = (false, Array(repeating: 0, count: 32), Array(repeating: 0, count: 32))
        stack.entries[0] = PadStackEntry(layer: PcbLayer(0x0180_0004), shape: entryShape, sizeX: size, sizeY: first.top.sizeY, cornerRadius: 50)
        return stack
    }
    // Matching entry (the old top part): follows the edit, radius kept; differing entry: unchanged.
    var matching = LibraryObject(.pad(first), stack: plain(first.top.shape, first.top.sizeX))
    try LibraryProperties.set("Size X", "70", in: &matching, context)
    guard case let .pad(edited) = matching.primitive, let stack = matching.stack else { Issue.record("pad expected"); return }
    #expect(edited.top.sizeX == 700_000 && stack.entries[0].sizeX == 700_000 && stack.entries[0].shape == first.top.shape && stack.entries[0].cornerRadius == 50)
    var differing = LibraryObject(.pad(first), stack: plain(first.top.shape, first.top.sizeX + 1))
    try LibraryProperties.set("Size X", "70", in: &differing, context)
    #expect(differing.stack?.entries[0].sizeX == first.top.sizeX + 1 && differing.stack?.entries[0].cornerRadius == 50)
    _ = try await session.apply([.replaceObject(item, .pad(ids[0]), .pad(edited)), .replacePadStack(item, ids[0], stack)], base: current.token)
    try await session.save()
    let saved = try await PcbLibrary(contentsOf: url).footprint(named: "Footprint").board
    let pad = try #require(saved.pads.ids.compactMap { saved.pads[$0] }.first), reopened = saved.padStacks[Int(pad.stack!)]
    #expect(pad.top.sizeX == 700_000 && reopened.entries[0].sizeX == 700_000 && reopened.entries[0].cornerRadius == 50)
    await store.releaseLibraryOwner(owner)
}

@Test func anUnsharedStackEditedAloneIsSavedAndReported() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "Fixture.PcbLib"); try LibraryFixture.pcb(stackPads: true).write(to: url)
    let store = DocumentStore(), owner = DocumentStore.Owner.make(), session = try await store.library(at: url, for: owner)
    var current = await session.current
    let item = current.document.order[0], board = try #require(current.document.items[item]?.board), ids = Array(board.pads.ids)
    func stackOnly(_ pad: PadID, _ hole: String) throws -> PadStack {
        let b = current.document.items[item]!.board!, row = b.pads[pad]!
        var object = LibraryObject(.pad(row), stack: b.padStacks[Int(row.stack!)])
        try LibraryProperties.set("Hole shape", hole, in: &object, context)
        guard case .pad(row) = object.primitive else { Issue.record("only the stack should change"); return object.stack! }
        return object.stack!
    }
    // The first edit copies the shared stack, so the second pad's stack is its own and is edited in place, its row unchanged.
    _ = try await session.apply([.replacePadStack(item, ids[0], try stackOnly(ids[0], "Square"))], base: current.token)
    current = await session.current
    let result = try await session.apply([.replacePadStack(item, ids[1], try stackOnly(ids[1], "Round"))], base: current.token)
    #expect(result.changes.changed.contains { $0.kind == "pad" && $0.slot == ids[1].slot })
    try await session.save()
    let saved = try await PcbLibrary(contentsOf: url).footprint(named: "Footprint").board
    let pads = saved.pads.ids.compactMap { saved.pads[$0] }
    #expect(saved.padStacks[Int(pads[0].stack!)].holeShape == 1 && saved.padStacks[Int(pads[1].stack!)].holeShape == 0)
    await store.releaseLibraryOwner(owner)
}

@Test func pendingFieldsSurviveAStackModeChange() throws {
    let shape = PadShape(shape: 1, sizeX: 600_000, sizeY: 600_000)
    let pad = Pad(header: .init(layer: .init(0x0100_0001)), designator: "1", x: 0, y: 0, top: shape, middle: shape, bottom: shape, holeSize: 0, rotation: 0, plated: true, stackMode: 0)
    // Simple to Top-Middle-Bottom with "Size X" typed: every layer takes it.
    var object = LibraryObject(.pad(pad))
    try LibraryProperties.set(["Size X": "70", "Stack mode": "Top-Middle-Bottom"], in: &object, context)
    guard case let .pad(a) = object.primitive else { Issue.record("pad expected"); return }
    #expect(a.stackMode == 1 && [a.top, a.middle, a.bottom].allSatisfy { $0.sizeX == 700_000 })
    // Back to Simple with "Top size X" typed: the typed top size goes to every layer.
    try LibraryProperties.set(["Top size X": "80", "Middle size Y": "20", "Stack mode": "Simple"], in: &object, context)
    guard case let .pad(b) = object.primitive else { Issue.record("pad expected"); return }
    #expect(b.stackMode == 0 && [b.top, b.middle, b.bottom].allSatisfy { $0.sizeX == 800_000 && $0.sizeY == 600_000 })
}

@Test func fontFamiliesAreListedOnceAndPartsAndModesAreChoices() throws {
    var c = context; c.fonts = [.init(name: "Arial", size: 10), .init(name: "Arial", size: 10, bold: true), .init(name: "Arial", size: 10, italic: true), .init(name: "Arial", size: 10)]
    c.modeCount = 2
    var node = SchematicNode(recordKind: SchematicRecord.label.rawValue, content: .text("Text")); node.part = 1; node.font = 1
    var object = LibraryObject(.node(node))
    let fields = Dictionary(uniqueKeysWithValues: LibraryProperties.fields(object, c).map { ($0.key, $0) })
    // Editor-ux J5: one family list (the table's and the installed ones), each family once; no per-entry presets.
    guard case let .font(families)? = fields["Font"]?.kind else { Issue.record("font row expected"); return }
    #expect(families.filter { $0 == "Arial" }.count == 1 && Set(families).count == families.count && families.contains("Helvetica") && families.first == "Arial")
    #expect(fields["Font name"] == nil && fields["Bold"] == nil)
    #expect(fields["Part"]?.kind == .choice(["All Parts", "Part A", "Part B"]) && fields["Display mode"]?.value == "Normal")
    try LibraryProperties.set(["Font": "Arial 10 Bold", "Part": "All Parts", "Display mode": "Alternate 1"], in: &object, c)
    guard case let .node(edited) = object.primitive else { Issue.record("node expected"); return }
    #expect(edited.font == 2 && edited.part == 0 && edited.displayMode == 1)
    // The sidebar and the status area show the part and mode: the bar does not repeat them.
    #expect(!LibraryProperties.info(object, c).properties.contains { ["Part", "Display mode"].contains($0.name) })
}

/// Editor-ux J5: "Family size [Bold] [Italic]" reads back from the end (a family may end in Bold); Apply appends only the
/// added fonts the object still uses, renumbered.
@Test func fontTextParsesFromTheEndAndOnlyUsedAdditionsAreAppended() throws {
    #expect(LibraryProperties.parseFont("Arial Rounded MT Bold 10,5 pt Italic", locale: Locale(identifier: "fr_FR")) == .init(name: "Arial Rounded MT Bold", size: 10.5, italic: true))
    #expect(LibraryProperties.parseFont("Arial") == nil && LibraryProperties.parseFont("Arial 0") == nil)
    let c = context
    var object = LibraryObject(.node(SchematicNode(recordKind: SchematicRecord.label.rawValue, content: .text("Text"))))
    try LibraryProperties.set("Font", "Courier 9", in: &object, c)
    try LibraryProperties.set("Font", "Courier 11 Bold", in: &object, c)
    try LibraryProperties.set("Font", "Courier 9", in: &object, c)
    #expect(c.added.fonts.count == 2)
    var table = c.fonts
    guard case var .node(node) = object.primitive else { Issue.record("node expected"); return }
    try node.remapFonts(from: c.fonts + c.added.fonts, into: &table)
    #expect(table == c.fonts + [.init(name: "Courier", size: 9)] && node.font == 2)
}

@Test func aTrackLengthBeyondTheTickRangeIsShown() throws {
    let track = Track(header: .init(layer: .init(0x0100_0001)), startX: -9_000_000_000_000_000_000, startY: 0, endX: 9_000_000_000_000_000_000, endY: 0, width: 1)
    let length = LibraryProperties.fields(.init(.track(track)), context).first { $0.key == "Length" }?.value
    #expect(length?.hasSuffix(" mil") == true && length?.hasPrefix("1800000000000000") == true)
}

@Test func aViaShowsAltiumGroupsAndItsManualMaskPerSide() throws {
    let names: [UInt32: String] = [0x0100_0001: "Top Layer", 0x0100_0002: "Mid-Layer 1", 0x0100_FFFF: "Bottom Layer"]
    var c = context; c.layers += Board.syntheticLayers.map(\.layer); c.layerName = { names[$0.rawValue] ?? "Other" }
    // A footprint without a copper stack spans Top to Bottom only: the scene draws no other via span.
    #expect(LibraryProperties.fields(.init(.via(.altiumDefault())), c).first { $0.key == "Start layer" }?.kind == .choice(["Top Layer", "Bottom Layer"]))
    var board = Board()
    for (layer, position) in [(0x0100_FFFF, 2), (0x0100_0001, 0), (0x0100_0002, 1), (0x0100_0003, nil)] { board.layers.append(.init(layer: .init(UInt32(layer)), name: "", stackPosition: position)) }
    c.copper = board.copperLayers
    #expect(c.copper == [PcbLayer(0x0100_0001), PcbLayer(0x0100_0002), PcbLayer(0x0100_FFFF)])
    var object = LibraryObject(.via(.altiumDefault()))
    let fields = Dictionary(uniqueKeysWithValues: LibraryProperties.fields(object, c).map { ($0.key, $0) })
    #expect(Set(fields.values.map(\.group)) == ["General", "Location", "Definition", "Masks"] && fields["Layer"] == nil && fields["Paste mask"] == nil)
    #expect(fields["Diameter"]?.value == "50 mil" && fields["Hole size"]?.value == "28 mil" && fields["Solder mask"]?.value == "Rule" && fields["Top expansion"] == nil)
    #expect(fields["Start layer"]?.kind == .choice(["Top Layer", "Mid-Layer 1", "Bottom Layer"]) && fields["End layer"]?.value == "Bottom Layer")
    #expect(LibraryProperties.info(object, c).title == "Via")
    try LibraryProperties.set(["Solder mask": "Manual", "End layer": "Mid-Layer 1", "Diameter": "0.6mm", "Tented bottom": "Yes"], in: &object, c)
    // @241 clear: one value. Set: a separate bottom value (Einsy, Altium 26.1.1).
    #expect(LibraryProperties.fields(object, c).map(\.key).contains("Solder expansion"))
    if case var .via(v) = object.primitive { v.mask?.linked = true; object.primitive = .via(v) }
    try LibraryProperties.set(["Top expansion": "2", "Bottom expansion": "3"], in: &object, c)
    guard case var .via(a) = object.primitive else { Issue.record("via expected"); return }
    #expect(a.mask?.solderMode == 2 && a.mask?.solder == 20_000 && a.mask?.bottomSolder == 30_000 && a.endLayer == PcbLayer(0x0100_0002))
    #expect(a.diameter == 236_220 && a.header.flags & 0x40 != 0 && a.header.flags & 0x20 == 0)
    // Every offered span stays in the scene (visible and pickable).
    for end in c.copper {
        var b = board; var v = a; v.endLayer = end; b.vias.append(v)
        #expect(PCBScene(b).objects.contains { $0.identity.pcb?.kind == .vias && $0.layer == end })
    }
    // @241 clear: one value, which the back follows.
    a.mask?.linked = false; object.primitive = .via(a)
    #expect(!LibraryProperties.fields(object, c).map(\.key).contains("Bottom expansion"))
    try LibraryProperties.set("Solder expansion", "1", in: &object, c)
    guard case let .via(d) = object.primitive else { return }
    #expect(d.mask?.solder == 10_000 && d.mask?.bottomSolder == 10_000)
}

/// Editor-ux G1: a pad lists the stack's signal layers and Multi-Layer; a track also the non-copper and enabled or used
/// mechanical layers, never a plane.
@Test func layerChoicesFollowTheObjectKindAndTheDocument() {
    var board = Board()
    let top = PcbLayer(0x0100_0001), plane = PcbLayer(0x0101_0001), bottom = PcbLayer(0x0100_FFFF), multi = PcbLayer(0x0103_000F)
    for (i, layer) in [top, plane, bottom].enumerated() { board.layers.append(BoardLayer(layer: layer, name: "", stackPosition: i)) }
    board.layers.append(BoardLayer(layer: PcbLayer(0x0102_0001), name: "Mechanical 1", mechanicalEnabled: true))
    board.layers.append(BoardLayer(layer: PcbLayer(0x0102_0002), name: "Mechanical 2"))
    board.tracks.append(Track(header: .init(layer: PcbLayer(0x0102_0005)), startX: 0, startY: 0, endX: 1, endY: 0, width: 1))
    #expect(board.layerChoices(pad: true) == [top, bottom, multi])
    let other = board.layerChoices(pad: false)
    #expect(other == [top, bottom, PcbLayer(0x0102_0001), PcbLayer(0x0102_0005)] + (6...15).map { PcbLayer(0x0103_0000 + UInt32($0)) })
    // A library stack listing only Top still offers Bottom.
    var library = Board(); library.layers.append(BoardLayer(layer: top, name: "Top", stackPosition: 0))
    #expect(library.layerChoices(pad: true) == [top, bottom, multi])
}

/// Editor-ux I5: a plain region offers every layer (DF-136), a cutout region's layer is read only; a text read from a short
/// record does not offer Mechanical 17+ (its writer has no room for it) but keeps its own.
@Test func layerMenusOfferOnlyLayersTheWritersSave() {
    let h = PrimitiveHeader(layer: .init(0x0100_0001)), mech17 = PcbLayer(0x0102_0011)
    var c = context; c.layers += [PcbLayer(0x0102_0001), mech17]; c.layerName = { String($0.rawValue, radix: 16) }
    func layer(_ p: LibraryPrimitive) -> LibraryProperty? { LibraryProperties.fields(.init(p), c).first { $0.key == "Layer" } }
    let outline: [SchematicPoint] = [.init(), .init(x: 100_000), .init(x: 100_000, y: 100_000)]
    let region = layer(.region(header: h, kind: 0, outline: outline, holes: []))
    #expect(region?.editable == true && region?.kind == .choice(["1000001", "103000f", "1020001", "1020011"]))
    #expect(layer(.region(header: h, kind: 1, outline: outline, holes: []))?.editable == false)
    var text = PcbText(header: h, x: 0, y: 0, height: 500_000, strokeWidth: 60_000, rotation: 0, mirrored: false, kind: 0, font: "", text: "A")
    #expect(layer(.text(text))?.kind == .choice(["1000001", "103000f", "1020001", "1020011"]))
    text.shortRecord = true
    #expect(layer(.text(text))?.kind == .choice(["1000001", "103000f", "1020001"]))
    text.header.layer = mech17
    #expect(layer(.text(text))?.kind == .choice(["1000001", "103000f", "1020001", "1020011"]))
}

/// Editor-ux G2: Rule mode shows the expansion of the matching rule, else of the Settings default.
@Test func ruleExpansionComesFromTheRuleOrTheDefault() {
    var board = Board()
    let header = PrimitiveHeader(layer: PcbLayer(0x0100_0001))
    #expect(PropertyFormat.ruleExpansion(paste: false, header: header, board: board, .mil, locale: us) == "No rule")
    #expect(PropertyFormat.ruleExpansion(paste: false, header: header, board: board.withMaskDefaults(solder: 40_000, paste: 0), .mil, locale: us) == "4 mil (Default)")
    board.maskRules = [.init(paste: false, name: "SolderMaskExpansion", expansion: 25_000)]
    let both = board.withMaskDefaults(solder: 40_000, paste: -10_000)
    #expect(PropertyFormat.ruleExpansion(paste: false, header: header, board: both, .mil, locale: us) == "2.5 mil (rule SolderMaskExpansion)")
    #expect(PropertyFormat.ruleExpansion(paste: true, header: header, board: both, .mil, locale: us) == "-1 mil (Default)")
}

/// Editor-ux G2: a short pad record (no mask fields) follows the rules: both bars show the effective values read-only, and a
/// pad with a hole shows no paste.
@Test func aPadWithoutMaskFieldsShowsTheRuleExpansions() throws {
    let shape = PadShape(shape: 1, sizeX: 600_000, sizeY: 600_000)
    var pad = Pad(header: .init(layer: PcbLayer(0x0100_0001)), designator: "1", x: 0, y: 0, top: shape, middle: shape, bottom: shape,
                  holeSize: 0, rotation: 0, plated: false, stackMode: 0)
    var c = context; c.masks = Board().withMaskDefaults(solder: 40_000, paste: 0)
    func fields() -> [String: LibraryProperty] { Dictionary(uniqueKeysWithValues: LibraryProperties.fields(LibraryObject(.pad(pad)), c).map { ($0.key, $0) }) }
    #expect(fields()["Solder mask"] == nil && fields()["Solder expansion"].map { !$0.editable && $0.value == "4 mil (Default)" } == true)
    #expect(fields()["Paste expansion"]?.value == "0 mil (Default)")
    pad.holeSize = 300_000
    #expect(fields()["Paste expansion"] == nil && fields()["Solder expansion"] != nil)
    var board = Board().withMaskDefaults(solder: 40_000, paste: 0); _ = board.pads.append(pad)
    let info = try #require(ObjectInfo.pcb(PrimitiveRef(.pads, 0), in: board, locale: us) { _ in "Top Layer" })
    #expect(info.properties.contains { $0.name == "Solder expansion" && $0.value == "0.1016 mm (Default)" } && !info.properties.contains { $0.name == "Paste mask" })
}

/// I6: a text frame's or note's text is a multi-line field, Altium's `~1` breaks shown as lines; any typed newline is stored as one.
@Test func textFrameAndNoteTextAreLinesStoredWithAltiumBreaks() throws {
    for record in [SchematicRecord.textFrame, .note] {
        var node = SchematicNode.altiumDefault(record); node.properties["TEXT"] = "one~1two"
        var object = LibraryObject(.node(node))
        let text = try #require(LibraryProperties.fields(object, context).first { $0.key == "Text" })
        #expect(text.kind == .lines && text.value == "one\ntwo")
        try LibraryProperties.set("Text", "a\r\nb\nc", in: &object, context)
        guard case let .node(saved) = object.primitive else { Issue.record("not a node"); continue }
        #expect(saved.properties["TEXT"] == "a~1b~1c")
    }
}

@Test func compactPadSizesAndDimensionLabelsCoverEveryStackMode() throws {
    for mode: UInt8 in [0, 1, 2] {
        var object = everyKind().first { if case .pad = $0.primitive { true } else { false } }!
        guard case var .pad(pad) = object.primitive else { return }
        pad.stackMode = mode; object.primitive = .pad(pad)
        let info = LibraryProperties.compact(LibraryProperties.info(object, context))
        let names = Set(info.properties.map(\.name))
        #expect(names.contains("Designator") && names.contains("Hole size"))
        let sizes = mode == 0 ? ["Size X", "Size Y"] : mode == 1 ? ["Top size X", "Top size Y", "Middle size X", "Middle size Y", "Bottom size X", "Bottom size Y"] : ["Top layer", "Bottom layer"]
        #expect(sizes.allSatisfy(names.contains))
        #expect(sizes.allSatisfy(LibraryProperties.dimensionGuide(object).contains))
    }
}

@Test func schematicSharedFactsAndUnitsStayConsistent() throws {
    var sheet = Schematic()
    var wire = SchematicNode.altiumDefault(.wire)
    wire.content = .path([.init(), .init(x: 100_000), .init(x: 100_000, y: 50_000)], closed: false)
    let id = sheet.nodes.append(wire); sheet.drawingOrder = [id]
    for unit in LengthUnit.allCases {
        let context = LibraryPropertyContext(unit: unit, locale: us)
        let query = try #require(ObjectInfo.schematic(id, in: sheet, sheetName: "A", locale: us, unit: unit))
        let fields = LibraryProperties.fields(.init(.node(wire)), context)
        #expect(query.properties.contains { $0.name == "Segments" && $0.value == "2" })
        #expect(query.properties.first { $0.name == "Length" }?.value == fields.first { $0.key == "Length" }?.value)
        #expect(query.properties.first { $0.name == "Length" }?.value.hasSuffix(unit.rawValue) == true)
        var edited = LibraryObject(.node(wire))
        try LibraryProperties.set("Vertices", "0, 0; 1, 0 " + unit.rawValue, in: &edited, context)
        #expect(LibraryProperties.fields(edited, context).first { $0.key == "Length" }?.value == "1 " + unit.rawValue)
    }
}

@Test func compactFullStackPadKeepsDistinctLayerSizes() async throws {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".PcbLib")
    try LibraryFixture.pcb(stackPads: true).write(to: url); defer { try? FileManager.default.removeItem(at: url) }
    let board = try await PcbLibrary(contentsOf: url).footprint(named: "Footprint").board
    var pad = try #require(Array(board.pads.ids).first.flatMap { board.pads[$0] })
    var stack = try #require(pad.stack.map { board.padStacks[Int($0)] })
    pad.stackMode = 2; pad.bottom.sizeX = 800_000
    stack.innerSizeX = Array(repeating: 700_000, count: 29)
    let object = LibraryObject(.pad(pad), stack: stack)
    let compact = LibraryProperties.compact(LibraryProperties.info(object, context))
    #expect(compact.properties.contains { $0.name == "Top layer" && $0.value.contains("60") })
    #expect(compact.properties.contains { $0.name == "Mid 1–29" && $0.value.contains("70") })
    #expect(compact.properties.contains { $0.name == "Bottom layer" && $0.value.contains("80") })
    #expect(LibraryProperties.dimensionGuide(object).contains("Mid 1–29"))
}

@Test func schematicSharedFactsKeepHarnessTypeAndEntryCount() throws {
    var sheet = Schematic()
    var port = SchematicNode.altiumDefault(.port); port.properties["HARNESSTYPE"] = "Signals"
    let portID = sheet.nodes.append(port)
    let connectorID = sheet.nodes.append(.altiumDefault(.harnessConnector))
    var type = SchematicNode.altiumDefault(.harnessType); type.parent = connectorID; type.content = .text("Signals")
    let typeID = sheet.nodes.append(type)
    var entry = SchematicNode.altiumDefault(.harnessEntry); entry.parent = connectorID; entry.properties["NAME"] = "TX"
    let entryID = sheet.nodes.append(entry)
    sheet.drawingOrder = [portID, connectorID, typeID, entryID]
    let portInfo = try #require(ObjectInfo.schematic(portID, in: sheet, sheetName: "A"))
    #expect(portInfo.properties.contains { $0.name == "Harness" && $0.value == "Signals" })
    let connector = try #require(ObjectInfo.schematic(connectorID, in: sheet, sheetName: "A"))
    #expect(connector.properties.contains { $0.name == "Harness type" && $0.value == "Signals" })
    #expect(connector.properties.contains { $0.name == "Entries" && $0.value == "1" })
}

@Test(arguments: [(27, "GND", "|RECORD=17|LOCATION.X=50|LOCATION.Y=0|TEXT=GND|STYLE=4"),
                   (26, "D[0..2]", "|RECORD=25|LOCATION.X=50|LOCATION.Y=0|TEXT=D[0..2]"),
                   (218, "SPI_BUS", "|RECORD=18|LOCATION.X=0|LOCATION.Y=0|WIDTH=50|NAME=SPI|HARNESSTYPE=SPI_BUS")])
func compiledWireNetIsAReadOnlySharedProperty(_ record: Int, _ name: String, _ namer: String) throws {
    let text = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0\n|RECORD=31\n|RECORD=\(record)|LOCATIONCOUNT=2|X1=0|Y1=0|X2=100|Y2=0\n\(namer)\n"
    let sheet = try SchematicDocument(data: Data(text.utf8)).schematic
    let wire = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.recordKind == record })
    let compiled = CompiledProject(sheets: [("A.SchDoc", SheetConnectivity(sheet))], options: .init())
    let info = try #require(ObjectInfo.schematic(wire, in: sheet, sheetName: "A", compiled: compiled, file: "A.SchDoc"))
    let net = try #require(info.properties.first { $0.name == "Net" })
    #expect(net.value == name && info.properties.filter { $0.name == "Net" }.count == 1)
    var context = LibraryPropertyContext(unit: .mil, locale: us)
    context.schematicDetails = [net]
    var object = LibraryObject(.node(try #require(sheet.nodes[wire])))
    let field = try #require(LibraryProperties.fields(object, context).first { $0.key == "Net" })
    #expect(field.value == net.value && !field.editable)
    #expect(throws: CommandError.self) { try LibraryProperties.set("Net", "VCC", in: &object, context) }
}
