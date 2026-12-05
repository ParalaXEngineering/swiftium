import Foundation
import AltiumContainer
import Testing
import SwiftiumTestSupport
import SwiftiumModel
@testable import AltiumFormats

private func libLE(_ value:Int,_ size:Int = 4) -> [UInt8] { (0..<size).map{UInt8(truncatingIfNeeded:value >> ($0*8))} }
private func libProp(_ text:String) -> [UInt8] { let bytes = Array(text.utf8)+[0]; return libLE(bytes.count)+bytes }
private func libName(_ text:String) -> [UInt8] { let bytes = Array(text.utf8); return libLE(bytes.count+1)+[UInt8(bytes.count)]+bytes }
private func pcbLibraryFixture() -> Data {
    let prefix = [UInt8(1)]+libLE(0,2)+libLE(65535,2)+libLE(65535,2)+libLE(65535,2)+libLE(-1)
    let track = [UInt8(4)]+libLE(33)+prefix+[10,20,30,40,50].flatMap{libLE($0)}
    let name = "A very long footprint name 123456789", storage = "A very long footprint name 1234"
    return Data(TestCFB([
        ("FileHeader",libLE(27)+[27]+Array("PCB 6.0 Binary Library File".utf8)),
        ("Library/Data",libProp("|KIND=Protel_Advanced_PCB_Library|LAYER1NAME=Top|LAYER1ID=1")+libLE(1)+libName(name)),
        ("SectionKeys",libLE(1)+libName(name)+libName(storage)),
        (storage+"/Data",libName(name)+track), (storage+"/Header",libLE(1)),
        (storage+"/Parameters",libProp("|PATTERN=\(name)|DESCRIPTION=fixture")),
        (storage+"/Mystery",[9,8,7])
    ]).bytes)
}
private func schLibraryFixture(partCount: String = "3", modeCount: String = "2") -> Data {
    let pin:[UInt8] = libLE(2)+[0]+libLE(1,2)+[0,0,0,0,0]+[0,1,4,0x18]+libLE(10,2)+libLE(-5,2)+libLE(2,2)+libLE(0)+[1,65,1,49,0,0,0]
    let symbol = libProp("|RECORD=1|LIBREFERENCE=Foo|PARTCOUNT=\(partCount)|DISPLAYMODECOUNT=\(modeCount)")
        + libLE(pin.count | 0x01000000)+pin
        + libProp("|RECORD=13|OWNERPARTID=2|LOCATION.X=0|LOCATION.Y=0|CORNER.X=1|CORNER.Y=1")
    return Data(TestCFB([
        ("FileHeader",libProp("|HEADER=Protel for Windows - Schematic Library Editor Binary File Version 5.0|COMPCOUNT=1|LIBREF0=Foo|FONTIDCOUNT=1|SIZE1=12|FONTNAME1=Arial")),
        ("Foo/Data",symbol),("Unknown",[1,2,3])
    ]).bytes)
}
@Test func libraryCompressionBoundsAndIntegrity() throws {
    // Independently generated zlib RFC1950 stream for ASCII "hello".
    let compressed = Data([0x78,0x9c,0xcb,0x48,0xcd,0xc9,0xc9,0x07,0x00,0x06,0x2c,0x02,0x15])
    #expect(try LibraryCompression.inflate(compressed) == Data("hello".utf8))
    #expect(throws:LibraryError.self) { try LibraryCompression.inflate(compressed,maximumBytes:4) }
    #expect(throws:LibraryError.self) { try LibraryCompression.inflate(Data(compressed.dropLast())) }
    var corrupted = compressed; corrupted[corrupted.count-1] ^= 1
    #expect(throws:LibraryError.self) { try LibraryCompression.inflate(corrupted) }
    #expect(throws:LibraryError.self) { try LibraryCompression.envelope(Data([0,1]),maximumBytes:0) }
    #expect(throws:LibraryError.self) { try LibraryCompression.inflate(compressed+Data([0])) }
    #expect(throws:LibraryError.self) { try LibraryCompression.envelope(Data([9,1])) }
    #expect(try LibraryCompression.envelope(Data([0,1,2])) == Data([1,2]))
    #expect(throws:LibraryError.self) { try IntegratedLibrary.internalPath(":\\SchLib\\..\\evil.schlib") }
    #expect(throws:LibraryError.self) { try IntegratedLibrary.internalPath("/tmp/evil") }
    #expect(try IntegratedLibrary.internalPath(":\\SchLib\\0.schlib") == "SchLib/0.schlib")
}
@Test func schematicPinSideStreamBoundsAggregateInflation() throws {
    let compressed:[UInt8] = [0x78,0x9c,0xcb,0x48,0xcd,0xc9,0xc9,0x07,0x00,0x06,0x2c,0x02,0x15]
    func entry(_ index:String) -> [UInt8] {
        let payload = [UInt8(0xD0),UInt8(index.utf8.count)]+Array(index.utf8)+libLE(compressed.count)+compressed
        return libLE(payload.count | 0x01000000)+payload
    }
    let bytes = Data(libProp("|HEADER=PinWideText")+entry("0")+entry("1"))
    #expect(try SchematicLibrary.pinSideStream(bytes,maximumTotalBytes:10).count == 2)
    #expect(throws:LibraryError.self) { try SchematicLibrary.pinSideStream(bytes,maximumTotalBytes:9) }
}
@Test func pcbLibraryUsesSharedDecoderAndOriginalOffsets() async throws {
    let data = pcbLibraryFixture(), library = try PcbLibrary(data:data)
    #expect(library.items.count == 1); #expect(library.preservingData() == data)
    let footprint = try await library.footprint(named:library.items[0].name)
    #expect(footprint.board.tracks.count == 1)
    let id = try #require(Array(footprint.board.tracks.ids).first), track = try #require(footprint.board.tracks[id])
    #expect(track.startX == 10); #expect(track.startY == 20); #expect(track.width == 50)
    let source = try #require(footprint.board.tracks.source(of:id)), stream = footprint.source.streams[Int(source.stream)]
    #expect(stream.path == "A very long footprint name 1234/Data")
    #expect(source.range.lowerBound == libName(library.items[0].name).count)
    #expect(stream.bytes[source.range.lowerBound] == 4)
    #expect(footprint.source.container.stream("A very long footprint name 1234/Mystery") != nil)
}
@Test func schematicLibraryPinsPartModesAndIdentity() throws {
    let data = schLibraryFixture(), library = try SchematicLibrary(data:data), symbol = try library.symbol(named:"Foo",part:2,displayMode:1)
    #expect(library.preservingData() == data); #expect(symbol.schematic.nodes.count == 3)
    #expect(symbol.fonts.first?.name == "Arial")
    let ids = Array(symbol.schematic.nodes.ids), pin = try #require(symbol.schematic.nodes[ids[1]])
    #expect(pin.location.x == -500000); #expect(pin.parent == ids[0]); #expect(pin.part == 1)
    if case let .pin(length,conglomerate,name,designator) = pin.content { #expect(length == 1000000); #expect(conglomerate == 24); #expect(name == "A"); #expect(designator == "1") } else { Issue.record("Pin not decoded") }
    let source = try #require(symbol.schematic.nodes.source(of:ids[0]))
    #expect(symbol.streams[Int(source.stream)].path == "Foo/Data"); #expect(source.range.lowerBound == 0)
    #expect(throws:LibraryError.self) { try library.symbol(named:"Foo",part:3) }
}
@Test func schematicLibraryRejectsMalformedPartAndModeCounts() throws {
    for value in [String(Int.min), "0", "invalid"] {
        let parts = try SchematicLibrary(data:schLibraryFixture(partCount:value))
        #expect(throws:LibraryError.self) { try parts.symbol(named:"Foo") }
        let modes = try SchematicLibrary(data:schLibraryFixture(modeCount:value))
        #expect(throws:LibraryError.self) { try modes.symbol(named:"Foo") }
    }
}
@Test func projectINIAndDeterministicResolution() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:directory) }
    try Data().write(to:directory.appendingPathComponent("Found.SchDoc"))
    try Data().write(to:directory.appendingPathComponent("Dup.PcbDoc")); try Data().write(to:directory.appendingPathComponent("dup.PcbDoc"))
    let bytes = Data([0xEF,0xBB,0xBF])+Data("[Design]\r\nVersion=1.0\r\n[Document2]\r\nDocumentPath=dup.PcbDoc\r\n[Document1]\r\nDocumentPath=found.schdoc\r\n[Document3]\r\nDocumentPath=missing.SchDoc\r\n[Document4]\r\nDocumentPath=\\\\server\\foo\r\n[Script]\r\nCommand=do nothing\r\nUnknown= \r\n".utf8)
    let project = try ProjectDocument(data:bytes), refs = project.resolveDocuments(relativeTo:directory)
    #expect(project.preservingData() == bytes); #expect(project.sections.last?.value("Unknown") == " ")
    #expect(refs.map(\.section) == ["Document1","Document2","Document3","Document4"])
    #expect(refs[0].status == .found); #expect(refs[2].status == .missing); #expect(refs[3].status == .unsupported)
    // Default macOS volumes fold case; two distinct names are only ambiguous on case-sensitive volumes.
    let physicalNames = try FileManager.default.contentsOfDirectory(atPath:directory.path)
    #expect(refs[1].status == (physicalNames.contains("Dup.PcbDoc") && physicalNames.contains("dup.PcbDoc") ? .ambiguous : .found))
}
@Test func libraryAndProjectCorpusExplicitCoverage() async throws {
    let files = Corpus.files(under: Corpus.root.resolvingSymlinksInPath())
    let selected = files.filter{["pcblib","schlib","intlib","prjpcb"].contains($0.pathExtension.lowercased())}.sorted{$0.path < $1.path}
    guard !selected.isEmpty else { try Test.cancel("Library corpus unavailable or empty") }
    // Reduced corpus (2026-10-28): project libraries only; standalone collections and IntLibs left the corpus.
    #expect(selected.filter{$0.pathExtension.lowercased() == "pcblib"}.count == 4)
    #expect(selected.filter{$0.pathExtension.lowercased() == "schlib"}.count == 4)
    #expect(selected.filter{$0.pathExtension.lowercased() == "intlib"}.count == 0)
    #expect(selected.filter{$0.pathExtension.lowercased() == "prjpcb"}.count == 18) // 17 boards' projects plus a real board.
    var footprints = 0, symbols = 0, invalid = 0, projects = 0, embedded = 0
    for url in selected {
        switch url.pathExtension.lowercased() {
        case "pcblib":
            let library = try PcbLibrary(contentsOf:url)
            for item in library.items where item.storage != nil { do { _ = try await library.footprint(named:item.name) } catch { throw LibraryError.malformed("\(url.path) \(item.name): \(error)") }; footprints += 1 }
        case "schlib":
            if url.lastPathComponent == "3Delight - Copy.SCHLIB" {
                #expect(throws:CFBError.self) { try SchematicLibrary(contentsOf:url) }; invalid += 1; continue
            }
            let library = try SchematicLibrary(contentsOf:url)
            for item in library.items where item.storage != nil { _ = try library.symbol(named:item.name); symbols += 1 }
        case "intlib":
            let library = try IntegratedLibrary(contentsOf:url)
            for path in library.embeddedPaths {
                let data = try library.embeddedData(at:path); embedded += 1
                if path.lowercased().hasSuffix(".pcblib") { let pcb = try PcbLibrary(data:data); for item in pcb.items where item.storage != nil { _ = try await pcb.footprint(named:item.name) } }
                if path.lowercased().hasSuffix(".schlib") { let sch = try SchematicLibrary(data:data); for item in sch.items where item.storage != nil { _ = try sch.symbol(named:item.name) } }
            }
        case "prjpcb": let project = try ProjectDocument(contentsOf:url); _ = project.resolveDocuments(relativeTo:url.deletingLastPathComponent()); projects += 1
        default: break
        }
    }
    print("Library corpus: \(footprints) footprints, \(symbols) symbols, \(invalid) explicit invalid SchLib, \(embedded) integrated streams, \(projects) projects")
    #expect(footprints == 376); #expect(symbols == 493); #expect(invalid == 0); #expect(projects == 18); #expect(embedded == 0)
}
@Test func integratedLibraryRawEnvelopeAndExplicitEmbeddedSelection() throws {
    let crossref = libLE(1)+libName("Foo")+libName(":\\SchLib\\0.schlib")+libLE(1)+libName("Fixture")+libName("C:\\unused\\source.SchLib")+libLE(0)
    let params = Array("Library Reference=Foo\0".utf8)
    let original = Data(TestCFB([
        ("Version.Txt",[0,2,0,0,0]),("LibCrossRef.Txt",[0]+crossref),
        ("Parameters   .bin",[0]+libLE(params.count)+params),
        ("SchLib/0.schlib",[0]+Array(schLibraryFixture())),("Future",[42])
    ]).bytes)
    let library = try IntegratedLibrary(data:original)
    #expect(library.components.count == 1); #expect(library.components[0].name == "Foo")
    #expect(library.parameters[0]["LIBRARY REFERENCE"] == "Foo")
    #expect(library.preservingData() == original)
    #expect(try library.schematicLibrary(at:":\\SchLib\\0.schlib").items[0].name == "Foo")
    #expect(throws:LibraryError.self) { try library.embeddedData(at:"SchLib/../secret") }
}
@Test func integratedLibraryExtractionNamesStreamsAndListsLibraries() throws {
    func component(_ name:String,_ symbol:String,_ source:String,_ models:[(String,String,String,String)]) -> [UInt8] {
        libName(name)+libName(symbol)+libLE(1)+libName("")+libName(source)+libLE(models.count)
            + models.flatMap { libName($0.0)+libName($0.1)+libLE(1)+libName($0.2)+libName($0.3) }
    }
    let crossref = libLE(2)
        + component("Foo",":\\SchLib\\0.schlib","C:\\src\\Parts.SchLib",[("FP","PCBLIB",":\\PCBLib\\0.pcblib","D:/lib/Footprints.PcbLib"),("M","SIM",":\\MDL\\0.mdl","C:\\m\\x.mdl")])
        + component("Bar",":\\SchLib\\1.schlib","\\\\server\\share\\parts.schlib",[("FP2","PCBLIB",":\\PCBLib\\1.pcblib","C:\\bad\\..")])
    let params = Array("Library Reference=Foo\0".utf8), model = Array(".MODEL M D(IS=1E-14)\r\n".utf8)
    let library = try IntegratedLibrary(data:Data(TestCFB([
        ("Version.Txt",[0,2,0,0,0]),("LibCrossRef.Txt",[0]+crossref),("Parameters   .bin",[0]+libLE(params.count)+params),
        ("SchLib/1.schlib",[0]+Array(schLibraryFixture())),("SchLib/0.schlib",[0]+Array(schLibraryFixture())),
        ("PCBLib/0.pcblib",[0]+Array(pcbLibraryFixture())),("PCBLib/1.pcblib",[0]+Array(pcbLibraryFixture())),
        ("MDL/0.mdl",[0]+model),("CKT/2.ckt",[0]+model),("Other/0.bin",[0,1])
    ]).bytes))
    let plan = try library.extraction(baseName:"Fix")
    // Source basenames on both separators; case-insensitive clash; unsafe `..` and no LibCrossRef source fall back to the stream name.
    #expect(plan.files.map(\.name) == ["Parts.SchLib","parts (2).schlib","Footprints.PcbLib","Fix_PCBLib_1.pcblib","x.mdl","Fix_CKT_2.ckt"])
    #expect(plan.files.map(\.stream) == ["SchLib/0.schlib","SchLib/1.schlib","PCBLib/0.pcblib","PCBLib/1.pcblib","MDL/0.mdl","CKT/2.ckt"])
    #expect(plan.files[0].data == schLibraryFixture() && plan.files[2].data == pcbLibraryFixture())
    #expect(plan.files[4].data == Data(model)) // raw 0x00 envelope, bytes verbatim
    #expect(plan.libPkgName == "Fix.LibPkg")
    #expect(plan.libPkg == "[Design]\nVersion=1.0\n\n[Document1]\nDocumentPath=Parts.SchLib\n\n[Document2]\nDocumentPath=parts (2).schlib\n\n[Document3]\nDocumentPath=Footprints.PcbLib\n\n[Document4]\nDocumentPath=Fix_PCBLib_1.pcblib\n")
    let package = try ProjectDocument(data:Data(plan.libPkg.utf8))
    #expect(package.sections.compactMap { $0.entries.first { $0.key == "DocumentPath" }?.value } == plan.files.prefix(4).map(\.name))
    #expect(try SchematicLibrary(data:plan.files[1].data).items.map(\.name) == ["Foo"])
    #expect(try !library.extraction(baseName:"A\nB").files.contains { $0.name.contains("\n") }) // control chars in fallback names
}
@Test func integratedLibraryCorpusExtractionMatchesCrossReference() async throws {
    let corpus = Corpus.libraries.resolvingSymlinksInPath()
    guard FileManager.default.fileExists(atPath:corpus.path) else { try Test.cancel("libraries corpus missing") }
    let files = (FileManager.default.enumerator(at:corpus,includingPropertiesForKeys:nil)?.compactMap { $0 as? URL } ?? [])
        .filter { $0.pathExtension.lowercased() == "intlib" }.sorted { $0.path < $1.path }
    #expect(!files.isEmpty)
    for url in files {
        let library = try IntegratedLibrary(contentsOf:url)
        let plan = try library.extraction(baseName:url.deletingPathExtension().lastPathComponent)
        var items:[String:Set<String>] = [:]
        for file in plan.files {
            let kind = file.stream.split(separator:"/")[0].lowercased()
            if kind == "schlib" { items[file.stream.lowercased()] = Set(try SchematicLibrary(data:file.data).items.map { $0.name.lowercased() }) }
            if kind == "pcblib" { items[file.stream.lowercased()] = Set(try PcbLibrary(data:file.data).items.map { $0.name.lowercased() }) }
        }
        for component in library.components {
            let symbol = try IntegratedLibrary.internalPath(component.symbolPath).lowercased()
            #expect(items[symbol]?.contains(component.name.lowercased()) == true, "\(url.lastPathComponent) \(component.name)")
            for model in component.models where model.type == "PCBLIB" {
                guard let path = model.path else { continue }
                #expect(items[try IntegratedLibrary.internalPath(path).lowercased()]?.contains(model.name.lowercased()) == true, "\(url.lastPathComponent) \(model.name)")
            }
        }
        print("IntLib \(url.lastPathComponent): \(library.components.count) components, files \(plan.files.map { "\($0.name)=\($0.stream)" })")
    }
}

