import AltiumContainer
import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumSession

@Suite struct LibraryCompilationTests {
    /// A folder with `Parts.SchLib`, `Pads.PcbLib`, `More.PcbLib` and `Lib.LibPkg` listing the SchLib and the first PcbLib.
    func package() throws -> (folder: URL, libPkg: URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try LibraryFixture.schematic().write(to: folder.appending(path: "Parts.SchLib"))
        try LibraryFixture.pcb().write(to: folder.appending(path: "Pads.PcbLib"))
        try LibraryFixture.pcb().write(to: folder.appending(path: "More.PcbLib"))
        try Data("Notes".utf8).write(to: folder.appending(path: "Readme.txt"))
        let libPkg = folder.appending(path: "Lib.LibPkg")
        try Data("[Design]\nVersion=1.0\n\n[Document1]\nDocumentPath=Parts.SchLib\n\n[Document2]\nDocumentPath=Pads.PcbLib\n".utf8).write(to: libPkg)
        return (folder, libPkg)
    }

    @Test func libPkgOpensAsProjectChangesMembershipAndCompilesIntoProjectOutputs() async throws {
        let (folder, libPkg) = try package()
        defer { try? FileManager.default.removeItem(at: folder) }
        var project = try await ProjectSession.open(libPkg, store: DocumentStore())
        #expect(project.references.map(\.kind) == ["schlib", "pcblib"] && project.references.allSatisfy { $0.status == .found })
        // Membership: a PcbLib joins, a text file is refused, then the PcbLib leaves; each change writes the LibPkg.
        var document = try await ProjectFile.add(folder.appending(path: "More.PcbLib"), to: libPkg, document: project.document)
        #expect(try String(contentsOf: libPkg, encoding: .utf8).contains("DocumentPath=More.PcbLib"))
        await #expect(throws: LibraryError.self) { try await ProjectFile.add(folder.appending(path: "Readme.txt"), to: libPkg, document: document) }
        project = try await ProjectSession.open(libPkg, document: document, store: project.store)
        #expect(project.references.map(\.kind) == ["schlib", "pcblib", "pcblib"])
        let section = try #require(project.references.last?.section)
        document = try await ProjectFile.remove(section: section, from: libPkg, document: document)
        #expect(try !String(contentsOf: libPkg, encoding: .utf8).contains("More.PcbLib"))
        project = try await ProjectSession.open(libPkg, document: document, store: project.store)
        #expect(try await project.reopened().references.count == 2)

        let output = try await project.compileIntegratedLibrary()
        #expect(output.intLib.path.hasSuffix("/Project Outputs for Lib/Lib.IntLib") && output.intLib == LibraryCompilation.defaultOutput(of: libPkg))
        let built = try IntegratedLibrary(contentsOf: output.intLib)
        #expect(built.components.count == output.components && output.components >= 1 && output.libraries == built.embeddedPaths)
        // A second compile replaces the previous build in place (no stage files left).
        let again = try await project.compileIntegratedLibrary()
        #expect(again.components == output.components)
        #expect(try FileManager.default.contentsOfDirectory(atPath: output.intLib.deletingLastPathComponent().path) == ["Lib.IntLib"])
    }

    /// intlib-catalog U2: the compile reports reading, one step per component, writing and verifying, then 1 once published.
    @Test func compileReportsIncreasingStepsEndingAtOne() async throws {
        let (folder, libPkg) = try package()
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = try await ProjectSession.open(libPkg, store: DocumentStore())
        let (stream, continuation) = AsyncStream.makeStream(of: (Double, String).self)
        let output = try await project.compileIntegratedLibrary { continuation.yield(($0, $1)) }
        continuation.finish()
        var steps: [(fraction: Double, step: String)] = []
        for await step in stream { steps.append(step) }
        #expect(steps.count == output.components + 4)
        #expect(steps.first?.step == "Reading Parts.SchLib and Pads.PcbLib")
        #expect(steps.dropFirst().prefix(output.components).enumerated().allSatisfy { $1.step.hasPrefix("Component \($0 + 1) of \(output.components): ") })
        #expect(steps.suffix(3).map(\.step) == ["Writing LibCrossRef, Parameters and libraries", "Verifying: reopening the new IntLib", "Compiled \(output.components) components"])
        #expect(zip(steps, steps.dropFirst()).allSatisfy { $0.fraction < $1.fraction } && steps.last?.fraction == 1)
    }

