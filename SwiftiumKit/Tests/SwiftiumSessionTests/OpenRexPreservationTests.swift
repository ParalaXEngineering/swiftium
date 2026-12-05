import AltiumContainer
import AltiumFormats
import CryptoKit
import Foundation
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing

@Test func openRexComponentMoveHasIndependentBytesAndExactUndoRedo() async throws {
    let url = Corpus.refs.appending(path: "imx6rex_openrex_v1i1/source/OpenRex_V1I1_PCB.PcbDoc")
    guard FileManager.default.fileExists(atPath: url.path) else {
        try Test.cancel("Optional OpenRex V1I1 candidate absent under SWIFTIUM_REFS")
    }
    let document = try await PcbDocument(contentsOf: url)
    let hash = SHA256.hash(data: document.source.container.data).map { String(format: "%02x", $0) }.joined()
    try #require(hash == "8ad2f0044e725c1d3d70ad82956a198e5616f24862d8a3cc32da18392734d68b")
    let component = try #require(document.board.components.ids.first { document.board.components[$0]?.designator == "C437" })
    try #require(component.slot == 4)
    let session = DocumentSession(document)
    let base = await session.current
    try await session.apply(Transaction("Move C437 by one mil on each axis", base: base.token,
        commands: [MoveComponent(component: component, deltaX: 10_000, deltaY: 10_000)]))
    let moved = await session.current
    let movedBytes = try moved.document.preservingData()
    let saved = try CompoundFile(data: movedBytes)
    var changedRecords: [String: Int] = [:]
    for stream in document.source.streams {
        var expected = Data(stream.bytes)
        for (index, range) in stream.records.enumerated() {
            var record = Data(expected[range])
            func integer<T: FixedWidthInteger>(_ at: Int, _: T.Type) -> T {
                record.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: at, as: T.self).littleEndian }
            }
            func addCoordinate(_ at: Int) {
                var value = (integer(at, Int32.self) + 10_000).littleEndian
                withUnsafeBytes(of: &value) { record.replaceSubrange(at..<at + 4, with: $0) }
            }
            func replace(_ old: String, _ new: String) throws {
                try #require(old.utf8.count == new.utf8.count)
                let found = try #require(record.range(of: Data(old.utf8)))
                record.replaceSubrange(found, with: new.utf8)
            }
            // Expected offsets come from the format notes, independently of the writer.
            switch stream.path {
            case "Components6/Data" where index == 4:
                try replace("|X=7244.0946mil|Y=7755.9056mil|", "|X=7245.0946mil|Y=7756.9056mil|")
            case "Tracks6/Data", "Texts6/Data":
                guard integer(12, UInt16.self) == 4 else { continue }
                for offset in stream.path == "Tracks6/Data" ? [18, 22, 26, 30] : [18, 22] { addCoordinate(offset) }
            case "Pads6/Data":
                var payload = 1
                for _ in 0..<4 { payload += 4 + Int(integer(payload, UInt32.self)) }
                payload += 4
                guard integer(payload + 7, UInt16.self) == 4 else { continue }
                addCoordinate(payload + 13); addCoordinate(payload + 17)
            case "ComponentBodies6/Data", "ShapeBasedComponentBodies6/Data":
                guard integer(12, UInt16.self) == 4 else { continue }
                let propertyLength = Int(integer(23, UInt32.self))
                try replace("MODEL.2D.X=7244.0906mil|MODEL.2D.Y=7755.903mil|", "MODEL.2D.X=7245.0906mil|MODEL.2D.Y=7756.903mil|")
                let count = Int(integer(27 + propertyLength, UInt32.self))
                let start = 31 + propertyLength
                if stream.path == "ComponentBodies6/Data" {
                    for point in 0..<count {
                        for offset in [0, 8] {
                            let at = start + point * 16 + offset
                            var value = (Double(bitPattern: integer(at, UInt64.self)) + 10_000).bitPattern.littleEndian
                            withUnsafeBytes(of: &value) { record.replaceSubrange(at..<at + 8, with: $0) }
                        }
                    }
                } else {
                    for point in 0...count {
                        let at = start + point * 37
                        try #require(record[at] == 0) // This reference body has straight vertices.
                        addCoordinate(at + 1); addCoordinate(at + 5)
                    }
                }
            default: continue
            }
            changedRecords[stream.path, default: 0] += 1
            expected.replaceSubrange(range, with: record)
        }
        let result = try #require(saved.stream(stream.path))
        #expect(Data(saved.bytes(of: result)) == expected, "\(stream.path)")
    }
    #expect(changedRecords == ["Components6/Data": 1, "Tracks6/Data": 8, "Pads6/Data": 2,
                              "Texts6/Data": 3, "ComponentBodies6/Data": 1, "ShapeBasedComponentBodies6/Data": 1])
    #expect(movedBytes != document.source.container.data)
    try await session.undo()
    let undone = await session.current
    #expect(try undone.document.preservingData() == document.source.container.data)
    #expect(undone.token != base.token && undone.token != moved.token)
    try await session.redo()
    let redone = await session.current
    #expect(try redone.document.preservingData() == movedBytes)
    #expect(redone.token != moved.token)
    let output = FileManager.default.temporaryDirectory.appending(path: "OpenRex-\(UUID().uuidString).PcbDoc")
    defer { try? FileManager.default.removeItem(at: output) }
    try await redone.document.savePreserving(to: output)
    #expect(try Data(contentsOf: output) == movedBytes)
    #expect(try Data(contentsOf: url) == document.source.container.data)
}