@Test func projectVariantNotFittedUsesUniqueIdentityAndRejectsMissingContext() throws {
    let input = """
    [Design]
    Version=1.0
    [ProjectVariant1]
    Description=Build
    VariationCount=3
    Variation1=Designator=R1|UniqueId=\\ABCDEFGH|Kind=1
    Variation2=Designator=R2|UniqueId=\\IJKLMNOP|Kind=0
    Variation3=Designator=R3|UniqueId=\\QRSTUVWX|Kind=2
    """
    let project = try ProjectDocument(data:Data(input.utf8)), variant = try project.variant(named:"build")
    #expect(variant.name == "Build" && variant.notFittedUniqueIDs == ["ABCDEFGH"])
    #expect(variant.alternatePaths == ["\\QRSTUVWX"] && variant.issues.isEmpty)
    #expect(project.preservingData() == Data(input.utf8))
    #expect(throws:LibraryError.self) { try project.variant(named:"Missing") }
    for invalid in [input.replacingOccurrences(of:"VariationCount=3",with:"VariationCount=4"),
                    input.replacingOccurrences(of:"UniqueId=\\ABCDEFGH",with:"UniqueId="),
                    input.replacingOccurrences(of:"Kind=1",with:"Kind=garbage")] {
        #expect(throws:LibraryError.self) { try ProjectDocument(data:Data(invalid.utf8)).variant(named:"Build") }
    }
}
