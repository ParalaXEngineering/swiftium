import Foundation
import Darwin
import AltiumFormats
import SwiftiumModel
import SwiftiumDerived
import SwiftiumSession

/// A generated interoperability design, using the same sessions and writers as the editors.
func sampleProject(_ args: ArraySlice<String>) async throws {
    let a = parse(args, options: ["--template"])
    guard let path = a.options["--template"] else { throw CommandError.invalidArgument("sample-project requires a new output folder and --template <SchDot>") }
    let template = URL(filePath: path)
    _ = try SchematicEdit.template(contentsOf: template)
    let folder = a.file
    // Exclusive directory creation also refuses an existing empty folder or symlink.
    guard mkdir(folder.path, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    // shortcut: failures retain the partial project for diagnosis; retry with a new folder.
    let projectURL = folder.appending(path: "Sample.PrjPcb")
    let schlibURL = folder.appending(path: "Sample.SchLib"), pcblibURL = folder.appending(path: "Sample.PcbLib")
    let topURL = folder.appending(path: "Top.SchDoc"), childURL = folder.appending(path: "Child.SchDoc")
    let store = DocumentStore(), owner = DocumentStore.Owner.make()
    try await LibraryFile.create(at: schlibURL)
    try await LibraryFile.create(at: pcblibURL)
    let symbols = try await store.library(at: schlibURL, for: owner)
    let footprints = try await store.library(at: pcblibURL, for: owner)
    let definitions = [("Resistor", "R", "R_AXIAL", 2), ("Capacitor", "C", "C_RADIAL", 2), ("Connector4", "J", "HDR_1X4", 4)]
    for (index, definition) in definitions.enumerated() {
        let (name, prefix, footprint, count) = definition
        if index == 0 {
            let current = await symbols.current
            _ = try await symbols.apply([.rename(current.document.order[0], name)], base: current.token)
            let pcb = await footprints.current
            _ = try await footprints.apply([.rename(pcb.document.order[0], footprint)], base: pcb.token)
        } else {
            let symbol = try await symbols.newItemDraft(named: name)
            _ = try await symbols.apply([.add(symbol)], base: await symbols.current.token)
            let pcb = try await footprints.newItemDraft(named: footprint)
            _ = try await footprints.apply([.add(pcb)], base: await footprints.current.token)
        }
        let current = await symbols.current, itemID = current.document.order[index]
        let sheet = current.document.items[itemID]!.schematic!
        let rootID = sheet.drawingOrder[0]
        var root = sheet.nodes[rootID]!; root.properties["PARTCOUNT"] = "2"
        _ = try await symbols.apply([.replaceObject(itemID, .node(rootID), .node(root))], base: current.token)
        if let id = sheet.drawingOrder.first(where: { sheet.nodes[$0]?.record == .designator }) {
            var node = sheet.nodes[id]!; node.content = .text(prefix + "?")
            _ = try await symbols.apply([.replaceObject(itemID, .node(id), .node(node))], base: await symbols.current.token)
        } else {
            var node = SchematicNode.altiumDefault(.designator); node.content = .text(prefix + "?")
            _ = try await symbols.apply([.insertObject(itemID, .node(node))], base: await symbols.current.token)
        }
        var body = SchematicNode.altiumDefault(.rectangle)
        body.part = 1; body.displayMode = 0
        body.location = point(0, 100); body.content = .rectangle(point(400, -Int64(count) * 100))
        _ = try await symbols.apply([.insertObject(itemID, .node(body))], base: await symbols.current.token)
        for n in 1...count {
            var pin = SchematicNode.altiumDefault(.pin)
            pin.part = 1; pin.displayMode = 0
            pin.location = point(400, -Int64(n - 1) * 100)
            pin.content = .pin(length: 2_000_000, conglomerate: 0x18, name: String(n), designator: String(n))
            pin.properties["ELECTRICAL"] = "4" // Passive: every pin must still connect.
            _ = try await symbols.apply([.insertObject(itemID, .node(pin))], base: await symbols.current.token)
            let shape = PadShape(shape: 1, sizeX: 600_000, sizeY: 600_000)
            let pad = Pad(header: .init(layer: PcbLayer(0x01000001)), designator: String(n), x: 0, y: Int64(n - 1) * 1_000_000,
                          top: shape, middle: shape, bottom: shape, holeSize: 0, rotation: 0, plated: true, stackMode: 0, mask: PCBMaskSettings())
            let pcb = await footprints.current
            _ = try await footprints.apply([.insertObject(pcb.document.order[index], .pad(pad))], base: pcb.token)
        }
        // Keep the implementation subtree contiguous after all drawing records, as in native libraries.
        var item = await symbols.current.document.items[itemID]!
        var ordered = item.schematic!
        let implementationIDs = ordered.drawingOrder.filter { ordered.nodes[$0]?.record == .implementationList }
        ordered.drawingOrder.removeAll { implementationIDs.contains($0) }
        ordered.drawingOrder.append(contentsOf: implementationIDs)
        item.schematic = ordered
        _ = try await symbols.apply([.replace(itemID, item)], base: await symbols.current.token)
        let list: SchematicNodeID
        if let existing = implementationIDs.first { list = existing }
        else {
            _ = try await symbols.apply([.insertObject(itemID, .node(SchematicNode(recordKind: 44, content: .container)))], base: await symbols.current.token)
            list = await symbols.current.document.items[itemID]!.schematic!.drawingOrder.last!
        }
        var model = SchematicNode(recordKind: 45, content: .container, properties: ["MODELNAME":footprint, "MODELTYPE":"PCBLIB", "DATAFILECOUNT":"1", "MODELDATAFILEENTITY0":footprint, "MODELDATAFILEKIND0":"PCBLib", "MODELDATAFILE0":"Sample.PcbLib", "ISCURRENT":"T", "UNIQUEID":SchematicNode.newUniqueID(avoiding: [])])
        model.parent = list
        _ = try await symbols.apply([.insertObject(itemID, .node(model))], base: await symbols.current.token)
        let modelID = await symbols.current.document.items[itemID]!.schematic!.drawingOrder.last!
        for kind in [46, 48] {
            var node = SchematicNode(recordKind: kind, content: .container); node.parent = modelID
            _ = try await symbols.apply([.insertObject(itemID, .node(node))], base: await symbols.current.token)
        }
    }
    try await symbols.save(); try await footprints.save()
    await store.releaseLibraryOwner(owner)
    try await SheetFile.create(at: topURL, template: template)
    try await SheetFile.create(at: childURL, template: template)
    var project = try await ProjectFile.create(at: projectURL)
    for url in [topURL, childURL, schlibURL, pcblibURL] { project = try await ProjectFile.add(url, to: projectURL, document: project) }
    let session = try await ProjectSession.open(projectURL, store: DocumentStore())
    do {
        let top = try await session.sheetEditor(at: topURL.path), child = try await session.sheetEditor(at: childURL.path)
        let library = try SchematicLibrary(contentsOf: schlibURL)
        for (editor, name, at) in [(top, "Connector4", point(200, 1000)), (child, "Resistor", point(200, 1000)), (child, "Capacitor", point(200, 600))] {
            let symbol = try library.symbol(named: name, preservingRoot: true)
            let item = EditableLibraryItem(name: name, storage: name, schematic: symbol.schematic, fonts: symbol.fonts, problems: symbol.problems.map(\.message))
            _ = try await editor.apply([try .place(item, at: at, library: "Sample.SchLib")], base: await editor.current.token)
        }
        func place(_ editor: SheetEditingSession, _ kind: SchematicRecord, _ points: [SchematicPoint], _ text: String? = nil, file: String? = nil) async throws {
            _ = try await editor.apply([.insert(try Schematic.placing(kind, through: points, text: text, file: file))], base: await editor.current.token)
        }
        for (n, net) in ["+3V3", "GND", "SIGNAL", "RETURN"].enumerated() {
            let y = Int64(1000 - n * 100)
            try await place(top, .wire, [point(800, y), point(1000, y)])
            try await place(top, n < 2 ? .powerPort : .netLabel, [point(1000, y)], net)
        }
        // Ports and matching sheet entries carry SIGNAL and RETURN across the hierarchy.
        try await place(top, .sheetSymbol, [point(1400, 1000), point(1800, 600)], "Child", file: "Child.SchDoc")
        let sheet = await top.current.document.schematic
        let boxID = sheet.drawingOrder.first { sheet.nodes[$0]?.record == .sheetSymbol }!, box = sheet.nodes[boxID]!
        for (offset, net) in [(Int64(100), "SIGNAL"), (Int64(200), "RETURN")] {
            var entry = SchematicNode.altiumDefault(.sheetEntry); entry.properties["NAME"] = net
            try entry.place(on: box, at: point(1400, 1000 - offset)); entry.parent = boxID
            _ = try await top.apply([.add(entry)], base: await top.current.token)
            try await place(top, .wire, [point(1200, 1000 - offset), point(1400, 1000 - offset)])
            try await place(top, .netLabel, [point(1200, 1000 - offset)], net)
        }
        for (y, net, kind) in [(Int64(1000), "+3V3", SchematicRecord.powerPort), (900, "SIGNAL", .port), (600, "RETURN", .port), (500, "GND", .powerPort)] {
            try await place(child, .wire, [point(800, y), point(1000, y)])
            try await place(child, kind, [point(1000, y)], net)
        }
        let changes = try await session.annotate()
        guard changes.refused.isEmpty else { throw CommandError.refused(reason: changes.summary) }
        for change in changes { try await session.sheetEditor(at: change.path).save() }
        try await top.save(); try await child.save()
        let compiled = try await session.compiled()
        guard compiled.issues.isEmpty, compiled.violations.isEmpty else { throw CommandError.refused(reason: "Sample project compile: \(compiled.issues); \(compiled.violations)") }
        await session.close()
    } catch { await session.close(); throw error }
    try await netlist([projectURL.path, "--output", folder.appending(path: "Expected.NET").path][...])
    if a.json { print(try jsonLine(["created": folder.path])) }
    else { print("Created \(folder.path)") }
}

private func point(_ x: Int64, _ y: Int64) -> SchematicPoint { .init(x: x * 10_000, y: y * 10_000) }
