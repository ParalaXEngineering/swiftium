import Foundation
import AltiumFormats
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorWorkspace

/// Every object kind's modal as `InspectorLayout` lays out its default record (sheet and library kinds) and the PcbLib fixture's primitives.
@MainActor private func layoutObjects() async throws -> [(LibraryObject, LibraryPropertyContext)] {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("Generated.PcbLib"); try LibraryFixture.pcb(stackPads: true, via: true).write(to: url)
    let project = try await ProjectSession.open(document: url)
    let tab = try #require(project.references.first.flatMap { DocumentTab(project: project.url, reference: $0) })
    let editor = LibraryViewer(tab: tab, pickedURL: url, store: DocumentStore(), scopes: SecurityScopes(), defaults: EditorSettings.store)
    await editor.waitUntilLoaded()
    let deadline = ContinuousClock.now + .seconds(10)
    while editor.scene == nil, editor.error == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    await project.close()
    let board = try #require(editor.item?.board)
    let records: [SchematicRecord] = [.component, .pin, .label, .line, .polyline, .polygon, .bezier, .arc, .ellipticalArc, .ellipse, .pie, .rectangle, .roundRectangle, .textFrame, .note, .image,
                                      .wire, .bus, .busEntry, .netLabel, .powerPort, .port, .junction, .noERC, .sheetSymbol, .sheetEntry, .harnessConnector, .harnessEntry, .signalHarness,
                                      .parameterSet, .blanket, .parameter, .designator]
    var objects = records.map { LibraryObject(.node($0 == .image ? SchematicNode(recordKind: SchematicRecord.image.rawValue, content: .image(corner: .init(x: 100_000, y: 100_000))) : .altiumDefault($0))) }
    objects.append(.init(.node(.altiumDefault(.powerPort, offSheet: true))))
    // A pin with a custom name and designator position and font: their margin, orientation, font and colour rows.
    var pin = SchematicNode.altiumDefault(.pin); pin.properties["PINNAME_POSITIONCONGLOMERATE"] = "17"; pin.properties["PINDESIGNATOR_POSITIONCONGLOMERATE"] = "17"
    objects.append(.init(.node(pin)))
    objects += board.pads.ids.compactMap { board.pads[$0] }.map { LibraryObject(.pad($0), stack: $0.stack.flatMap { board.padStacks.indices.contains(Int($0)) ? board.padStacks[Int($0)] : nil }) }
    objects += board.tracks.ids.compactMap { board.tracks[$0] }.map { LibraryObject(.track($0)) } + board.arcs.ids.compactMap { board.arcs[$0] }.map { LibraryObject(.arc($0)) }
    objects += board.vias.ids.compactMap { board.vias[$0] }.map { LibraryObject(.via($0)) } + board.fills.ids.compactMap { board.fills[$0] }.map { LibraryObject(.fill($0)) }
    objects += board.texts.ids.compactMap { board.texts[$0] }.map { LibraryObject(.text($0)) }
    let top = PrimitiveHeader(layer: PcbLayer(0x0100_0001))
    objects += [LibraryObject(.arc(Arc(header: top, centerX: 0, centerY: 0, radius: 100_000, startAngle: 0, endAngle: 90, width: 10_000))),
                LibraryObject(.fill(Fill(header: top, x1: 0, y1: 0, x2: 100_000, y2: 50_000, rotation: 0))),
                LibraryObject(.region(header: top, kind: 0, outline: [.init(), .init(x: 100_000), .init(y: 100_000)], holes: []))]
    var context = LibraryPrimitiveDraft.context(.mil, fonts: [.init()]); context.partCount = 2; context.modeCount = 2
    var parts = context; parts.editingComponent = true
    return objects.map { object in (object, { if case let .node(n) = object.primitive, n.record == .component { parts } else { context } }()) }
}

@MainActor @Suite struct InspectorLayoutRuleTests {
    /// Editor-ux J5 (QM a5): every editable key sits in a named section of its board; More holds only read-only facts. Junction
    /// includes its size and lock properties.
    @Test(.isolatedSettings) func inspectorLayoutKeepsEditableKeysOutOfMore() async throws {
        var offenders: [String] = [], boards = Set<String>(), keys = Set<String>()
        for (object, context) in try await layoutObjects() {
            let board = InspectorLayout.board(object)
            boards.insert(board)
            let properties = LibraryProperties.fields(object, context)
            keys.formUnion(properties.map(\.key))
            let more = InspectorLayout.resolve(board, properties).filter { $0.title == "More" }.flatMap(\.rows).flatMap(\.keys)
            let editable = properties.filter { $0.editable && more.contains($0.key) }.map(\.key)
            if !editable.isEmpty { offenders.append("\(board): \(editable.joined(separator: ", "))") }
        }
        #expect(offenders.isEmpty, "Editable keys in More: \(offenders.sorted().joined(separator: "; "))")
        // Editor-ux J5: an owner part outside the symbol's parts (a default record's -1) has no Part control.
        var unowned = SchematicNode.altiumDefault(.rectangle); unowned.part = -1
        var context = LibraryPrimitiveDraft.context(.mil); context.partCount = 2
        let rows = InspectorLayout.resolve("Rectangle", LibraryProperties.fields(.init(.node(unowned)), context)).flatMap(\.rows).flatMap(\.keys)
        #expect(!rows.contains("Part") && rows.contains("Line style"))
        #expect(keys.isSuperset(of: ["X2", "Line style", "Name margin", "Designator font", "Part swap ID"]))
        #expect(boards.isSuperset(of: InspectorLayout.designed), "\(InspectorLayout.designed.subtracting(boards))")
    }

    // partAndDisplayModeBelongOnlyToSchLibObjects moved to SwiftiumEditorLibraryTests/Library/InspectorLayoutTests.swift.
}
