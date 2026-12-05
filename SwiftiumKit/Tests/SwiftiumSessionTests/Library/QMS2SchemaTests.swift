import Foundation
import Testing
import SwiftiumModel
import SwiftiumDerived
import SwiftiumTestSupport
@testable import AltiumFormats
@testable import SwiftiumSession

@Suite struct QMS2SchemaTests {
    private func context(_ symbol: Bool = false) -> LibraryPropertyContext {
        .init(unit: .mil, locale: Locale(identifier: "en_US_POSIX"), fonts: [.init()], partCount: 2, modeCount: 2, editingSymbol: symbol)
    }

    @Test(arguments: [false, true])
    func graphicKeysSaveAndReopen(_ symbol: Bool) async throws {
        let source = try SchematicDocument.newSheet()
        let archive = try await EditableLibraryArchive(data: LibraryFixture.schematic(), kind: .schematic)
        let item = archive.original.order[0], c = context(symbol)
        for record in [SchematicRecord.polyline, .line, .rectangle, .pin] {
            var node = SchematicNode.altiumDefault(record)
            node.part = 1
            if record == .line { node.content = .path([.init(), .init(x: 1_000_000)], closed: false) }
            if record == .polyline { node.content = .path([.init(), .init(x: 1_000_000), .init(x: 2_000_000, y: 1_000_000)], closed: false) }
            if record == .rectangle { node.content = .rectangle(.init(x: 2_000_000, y: 1_000_000)) }
            node.properties["LINESTYLEEXT"] = nil
            let key = record == .pin ? "Pin swap ID" : "Line style", value = record == .pin ? "2" : "Dash Dotted"
            var object = LibraryObject(.node(node))
            try LibraryProperties.set(key, value, in: &object, c)
            let saved: SchematicNode
            if symbol {
                let model = try LibraryEdit.insertObject(item, object.primitive).apply(to: archive.original)
                let bytes = try archive.preservingData(model)
                try await archive.verify(bytes, against: model)
                let sheet = try SchematicLibrary(data: bytes).symbol(named: "Symbol", preservingRoot: true).schematic
                saved = try #require(sheet.drawingOrder.last { sheet.nodes[$0]?.record == record }.flatMap { sheet.nodes[$0] })
            } else {
                var sheet = source.schematic
                guard case var .node(edited) = object.primitive else { throw CommandError.invalidArgument("Expected node") }
                edited.parent = sheet.drawingOrder[0]
                if record == .pin {
                    var component = SchematicNode(recordKind: SchematicRecord.component.rawValue, content: .component(currentPart: 1, displayMode: 0, reference: "Symbol")); component.parent = sheet.drawingOrder[0]
                    let parent = sheet.nodes.append(component); sheet.drawingOrder.append(parent); edited.parent = parent
                }
                sheet.drawingOrder.append(sheet.nodes.append(edited))
                let reopened = try SchematicDocument(data: source.preservingData(sheet)).schematic
                saved = try #require(reopened.drawingOrder.last.flatMap { reopened.nodes[$0] })
            }
            #expect(LibraryProperties.fields(.init(.node(saved)), c).first { $0.key == key }?.value == value)
            if record == .pin {
                #expect(saved.properties[symbol ? "SWAPIDGROUP" : "SWAPIDPIN"] == "2")
                #expect(saved.properties[symbol ? "SWAPIDPIN" : "SWAPIDGROUP"] != "2")
            } else {
                #expect(saved.properties["LINESTYLEEXT"] == "3")
                #expect(Int(saved.properties["LINESTYLE"] ?? "0") == 0)
            }
        }
    }

