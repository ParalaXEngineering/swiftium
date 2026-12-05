import AltiumContainer
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import AltiumFormats

@Suite struct LibraryCreationNativeTests {
    private func native(_ path: String) throws -> CompoundFile {
        try CompoundFile(data: Data(contentsOf: Corpus.removed("pluots_altium/altium/tests/samples/" + path)))
    }
    private func records(_ data: Data) throws -> [[String]] {
        var cursor = LibraryCursor(data), result: [[String]] = []
        while cursor.offset < data.count {
            let block = try cursor.propblock()
            #expect(block.flag == 0)
            let text = try #require(String(data: block.payload, encoding: .windowsCP1252))
            result.append(text.trimmingCharacters(in: CharacterSet(charactersIn: "\0")).split(separator: "|").map(String.init).filter {
                !$0.uppercased().hasPrefix("UNIQUEID=")
            })
        }
        return result
    }
    @Test func schematicDefaultMatchesNativeEmptyLibrary() async throws {
        let source = try native("schlib/empty.SchLib")
        let generated = try await EditableLibraryArchive.newLibrary(kind: .schematic)
        let header = try records(libraryStream(source,"FileHeader")).map { $0.map { $0 == "PartCount0=1" ? "PartCount0=2" : $0 } }
        #expect(try records(libraryStream(generated.container, "FileHeader")) == header)
        let expected = try records(libraryStream(source, "COMPONENT_1/Data")).enumerated().map { index, record in
            record.map { token in
                if token == "PartCount=1" { return "PartCount=2" }
                if token == "Location.X=-5" { return "Location.X=-10" }
                if token == "Location.Y=5", index == 1 { return "Location.Y=10" }
                if token == "Location.Y=-15", index == 2 { return "Location.Y=-20" }
                return token
            }
        }
        #expect(expected.count == 4)
        #expect(try records(libraryStream(generated.container, "COMPONENT_1/Data")) == expected)
        let item = try #require(generated.original.items[generated.original.order[0]]?.schematic)
        #expect(item.nodes.ids.allSatisfy { id in
            let point = item.nodes[id]!.location
            return point.x % 1_000_000 == 0 && point.y % 1_000_000 == 0
        })
        // An empty image Storage is optional; no image payload is required for a new library.
        #expect(Set(generated.container.streams.map(\.path)) == Set(source.streams.map(\.path).filter { $0 != "Storage" }))
    }
    @Test func pcbRequiredStreamsMatchNativeEmptyLibrary() async throws {
        let source = try native("pcblib/Empty.PcbLib")
        let generated = try await EditableLibraryArchive.newLibrary(kind: .pcb)
        let old = try PcbLibrary(data: source.data)
        let nativeItem = try #require(old.items.first?.storage)
        let newItem = try #require(generated.original.items[generated.original.order[0]]?.storage)
        func paths(_ file: CompoundFile, item: String) -> Set<String> {
            Set(file.streams.map { $0.path.hasPrefix(item + "/") ? "<item>/" + $0.path.dropFirst(item.count + 1) : $0.path })
        }
        let expected = paths(source, item: nativeItem), actual = paths(generated.container, item: newItem)
        #expect(expected.subtracting(["<item>/WideStrings", "<item>/UniqueIdPrimitiveInformation", "<item>/PrimitiveGuids"]).isSubset(of: actual))
        #expect(try libraryStream(generated.container, "FileHeader").count == 53)
        for family in ["Models", "ModelsNoEmbed", "Textures"] {
            #expect(try libraryStream(generated.container, "Library/\(family)/Header") == libraryLE(UInt32(0)))
            #expect(try libraryStream(generated.container, "Library/\(family)/Data").isEmpty)
        }
        #expect(try libraryStream(generated.container, "Library/EmbeddedFonts") == libraryLE(UInt32(0)))
        let parameters = try records(libraryStream(generated.container,newItem+"/Parameters"))[0]
        let nativeParameters = try records(libraryStream(source,nativeItem+"/Parameters"))[0]
        #expect(parameters.map { $0.split(separator:"=",maxSplits:1)[0] } == nativeParameters.map { $0.split(separator:"=",maxSplits:1)[0] })
        let versions = try records(libraryStream(generated.container,"FileVersionInfo/Data"))[0]
        let nativeVersions = try records(libraryStream(source,"FileVersionInfo/Data"))[0]
        #expect(versions.map { $0.split(separator:"=",maxSplits:1)[0] } == nativeVersions.map { $0.split(separator:"=",maxSplits:1)[0] })
    }
}
