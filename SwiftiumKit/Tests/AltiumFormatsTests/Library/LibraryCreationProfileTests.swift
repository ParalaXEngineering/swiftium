import AltiumContainer
import Foundation
import SwiftiumTestSupport
import Testing
@testable import AltiumFormats

@Suite struct LibraryCreationProfileTests {
    private func tokens(_ data: Data) throws -> [(String,String)] {
        var cursor = LibraryCursor(data)
        let block = try cursor.propblock()
        return try #require(String(data:block.payload,encoding:.windowsCP1252)).split(separator:"|").compactMap {
            let pair = $0.trimmingCharacters(in:CharacterSet(charactersIn:"\r\0")).split(separator:"=",maxSplits:1,omittingEmptySubsequences:false)
            return pair.count == 2 ? (String(pair[0]),String(pair[1])) : nil
        }
    }
    @Test func pcbStackAndLegacyLayerSchemaMatchNativeCorpus() throws {
        // The generated profile mirrors this one observed library; no kept PcbLib carries the same stack values.
        let file = try Corpus.removed("issus_AltiumSharp/TestData/PCB - LEADLESS - BGA - STM WLCSP-56 B0H4.PcbLib")
        let native = try CompoundFile(data:Data(contentsOf:file))
        let source = try tokens(libraryStream(native,"Library/Data")), generated = try tokens(libraryCreationPcbSettings())
        let structural: (String) -> Bool = { key in
            key.hasPrefix("V9_STACK_LAYER") || key.hasPrefix("V9_CACHE_LAYER") || key.hasPrefix("LAYER") && !key.hasPrefix("LAYERSET")
                || key.hasPrefix("LAYERV7_") || key == "RECORD"
        }
        let expected = source.filter { structural($0.0) }, actual = generated.filter { structural($0.0) }
        #expect(actual.map(\.0) == expected.map(\.0))
        // Identities and usage flags belong to the new library, never to the observed design.
        let fixed = actual.filter { !($0.0.hasSuffix("ID") && !$0.0.hasSuffix("LAYERID")) && !$0.0.hasSuffix("USEDBYPRIMS") && !$0.0.hasSuffix("MECHENABLED") && !$0.0.hasSuffix("_MECHKIND") }
        for (key,value) in fixed { #expect(source.contains { $0.0 == key && $0.1 == value }) }
        #expect(actual.filter { $0.0 == "RECORD" && $0.1 == "Board" }.count == 25)
        let other = try tokens(libraryCreationPcbSettings())
        let identities = generated.filter { $0.0.hasSuffix("_ID") }.map(\.1)
        #expect(Set(identities).isDisjoint(with:other.filter { $0.0.hasSuffix("_ID") }.map(\.1)))
        for i in 0..<9 {
            #expect(generated.first { $0.0 == "V9_STACK_LAYER\(i)_ID" }?.1 == generated.first { $0.0 == "V9_CACHE_LAYER\(i+12)_ID" }?.1)
        }
    }
}