    @Test func schemaOffersOnlySupportedKeys() throws {
        for record in [SchematicRecord.polyline, .line, .rectangle, .roundRectangle, .polygon, .ellipse, .ellipticalArc, .textFrame, .note] {
            var node = SchematicNode.altiumDefault(record)
            node.properties["LINESTYLEEXT"] = "0"
            let field = try #require(LibraryProperties.fields(.init(.node(node)), context()).first { $0.key == "Line style" })
            guard case let .choice(choices) = field.kind else { Issue.record("Style choices expected"); continue }
            #expect(choices.contains("Dash Dotted") == [.polyline, .line, .rectangle].contains(record))
        }
        for record in [SchematicRecord.sheetSymbol, .harnessConnector] {
            var object = LibraryObject(.node(.altiumDefault(record)))
            let fields = LibraryProperties.fields(object, context())
            #expect(!fields.contains { ["Line style", "Transparent"].contains($0.key) })
            for key in ["Line style", "Transparent"] { #expect(throws: CommandError.self) { try LibraryProperties.set(key, "Solid", in: &object, context()) } }
        }
        var node = SchematicNode.altiumDefault(.rectangle); node.part = 1
        var object = LibraryObject(.node(node))
        #expect(!LibraryProperties.fields(object, context()).contains { ["Part", "Display mode"].contains($0.key) })
        for key in ["Part", "Display mode"] { #expect(throws: CommandError.self) { try LibraryProperties.set(key, "Part A", in: &object, context()) } }
        #expect(LibraryProperties.fields(object, context(true)).filter { ["Part", "Display mode"].contains($0.key) }.count == 2)
        let sheetContext = LibraryProperties.sheetContext(nil, selected: nil, info: nil, context: context(true))
        #expect(!LibraryProperties.fields(object, sheetContext).contains { ["Part", "Display mode"].contains($0.key) })
    }

    @Test func polygonAndBezierFactsMeasureTheirDrawnPaths() throws {
        func fields(_ record: SchematicRecord, _ points: [SchematicPoint]) -> [String: String] {
            let node = SchematicNode(recordKind: record.rawValue, content: .path(points, closed: record == .polygon))
            return Dictionary(uniqueKeysWithValues: LibraryProperties.fields(.init(.node(node)), context()).map { ($0.key, $0.value) })
        }
        let triangle: [SchematicPoint] = [.init(), .init(x: 3_000_000), .init(x: 3_000_000, y: 4_000_000)]
        #expect(fields(.polygon, triangle)["Segments"] == "3")
        #expect(fields(.polygon, triangle)["Length"] == "1200 mil")
        #expect(fields(.polyline, triangle)["Length"] == "700 mil")
        let curve: [SchematicPoint] = [.init(), .init(y: 3_000_000), .init(x: 3_000_000, y: 3_000_000), .init(x: 3_000_000)]
        #expect(fields(.bezier, curve)["Segments"] == "1")
        let length = try #require(fields(.bezier, curve)["Length"].flatMap { PropertyFormat.parseLength($0, .mil) })
        #expect(length > 5_970_000 && length < 6_000_000)
        #expect(fields(.bezier, curve + [.init(x: 4_000_000), .init(x: 5_000_000), .init(x: 6_000_000)])["Segments"] == "2")
        for record in [SchematicRecord.polygon, .bezier] { #expect(fields(record, [])["Segments"] == "0" && fields(record, [])["Length"] == "0 mil") }
    }

    @Test func pcbKeysSaveAndReopenWithoutChangingOtherBytes() async throws {
        let archive = try await EditableLibraryArchive(data: LibraryFixture.pcb(stackPads: true, via: true), kind: .pcb)
        let itemID = archive.original.order[0], h = PrimitiveHeader(layer: .init(0x0100_0001), flags: 0x016C)
        var base = archive.original
        for primitive in [LibraryPrimitive.arc(.init(header: h, centerX: 0, centerY: 0, radius: 1_000_000, startAngle: 0, endAngle: 90, width: 100_000)),
                          .fill(.init(header: h, x1: 3_000_000, y1: 2_000_000, x2: 1_000_000, y2: 1_000_000, rotation: 45)),
                          .region(header: h, kind: 0, outline: [.init(), .init(x: 1_000_000), .init(y: 1_000_000)], holes: [])] {
            base = try LibraryEdit.insertObject(itemID, primitive).apply(to: base)
        }
        let savedBase = try archive.preservingData(base)
        let opened = try await EditableLibraryArchive(data: savedBase, kind: .pcb), model = opened.original
        let item = model.items[model.order[0]]!, board = try #require(item.board)
        func objects(_ board: Board) -> [LibraryObjectID] {
            board.tracks.ids.map(LibraryObjectID.track) + board.arcs.ids.map(LibraryObjectID.arc) + board.fills.ids.map(LibraryObjectID.fill) + board.regions.ids.map(LibraryObjectID.region) + board.texts.ids.map(LibraryObjectID.text) + board.pads.ids.map(LibraryObjectID.pad) + board.vias.ids.map(LibraryObjectID.via)
        }
        let ids = objects(board)
        #expect(Set(ids.map { LibraryProperties.kind(.init(LibraryInteraction.primitive($0, in: item)!)) }).count == 7)
        for (index, id) in ids.enumerated() {
            let original = try LibraryInteraction.propertyObject(id, in: item)
            let keys = ["Locked", "Keepout"] + (LibraryProperties.kind(original) == "Fill" ? ["Width", "Height"] : [])
            for key in keys {
                var edited = original
                let value = key == "Width" ? "400 mil" : key == "Height" ? "300 mil" : "Yes"
                try LibraryProperties.set(key, value, in: &edited, context())
                let changed = try LibraryEdit.replaceObject(model.order[0], id, edited.primitive).apply(to: model)
                let bytes = try opened.preservingData(changed)
                try await opened.verify(bytes, against: changed)
                let reopened = try await EditableLibraryArchive(data: bytes, kind: .pcb), back = reopened.original
                let backItem = back.items[back.order[0]]!, backID = objects(backItem.board!)[index]
                let primitive = try LibraryInteraction.propertyObject(backID, in: backItem)
                #expect(LibraryProperties.fields(primitive, context()).first { $0.key == key }?.value == value)
                if ["Locked", "Keepout"].contains(key) {
                    let before = try opened.selectionSource(item: model.order[0], in: model, objects: [id])
                    let after = try reopened.selectionSource(item: back.order[0], in: back, objects: [backID])
                    let a = try #require(before.copiedPrimitives[id]?.bytes), b = try #require(after.copiedPrimitives[backID]?.bytes)
                    let mask: UInt8 = key == "Locked" ? 0x04 : 0x02
                    #expect(a.count == b.count)
                    let differences = a.indices.filter { a[$0] != b[$0] }
                    #expect(differences.count == 1)
                    #expect(differences.allSatisfy { a[$0] ^ b[$0] == mask })
                } else if case let .fill(fill) = primitive.primitive {
                    #expect(fill.x1 == 3_000_000 && fill.y1 == 2_000_000 && fill.rotation == 45)
                    #expect(key == "Width" ? fill.x2 == -1_000_000 : fill.y2 == -1_000_000)
                }
                try LibraryProperties.set(key, LibraryProperties.fields(original, context()).first { $0.key == key }!.value, in: &edited, context())
                #expect(edited == original)
            }
        }
        var fill = LibraryObject(.fill(.init(header: h, x1: 0, y1: 0, x2: 1_000_000, y2: 1_000_000, rotation: 0)))
        for value in ["-1 mil", "1e20 mil", "922337203685477 mil", "bad"] {
            #expect(throws: CommandError.self) { try LibraryProperties.set("Width", value, in: &fill, context()) }
        }
    }

    @Test(arguments: [("oak-dm3370-rae/design/PCB/DM3370_Power.SchDoc", "Line style"),
                      ("cw308t-stm32f/design/altium_src/CW308T_STM32F415_Micro.SchDoc", "Pin swap ID")])
    func nativeSchematicKeysKeepTheirEncoding(_ sample: (String, String)) throws {
        let url = Corpus.root.appending(path: sample.0)
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("QM-S2 schematic corpus missing: \(sample.0)") }
        let document = try SchematicDocument(contentsOf: url), sheet = document.schematic
        let id = try #require(sheet.drawingOrder.first { id in
            guard let node = sheet.nodes[id] else { return false }
            return sample.1 == "Line style" ? node.record == .polyline && node.lineStyle == 3 : node.record == .pin && node.properties["SWAPIDPIN"] == "1"
        })
        let node = sheet.nodes[id]!, ref = try #require(sheet.nodes.source(of: id))
        let native = Data(document.streams[Int(ref.stream)].data[ref.range])
        var object = LibraryObject(.node(node)), edited = sheet
        try LibraryProperties.set(sample.1, sample.1 == "Line style" ? "Dotted" : "2", in: &object, context())
        guard case let .node(value) = object.primitive else { throw CommandError.invalidArgument("Expected node") }
        try edited.nodes.update(id, to: value)
        let back = try SchematicDocument(data: document.preservingData(edited)), backID = back.schematic.drawingOrder[sheet.drawingOrder.firstIndex(of: id)!]
        let savedRef = try #require(back.schematic.nodes.source(of: backID))
        let saved = Data(back.streams[Int(savedRef.stream)].data[savedRef.range])
        if sample.1 == "Pin swap ID" {
            // Same ASCII token, position and one-byte value as Altium; only its value changes.
            var expected = native
            let token = try #require(expected.range(of: Data("|SWAPIDPIN=1".utf8)))
            expected[token.upperBound - 1] = 50
            #expect(saved == expected)
        } else {
            #expect(node.properties["LINESTYLEEXT"] == "3" && node.properties["LINESTYLE"] != "3")
            #expect(back.schematic.nodes[backID]?.properties["LINESTYLEEXT"] == "2")
            #expect(back.schematic.nodes[backID]?.properties["LINESTYLE"] == "2")
        }
        #expect(LibraryProperties.fields(.init(.node(back.schematic.nodes[backID]!)), context()).first { $0.key == sample.1 }?.value == (sample.1 == "Line style" ? "Dotted" : "2"))
    }