    /// `Lib.IntLib` in a new folder: the U3 compile of the fixture SchLib and PcbLib plus carried MDL/CKT streams; `parameters`
    /// rewrites the inflated `Parameters   .bin` records, stored uncompressed (an empty one makes a recompile fail).
    func intLib(parameters: ((Data) throws -> Data)? = nil) throws -> (folder: URL, url: URL, data: Data) {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let output = try IntegratedLibraryCompiler.compile(schematicLibraries: [.init(data: LibraryFixture.schematic(), path: "C:\\src\\Parts.SchLib")],
                                                           pcbLibraries: [.init(data: LibraryFixture.pcb(), path: "C:\\src\\Pads.PcbLib")])
        var streams: [String: Data] = [:]
        for stream in output.library.container.streams { streams[stream.path] = Data(output.library.container.bytes(of: stream)) }
        streams["MDL/0.mdl"] = Data([0]) + Data(".MODEL Q NPN(IS=1E-14)\r\n".utf8)
        streams["CKT/3.ckt"] = Data([0]) + Data(".SUBCKT X 1 2\r\n.ENDS\r\n".utf8)
        if let parameters, let records = streams["Parameters   .bin"] { streams["Parameters   .bin"] = Data([0]) + (try parameters(LibraryCompression.envelope(records))) }
        let url = folder.appending(path: "Lib.IntLib"), data = try CompoundFile.creating(streams: streams)
        try data.write(to: url)
        return (folder, url, data)
    }
    func raw(_ library: IntegratedLibrary, _ path: String) -> Data? { library.container.stream(path).map { Data(library.container.bytes(of: $0)) } }
    /// The embedded library `stream` of `url` open in `store` through its cache file, and that file.
    func embedded(_ url: URL, _ stream: String, _ store: DocumentStore) async throws -> (session: LibraryEditingSession, file: URL) {
        let file = try await EmbeddedLibrary.materialize(url, stream: stream, store: store)
        #expect(EmbeddedLibrary.container(of: file) == .init(intLib: URL(filePath: DocumentStore.locator(url.path)), stream: stream))
        return (try await store.library(at: file, for: DocumentStore.Owner.make()), file)
    }
    /// The first pin of the SchLib session's first item moved right.
    func movePin(_ session: LibraryEditingSession) async throws {
        let current = await session.current, id = current.document.order[0]
        let sheet = try #require(try await session.loadedItem(id).schematic)
        let pin = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .pin })
        _ = try await session.apply([.move(id, [.node(pin)], dx: 100_000, dy: 0)], base: current.token)
    }
    func cleanUp(_ folder: URL, _ intLib: URL) {
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.removeItem(at: EmbeddedLibrary.file(for: intLib, stream: "x").deletingLastPathComponent().deletingLastPathComponent())
    }

    @Test func embeddedSchLibEditSavesIntoItsIntLibKeepingEverythingElse() async throws {
        let (folder, url, data) = try intLib()
        defer { cleanUp(folder, url) }
        let original = try IntegratedLibrary(data: data), store = DocumentStore()
        let (session, file) = try await embedded(url, "SchLib/0.schlib", store)
        let materialized = try Data(contentsOf: file)
        #expect(file.lastPathComponent == "Lib.SchLib" && materialized == LibraryFixture.schematic())
        // Undo to clean, redo, save: the IntLib is the file written.
        try await movePin(session)
        #expect(await session.state().dirty)
        _ = try await session.undo(); #expect(!(await session.state().dirty))
        _ = try await session.redo(); #expect(await session.state().dirty)
        try await session.save()
        #expect(!(await session.state().dirty))
        let saved = try IntegratedLibrary(contentsOf: url), edited = try saved.embeddedData(at: "SchLib/0.schlib"), cached = try Data(contentsOf: file)
        #expect(edited != LibraryFixture.schematic() && edited == cached)
        #expect(try saved.embeddedData(at: "PCBLib/0.pcblib") == original.embeddedData(at: "PCBLib/0.pcblib"))
        for path in ["MDL/0.mdl", "CKT/3.ckt", "Version.Txt"] { #expect(raw(saved, path) == raw(original, path), "\(path)") }
        #expect(saved.components.map { [$0.name, $0.symbolPath, $0.sourcePath, $0.description] } == original.components.map { [$0.name, $0.symbolPath, $0.sourcePath, $0.description] })
        #expect(saved.components.map { $0.models.map { [$0.name, $0.type, $0.path, $0.sourcePath] } } == original.components.map { $0.models.map { [$0.name, $0.type, $0.path, $0.sourcePath] } })
        #expect(saved.parameters == original.parameters && saved.embeddedPaths == original.embeddedPaths)
        // Changed on disk since the save (another program wrote it): refused, the file left as that program wrote it.
        try data.write(to: url)
        try await movePin(session)
        await #expect(throws: CommandError.self) { try await session.preflightSave() }
        await #expect(throws: CommandError.self) { try await session.save() }
        let dirty = await session.state().dirty
        #expect(try Data(contentsOf: url) == data && dirty)
    }

    @Test func twoEmbeddedLibrariesOfOneIntLibSavedInTurnKeepBothChanges() async throws {
        let (folder, url, data) = try intLib()
        defer { cleanUp(folder, url) }
        let original = try IntegratedLibrary(data: data), store = DocumentStore()
        let (symbols, _) = try await embedded(url, "SchLib/0.schlib", store)
        let (footprints, _) = try await embedded(url, "PCBLib/0.pcblib", store)
        try await movePin(symbols)
        let current = await footprints.current
        _ = try await footprints.apply([.insertObject(current.document.order[0], .via(Via.altiumDefault(x: 100_000, y: 200_000)))], base: current.token)
        try await symbols.save()
        try await footprints.save()
        let saved = try IntegratedLibrary(contentsOf: url)
        #expect(try saved.embeddedData(at: "SchLib/0.schlib") != original.embeddedData(at: "SchLib/0.schlib"))
        #expect(try saved.embeddedData(at: "PCBLib/0.pcblib") != original.embeddedData(at: "PCBLib/0.pcblib"))
        #expect(try PcbLibrary(data: saved.embeddedData(at: "PCBLib/0.pcblib")).items.count == PcbLibrary(data: original.embeddedData(at: "PCBLib/0.pcblib")).items.count)
        // One controller per IntLib stream: a second open shares the session; materializing again keeps its state.
        let (again, _) = try await embedded(url, "SchLib/0.schlib", store)
        #expect(again === symbols)
    }

    @Test func failedRecompileLeavesTheIntLibByteIdentical() async throws {
        // No parameter records: the recompile cannot carry the original's records and throws before writing.
        let (folder, url, data) = try intLib { _ in Data() }
        defer { cleanUp(folder, url) }
        let (session, _) = try await embedded(url, "SchLib/0.schlib", DocumentStore())
        try await movePin(session)
        await #expect(throws: (any Error).self) { try await session.save() }
        let dirty = await session.state().dirty
        #expect(try Data(contentsOf: url) == data && dirty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["Lib.IntLib"])
    }

    @Test func intLibTheCompilerCannotReproduceRefusesAnInPlaceSave() async throws {
        // The first parameter record holds a key the compiler does not write: an in-place save would drop it, so it is refused.
        let (folder, url, data) = try intLib { records in
            let length = Int(records[0]) | Int(records[1]) << 8 | Int(records[2]) << 16 | Int(records[3]) << 24
            let first = Data("Extra=1|".utf8) + records[4..<(4 + length)], count = UInt32(first.count)
            return Data([0, 8, 16, 24].map { UInt8(truncatingIfNeeded: count >> $0) }) + first + records[(4 + length)...]
        }
        defer { cleanUp(folder, url) }
        let (session, _) = try await embedded(url, "SchLib/0.schlib", DocumentStore())
        try await movePin(session)
        await #expect(throws: CommandError.self) { try await session.save() }
        let dirty = await session.state().dirty
        #expect(try Data(contentsOf: url) == data && dirty)
    }

    @Test func embeddedEditAddingACompileProblemIsRefused() async throws {
        // A footprint model that no embedded PcbLib holds: the recompile would drop its model link, so the save is refused.
        let (folder, url, data) = try intLib()
        defer { cleanUp(folder, url) }
        let (session, _) = try await embedded(url, "SchLib/0.schlib", DocumentStore())
        let current = await session.current
        _ = try await session.apply([.component(current.document.order[0], .footprint(slot: nil, .init(name: "Missing")))], base: current.token)
        await #expect(throws: CommandError.self) { try await session.save() }
        let dirty = await session.state().dirty
        #expect(try Data(contentsOf: url) == data && dirty)
    }

    @Test func embeddedLibraryRefusesAnIntLibChangedElsewhereAndSavesAsAStandaloneLibrary() async throws {
        let (folder, url, data) = try intLib()
        defer { cleanUp(folder, url) }
        let (session, _) = try await embedded(url, "SchLib/0.schlib", DocumentStore())
        try await movePin(session)
        // Another program rewrote the IntLib, this library's stream unchanged: still refused (the IntLib's fingerprint).
        let library = try IntegratedLibrary(data: data)
        var streams: [String: Data] = [:]
        for stream in library.container.streams { streams[stream.path] = raw(library, stream.path) }
        streams["CKT/3.ckt"] = Data([0]) + Data(".SUBCKT Y 1 2\r\n.ENDS\r\n".utf8)
        let changed = try CompoundFile.creating(streams: streams)
        try changed.write(to: url)
        await #expect(throws: CommandError.self) { try await session.preflightSave() }
        await #expect(throws: CommandError.self) { try await session.save() }
        #expect(try Data(contentsOf: url) == changed)
        // Save As: a standalone SchLib with the edit; the IntLib untouched, the tab still dirty on its IntLib.
        let copy = folder.appending(path: "Copy.SchLib")
        try await session.save(to: copy)
        let saved = try Data(contentsOf: copy)
        #expect(saved != LibraryFixture.schematic())
        #expect(try SchematicLibrary(data: saved).symbol(named: "Symbol", preservingRoot: true).schematic.drawingOrder.count > 0)
        #expect(try Data(contentsOf: url) == changed)
        #expect(await session.state().dirty)
    }

    @Test func sampleIntLibEmbeddedFootprintEditRecompilesInPlace() async throws {
        let sample = Corpus.libraries.appending(path: "ParalaX/Footprints/Opto/Altium_WL-OCPT (rev25a).IntLib").resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: sample.path) else { try Test.cancel("libraries IntLib missing") }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), url = folder.appending(path: "Sample.IntLib")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: sample, to: url)
        defer { cleanUp(folder, url) }
        let original = try IntegratedLibrary(contentsOf: url)
        let stream = try #require(original.embeddedPaths.first { $0.lowercased().hasPrefix("pcblib/") })
        let (session, _) = try await embedded(url, stream, DocumentStore())
        let current = await session.current
        _ = try await session.apply([.insertObject(current.document.order[0], .via(Via.altiumDefault(x: 100_000, y: 200_000)))], base: current.token)
        try await session.save()
        let saved = try IntegratedLibrary(contentsOf: url)
        #expect(saved.embeddedPaths == original.embeddedPaths && saved.parameters == original.parameters)
        #expect(saved.components.map { [$0.name, $0.sourcePath] } == original.components.map { [$0.name, $0.sourcePath] })
        for path in original.embeddedPaths where path != stream {
            if path.lowercased().hasPrefix("schlib/") || path.lowercased().hasPrefix("pcblib/") { #expect(try saved.embeddedData(at: path) == original.embeddedData(at: path), "\(path)") }
            else { #expect(raw(saved, path) == raw(original, path), "\(path)") }
        }
        #expect(try saved.embeddedData(at: stream) != original.embeddedData(at: stream))
    }

    @Test func compileRefusesAnotherProjectKindUnsavedMembersAndMissingMembers() async throws {
        let (folder, libPkg) = try package()
        defer { try? FileManager.default.removeItem(at: folder) }
        let outputs = folder.appending(path: "Project Outputs for Lib")
        // A lone library is not a LibPkg.
        let lone = try await ProjectSession.open(document: folder.appending(path: "Pads.PcbLib"))
        await #expect(throws: CommandError.self) { try await lone.compileIntegratedLibrary() }
        // An open member with unsaved edits: refused, nothing written.
        let project = try await ProjectSession.open(libPkg, store: DocumentStore())
        let pads = try #require(project.references.first { $0.kind == "pcblib" }?.candidates.first)
        let editor = try await project.library(at: pads), current = await editor.current
        _ = try await editor.apply([.insertObject(current.document.order[0], .via(Via.altiumDefault(x: 100_000, y: 200_000)))], base: current.token)
        await #expect(throws: CommandError.self) { try await project.compileIntegratedLibrary() }
        #expect(!FileManager.default.fileExists(atPath: outputs.path))
        try await editor.save()
        #expect(try await project.compileIntegratedLibrary().components >= 1)
        // A missing member: the compile fails before any folder or file is written.
        try FileManager.default.removeItem(at: outputs)
        try FileManager.default.removeItem(at: folder.appending(path: "Parts.SchLib"))
        await #expect(throws: (any Error).self) { try await LibraryCompilation.compile(libPkg, replacing: true) }
        #expect(!FileManager.default.fileExists(atPath: outputs.path))
    }
}
