#if os(macOS)
import Foundation
import Testing
import SwiftiumTestSupport
import AltiumFormats
import SwiftiumModel
import SwiftiumDerived
import SwiftiumSession

private final class SampleCLIMarker {}
@Test func sampleProjectCreatesReopenableHierarchyLibrariesAndExpectedNets() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let template = folder.appending(path: "Blank.SchDot")
    var blank = try SchematicDocument.newSheet()
    var marker = SchematicNode.altiumDefault(.label)
    marker.location = .init(x: 1_000_000, y: 1_000_000); marker.content = .text("Generated test template marker")
    blank = try SchematicEdit.add(marker).apply(to: blank)
    let templateBytes = try blank.preservingData(blank.schematic)
    try templateBytes.write(to: template)
    let output = folder.appending(path: "Pack")
    func run() throws -> Int32 {
        let process = try TestProcess.run(Bundle(for: SampleCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
            ["sample-project", output.path, "--template", template.path, "--json"], mergeStandardError: true)
        let log = Data(process.out.utf8)
        if process.status == 0 {
            let result = try #require(JSONSerialization.jsonObject(with: log) as? [String: String])
            #expect(result["created"] == output.path)
        } else { print(String(decoding: log, as: UTF8.self)) }
        return process.status
    }
    try #require(run() == 0)
    let projectURL = output.appending(path: "Sample.PrjPcb")
    let projectBytes = try Data(contentsOf: projectURL)
    #expect(try run() != 0)
    #expect(try Data(contentsOf: projectURL) == projectBytes)
    let document = try ProjectDocument(contentsOf: projectURL)
    #expect(document.problems.isEmpty)
    for name in ["Top", "Child"] {
        let sheet = try SchematicDocument(contentsOf: output.appending(path: name + ".SchDoc"))
        #expect(sheet.problems.isEmpty)
        #expect(sheet.schematic.imageProblems.isEmpty)
        #expect(sheet.schematic.nodes.ids.contains { sheet.schematic.nodes[$0]?.content == .text("Generated test template marker") })
        let components = SchematicObjects(sheet.schematic).components
        #expect(Set(components.map(\.reference)) == (name == "Top" ? Set(["J1"]) : Set(["R1", "C1"])))
        for component in components {
            #expect(component.partCount == 1 && component.currentPart == 1)
            let origin = try #require(sheet.schematic.nodes[component.id]?.location)
            #expect(origin.x % 1_000_000 == 0 && origin.y % 1_000_000 == 0)
            for id in sheet.schematic.drawingOrder where sheet.schematic.nodes[id]?.parent == component.id {
                if let node = sheet.schematic.nodes[id], ![.designator, .parameter, .implementationList].contains(node.record) { #expect(node.part >= 1) }
            }
        }
    }
    let symbols = try SchematicLibrary(contentsOf: output.appending(path: "Sample.SchLib"))
    let pcb = try PcbLibrary(contentsOf: output.appending(path: "Sample.PcbLib"))
    #expect(symbols.items.count == 3 && pcb.items.count == 3)
    for (symbol, footprint, count) in [("Resistor", "R_AXIAL", 2), ("Capacitor", "C_RADIAL", 2), ("Connector4", "HDR_1X4", 4)] {
        let item = try symbols.symbol(named: symbol, preservingRoot: true)
        #expect(item.problems.isEmpty)
        let index = try #require(symbols.items.firstIndex { $0.name == symbol })
        #expect(symbols.properties["PARTCOUNT\(index)"] == "2")
        let rootID = try #require(item.schematic.drawingOrder.first)
        #expect(item.schematic.nodes[rootID]?.properties["PARTCOUNT"] == "2")
        for id in item.schematic.drawingOrder.dropFirst() {
            if let node = item.schematic.nodes[id], ![.designator, .parameter, .implementationList, .implementation, .implementationParameters, .mapDefinerList, .mapDefiner].contains(node.record) { #expect(node.part >= 1) }
        }
        let pins = item.schematic.all(SchematicPin.init)
        #expect(pins.count == count)
        #expect(pins.map(\.location.y).sorted() == (0..<count).map { -Int64($0) * 1_000_000 }.sorted())
        for pin in pins {
            #expect(pin.location.x == 4_000_000 && pin.length == 2_000_000)
            let source = try #require(item.schematic.nodes.source(of: pin.id))
            let raw = Data(item.streams[Int(source.stream)].data[source.range])
            // Binary pins: flag 1, type 2, length in little-endian 10 mil units.
            #expect(raw[3] == 1 && Array(raw[4..<8]) == [2, 0, 0, 0])
            let descriptionLength = Int(raw[16])
            #expect(Array(raw[(20 + descriptionLength)..<(22 + descriptionLength)]) == [20, 0])
        }
        let body = try #require(item.schematic.drawingOrder.compactMap { item.schematic.nodes[$0] }.first { $0.record == .rectangle })
        #expect(body.location == .init(x: 0, y: 1_000_000))
        #expect(body.content == .rectangle(.init(x: 4_000_000, y: -Int64(count) * 1_000_000)))
        try expectNativeModelOrder(item.schematic)
        let expectedKeys = [44: ["RECORD"], 45: ["RECORD", "OWNERINDEX", "INDEXINSHEET", "MODELNAME", "MODELTYPE", "DATAFILECOUNT", "MODELDATAFILE0", "MODELDATAFILEENTITY0", "MODELDATAFILEKIND0", "ISCURRENT", "UNIQUEID"], 46: ["RECORD", "OWNERINDEX"], 48: ["RECORD", "OWNERINDEX"]]
        for id in item.schematic.drawingOrder {
            guard let node = item.schematic.nodes[id], let keys = expectedKeys[node.recordKind] else { continue }
            let source = try #require(item.schematic.nodes.source(of: id))
            let raw = Data(item.streams[Int(source.stream)].data[source.range])
            #expect(raw.last == 0 && raw[3] == 0)
            let text = try #require(String(data: raw.dropFirst(4).dropLast(), encoding: .windowsCP1252))
            #expect(propertyKeys(text) == keys)
        }
        let objects = SchematicObjects(item.schematic)
        #expect(objects.components.first?.footprint == footprint)
        #expect(objects.components.first?.partCount == 1)
        let pads = try await pcb.footprint(named: footprint)
        #expect(pads.problems.isEmpty && pads.board.pads.count == count)
        #expect(Set(pads.board.pads.ids.map { pads.board.pads[$0]!.designator }) == Set((1...count).map(String.init)))
    }
    #expect(try Data(contentsOf: template) == templateBytes)
    let session = try await ProjectSession.open(projectURL, store: DocumentStore())
    let compiled = try await session.compiled()
    #expect(compiled.issues.isEmpty && compiled.violations.isEmpty)
    #expect(compiled.instances.count == 2 && compiled.components.count == 3)
    let expected = ["+3V3": Set(["J1.1", "R1.1"]), "GND": Set(["J1.2", "C1.2"]), "SIGNAL": Set(["J1.3", "R1.2"]), "RETURN": Set(["J1.4", "C1.1"])]
    let exported = NetlistCheck.wireList(try String(contentsOf: output.appending(path: "Expected.NET"), encoding: .windowsCP1252))
    #expect(exported.components == Set(["R1", "C1", "J1"]))
    #expect(exported.nets.count == expected.count)
    for net in exported.nets { #expect(expected[net.name] == net.pins) }
    #expect(NetlistCheck(schematic: NetlistCheck.schematic(compiled), other: exported).partitionsMatch)
    for (net, pins) in expected {
        for pin in pins { #expect(compiled.net(ofPin: pin)?.name == net) }
    }
    #expect(compiled.nets.count == expected.count)
    await session.close()
}

/// Native schema evidence only; no native tokens or contents are copied into generated files.
@Test func sampleProjectModelContainerSchemaMatchesNativeLibrary() throws {
    let root = Corpus.repo
    let url = Corpus.libraries.appending(path: "ParalaX/Symbols/Sensors/MCP9600T.SchLib")
    guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("Native SchLib evidence unavailable") }
    let bytes = try Data(contentsOf: url), library = try SchematicLibrary(data: bytes)
    let symbol = try library.symbol(named: try #require(library.items.first?.name), preservingRoot: true)
    let expected = [44: ["RECORD"], 45: ["RECORD", "OWNERINDEX", "INDEXINSHEET", "MODELNAME", "MODELTYPE", "DATAFILECOUNT", "MODELDATAFILE0", "MODELDATAFILEENTITY0", "MODELDATAFILEKIND0", "ISCURRENT", "UNIQUEID"], 46: ["RECORD", "OWNERINDEX"], 48: ["RECORD", "OWNERINDEX"]]
    try expectNativeModelOrder(symbol.schematic)
    var found = Set<Int>()
    for id in symbol.schematic.drawingOrder {
        guard let node = symbol.schematic.nodes[id], let keys = expected[node.recordKind] else { continue }
        let source = try #require(symbol.schematic.nodes.source(of: id))
        let raw = Data(symbol.streams[Int(source.stream)].data[source.range])
        #expect(raw.last == 0 && raw[3] == 0)
        let text = try #require(String(data: raw.dropFirst(4).dropLast(), encoding: .windowsCP1252))
        #expect(propertyKeys(text) == keys)
        found.insert(node.recordKind)
    }
    #expect(found == Set([44, 45, 46, 48]))
    #expect(try Data(contentsOf: url) == bytes)
}

/// The reopened record stream keeps the native contiguous model subtree after every drawing record.
private func expectNativeModelOrder(_ sheet: Schematic) throws {
    let order = sheet.drawingOrder
    let start = try #require(order.firstIndex { sheet.nodes[$0]?.recordKind == 44 })
    let ids = Array(order[start...])
    #expect(ids.compactMap { sheet.nodes[$0]?.recordKind } == [44, 45, 46, 48])
    try #require(ids.count == 4)
    #expect(sheet.nodes[ids[0]]?.parent == order.first)
    #expect(sheet.nodes[ids[1]]?.parent == ids[0])
    #expect(sheet.nodes[ids[2]]?.parent == ids[1])
    #expect(sheet.nodes[ids[3]]?.parent == ids[1])
}

private func propertyKeys(_ text: String) -> [String] {
    text.split(separator: "|").compactMap { $0.split(separator: "=", maxSplits: 1).first.map { $0.uppercased() } }
}
#endif