    @Test func nativePCBFlagsPatchOnlyTheObservedHeaderBits() async throws {
        let url = Corpus.root.appending(path: "einsy-rambo/design/libraries/3Delight.PcbLib")
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("QM-S2 PCB library corpus missing") }
        let archive = try await EditableLibraryArchive(data: Data(contentsOf: url), kind: .pcb), model = archive.original
        let itemID = try #require(model.order.first { model.items[$0]?.board?.tracks.count ?? 0 > 0 })
        let item = model.items[itemID]!, board = item.board!, trackID = try #require(board.tracks.ids.first { board.tracks[$0]!.header.flags & 0x04 != 0 && board.tracks[$0]!.header.flags & 0x0200 == 0 })
        let id = LibraryObjectID.track(trackID), original = try archive.selectionSource(item: itemID, in: model, objects: [id])
        let native = try #require(original.copiedPrimitives[id]?.bytes)
        #expect(native[6] & 0x04 != 0 && native[7] & 0x02 == 0)
        for (key, offset, mask) in [("Locked", 6, UInt8(0x04)), ("Keepout", 7, UInt8(0x02))] {
            var object = try LibraryInteraction.propertyObject(id, in: item)
            try LibraryProperties.set(key, "Yes", in: &object, context())
            let changed = try LibraryEdit.replaceObject(itemID, id, object.primitive).apply(to: model)
            let bytes = try archive.preservingData(changed)
            try await archive.verify(bytes, against: changed)
            let reopened = try await EditableLibraryArchive(data: bytes, kind: .pcb), back = reopened.original
            let backItem = try #require(back.order.first { back.items[$0]?.name == item.name })
            let backID = LibraryObjectID.track(TrackID(back.items[backItem]!.board!.document, trackID.slot)!)
            let captured = try reopened.selectionSource(item: backItem, in: back, objects: [backID])
            var expected = native; expected[offset] ^= mask
            #expect(captured.copiedPrimitives[backID]?.bytes == expected)
        }
    }
}
