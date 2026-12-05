import AltiumFormats
import CoreGraphics
import Foundation
import ImageIO
@testable import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Synchronization
import Testing

/// Two sheets on one power net (A: R1, B: R2, global scope); `extra` records go on sheet A.
private func writeProject(power: String = "VCC", extra: String = "") throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for (name, designator) in [("A", "R1"), ("B", "R2")] {
        try binarySchematic(sheetText(name, designator, power: power, extra: name == "A" ? extra : "")).write(to: folder.appending(path: "\(name).SchDoc"))
    }
    try Data("[Design]\nHierarchyMode=3\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.SchDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    return folder
}

private func sheetText(_ name: String, _ designator: String, power: String, extra: String = "") -> String {
    "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=3\n|RECORD=31\n|RECORD=1|UNIQUEID=\(name)AAAAAAA\n"
        + "|RECORD=34|OWNERINDEX=1|TEXT=\(designator)\n|RECORD=2|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=1\n"
        + "|RECORD=17|TEXT=\(power)|LOCATION.X=10|LOCATION.Y=0\n" + extra
}

/// Holds a transaction's preparation until the test opens the gate.
private struct PausedSheet: Command {
    let gate: Gate
    func apply(to document: SchematicDocument) -> SchematicDocument { gate.started.signal(); gate.open.wait(); return touched(document) }
}

/// Eviction decides atomically: a session with a transaction in flight, or asked for while the eviction reads what the
/// compile keeps, stays (the same session); a retired session refuses edits from anyone still holding it.
@Test(.blocksAThread) func evictionKeepsSessionsInUseAndRetiredOnesRefuseEdits() async throws {
    let folder = try writeProject()
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = try await ProjectSession.open(folder)
    let a = try #require(project.sheets.first).path, b = try #require(project.sheets.last).path
    _ = try await project.compiled()

    // A transaction being prepared on B while memory pressure evicts everything: B stays and the edit lands.
    let session = try await project.schematic(at: b), gate = Gate()
    let edit = Task { try await session.apply(Transaction("touch", base: await session.current.token, commands: [PausedSheet(gate: gate)])) }
    await gate.waitUntilPaused()
    await project.evict(keeping: [a])
    var open = await project.isOpen(b)
    #expect(open)
    gate.open.signal()
    _ = try await edit.value
    await project.evict(keeping: [a])
    let same = try await project.schematic(at: b)
    #expect(same === session) // edited: never evicted

    // A asked for while the eviction reads its connectivity: kept, the same session.
    let held = try await project.schematic(at: a)
    await project.onCheckpoint { point in if point.hasPrefix("evict ") { _ = try? await project.schematic(at: String(point.dropFirst(6))) } }
    await project.evict(keeping: [b])
    let again = try await project.schematic(at: a)
    #expect(again === held)
    // Nobody asks now: A goes; whoever still holds it cannot edit it any more.
    await project.onCheckpoint { _ in }
    await project.evict(keeping: [b])
    open = await project.isOpen(a)
    let retired = await held.isRetired
    #expect(!open && retired)
    await #expect(throws: CommandError.self) {
        try await held.apply(Transaction("touch", base: await held.current.token, commands: [PausedSheet(gate: Gate())]))
    }
}

/// A document read again from its unchanged file keeps its document ID, so the cached compile still names its objects:
/// probe, highlight and cross-select work on the reopened scene. A file changed while evicted is a new incarnation: new
/// IDs, a published version, a recompile with the new content.
@Test func aReopenedDocumentKeepsItsObjectIdentitiesUnlessItsFileChanged() async throws {
    let folder = try writeProject()
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = try await ProjectSession.open(folder)
    let a = try #require(project.sheets.first).path
    let originalSnapshot = try await project.snapshot()
    let compiled = originalSnapshot.compiled
    let before = try await project.sheetScene(at: a, variant: nil)
    await project.evict(keeping: [])
    let reopened = try await project.sheetScene(at: a, variant: nil)
    let cached = try await project.compiled()
    #expect(reopened.schematic.document == before.schematic.document && cached.timing.cachedSheets == 2)
    let sheet = reopened.schematic
    let part = try #require(sheet.nodes.ids.first { sheet.nodes[$0]?.record == .component })
    let pin = try #require(sheet.nodes.ids.first { sheet.nodes[$0]?.record == .pin })
    let shown = Set(reopened.scene.objects.compactMap(\.identity.schematic))
    #expect(cached.netKey(at: pin, sheet: "A.SchDoc") == "VCC\u{1F}|A.SchDoc|\(pin.document.rawValue).\(pin.slot)")          // probe
    let highlighted = cached.objects(ofNet: "VCC", onSheet: "A.SchDoc")
    #expect(!highlighted.isEmpty && highlighted.isSubset(of: shown))                              // highlight
    #expect(cached.pcbComponent(ofPart: part, sheet: "A.SchDoc")?.designator == "R1")             // cross-select
    #expect(cached.probe(object: pin, sheet: "A.SchDoc")?.net == compiled.probe(net: "VCC")?.net)

    // Changed on disk while evicted: a new incarnation, published, recompiled.
    await project.evict(keeping: [])
    try binarySchematic(sheetText("A", "R1", power: "VDDX")).write(to: URL(filePath: a))
    var publications = await project.publications().makeAsyncIterator()
    let changed = try await project.sheetScene(at: a, variant: nil)
    #expect(changed.schematic.document != before.schematic.document && changed.key != before.key)
    guard case let .version(path, _)? = await publications.next() else { Issue.record("no version"); return }
    #expect(path == a)
    let newSnapshot = try await project.snapshot()
    #expect(newSnapshot.compiled.net(ofPin: "R1.1")?.name == "VDDX")
    // A subscriber may already have compiled this version; identity proves invalidation regardless of cache timing.
    #expect(newSnapshot.id != originalSnapshot.id)
}

/// A hierarchical variant's context comes from the compiled project's instances: drawing a child sheet after eviction
/// opens that sheet only.
@Test func aHierarchicalVariantSceneOpensOnlyItsSheet() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let header = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n|RECORD=31\n"
    try Data((header + "|RECORD=15|UNIQUEID=SSSSSSS1\n|RECORD=32|OWNERINDEX=1|TEXT=S1\n|RECORD=33|OWNERINDEX=1|TEXT=Ch.SchDoc\n").utf8)
        .write(to: folder.appending(path: "Top.SchDoc"))
    try Data((header + "|RECORD=1|UNIQUEID=RRRRRRRR\n|RECORD=34|OWNERINDEX=1|TEXT=R1\n").utf8).write(to: folder.appending(path: "Ch.SchDoc"))
    try Data(("[Design]\nHierarchyMode=2\n[Document1]\nDocumentPath=Top.SchDoc\n[Document2]\nDocumentPath=Ch.SchDoc\n"
              + "[ProjectVariant1]\nDescription=V\nVariationCount=1\nVariation1=Designator=R1|UniqueId=\\SSSSSSS1\\RRRRRRRR|Kind=1\n").utf8)
        .write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"))
    let top = try #require(project.sheets.first).path, child = try #require(project.sheets.last).path
    _ = try await project.compiled(variant: "V")
    await project.evict(keeping: [])
    #expect(try await project.schematicContext(variant: "V", sheet: child).variant?.notFittedUniqueIDs == ["RRRRRRRR"])
    _ = try await project.sheetScene(at: child, variant: "V")
    let open = (await project.isOpen(top), await project.isOpen(child))
    #expect(open == (false, true))
}

/// A picker whose session was evicted while it was being built is never installed: it is built again for the session open
/// when it finishes.
@Test func aPickerOfAnEvictedSessionIsBuiltAgain() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try Data("|RECORD=Board|KIND=Protel_Advanced_PCB|\n|RECORD=Track|LAYER=TOP|X1=0mil|Y1=0mil|X2=100mil|Y2=0mil|WIDTH=10mil|\n".utf8)
        .write(to: folder.appending(path: "B.PcbDoc"))
    try Data("[Design]\n[Document1]\nDocumentPath=B.PcbDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder)
    let board = folder.appending(path: "B.PcbDoc").path
    let builds = Mutex(0)
    await project.onCheckpoint { point in
        guard point.hasPrefix("picker ") else { return }
        if builds.withLock({ $0 += 1; return $0 }) == 1 { await project.evict(keeping: []) }
    }
    _ = try await project.pcbPicker(at: board)
    let open = await project.isOpen(board)
    #expect(builds.withLock { $0 } == 2 && open)
    _ = try await project.pcbPicker(at: board) // cached for the open session
    #expect(builds.withLock { $0 } == 2)
}

private func png(side: Int) throws -> Data {
    let context = try #require(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1); context.fill(CGRect(x: 0, y: 0, width: side, height: side))
    let data = NSMutableData(), destination = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
    #expect(CGImageDestinationFinalize(destination))
    return data as Data
}

/// Two sheet scenes drawing the same linked image hold one decode, counted once in the scene budget; concurrent decodes
/// of one image share a single result.
@Test func sharedImagesAreDecodedOnceAndCountedOnce() async throws {
    let image = "|RECORD=30|LOCATION.X=100|LOCATION.Y=100|CORNER.X=300|CORNER.Y=300|FILENAME=Logo.png\n"
    let folder = try writeProject(extra: image)
    defer { try? FileManager.default.removeItem(at: folder) }
    let picture = try png(side: 97)
    try picture.write(to: folder.appending(path: "Logo.png"))
    try binarySchematic(sheetText("B", "R2", power: "VCC", extra: image)).write(to: folder.appending(path: "B.SchDoc"))
    let project = try await ProjectSession.open(folder)
    let a = try await project.sheetScene(at: try #require(project.sheets.first).path, variant: nil).scene
    let b = try await project.sheetScene(at: try #require(project.sheets.last).path, variant: nil).scene
    #expect(a.images.count == 1 && a.images.keys == b.images.keys)
    let bytes = await project.sceneBytes
    #expect(bytes == a.estimatedBytes + b.estimatedBytes + 97 * 97 * 4)

    // Concurrent requests for fresh images, many rounds: each image is decoded into one object, never twice.
    for side in 40..<56 {
        let decoded = Mutex<[SceneImagePixels]>([]), fresh = try png(side: side)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<16 { group.addTask { if let p = try? SceneImagePixels.shared(encoded: fresh, byteBudget: 1 << 20) { decoded.withLock { $0.append(p) } } } }
        }
        #expect(decoded.withLock { $0.count == 16 && Set($0.map(ObjectIdentifier.init)).count == 1 })
    }
}


/// The identity follows the bytes, not the file's size and date: an equal-length rewrite with its old date restored is a
/// new incarnation; the same bytes written again (a newer date) are the same one.
@Test func documentIdentityFollowsTheBytesRead() async throws {
    let folder = try writeProject()
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = try await ProjectSession.open(folder)
    let a = try #require(project.sheets.first).path
    let first = try await project.schematic(at: a).current.document.schematic.document
    _ = try await project.compiled()
    let date = try #require(try FileManager.default.attributesOfItem(atPath: a)[.modificationDate] as? Date)
    // The same bytes again, a newer date: the same identity.
    await project.evict(keeping: [])
    try binarySchematic(sheetText("A", "R1", power: "VCC")).write(to: URL(filePath: a))
    #expect(try await project.schematic(at: a).current.document.schematic.document == first)
    // Other bytes of the same length, the old date put back: a new identity, compiled anew.
    await project.evict(keeping: [])
    try binarySchematic(sheetText("A", "R1", power: "VDD")).write(to: URL(filePath: a))
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: a)
    let second = try await project.schematic(at: a).current.document.schematic.document
    #expect(second != first)
    #expect(try await project.compiled().net(ofPin: "R1.1")?.name == "VDD")
}

/// A compile or sheet scene whose captured input is replaced before it returns (the evicted sheet's file changed and was
/// opened again meanwhile) is never returned or kept as current: the answer is built again from the new incarnation.
@Test func replacedSnapshotsAreBuiltAgain() async throws {
    let folder = try writeProject()
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = try await ProjectSession.open(folder)
    let a = try #require(project.sheets.first).path
    _ = try await project.compiled()
    await project.evict(keeping: [])
    let once = Mutex(false)
    @Sendable func replace(_ power: String) async {
        try? binarySchematic(sheetText("A", "R1", power: power)).write(to: URL(filePath: a))
        _ = try? await project.schematic(at: a)
    }
    // The compile captured A's kept connectivity (VCC); A changes on disk and is opened again before it returns.
    await project.onCheckpoint { point in if point == "compile", !once.withLock({ defer { $0 = true }; return $0 }) { await replace("VDDX") } }
    #expect(try await project.compiled().net(ofPin: "R1.1")?.name == "VDDX")
    let again = try await project.compiled()
    #expect(again.net(ofPin: "R1.1")?.name == "VDDX" && again.timing.cachedSheets == 2)

    // A scene built from A's open session; A is evicted, changed and opened again before the scene returns.
    once.withLock { $0 = false }
    await project.onCheckpoint { point in
        if point == "scene \(a)", !once.withLock({ defer { $0 = true }; return $0 }) { await project.evict(keeping: []); await replace("VEEX") }
    }
    let scene = try await project.sheetScene(at: a, variant: nil)
    let texts = Set(scene.scene.objects.compactMap { if case let .text(t) = $0.geometry { t.text } else { nil } })
    #expect(texts.contains("VEEX") && !texts.contains("VDDX"))
    #expect(scene.schematic.document == (try await project.schematic(at: a).current.document.schematic.document))
}

/// A hierarchical variant needs the compiled hierarchy: when a sheet cannot be read the scene says so and shows Base,
/// rather than silently dropping the variant's hierarchical Not Fitted parts.
@Test func aFailedHierarchyCompileIsReportedOnTheScene() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: folder.appending(path: "X.SchDoc").path); try? FileManager.default.removeItem(at: folder) }
    let header = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n|RECORD=31\n"
    try Data((header + "|RECORD=15|UNIQUEID=SSSSSSS1\n|RECORD=32|OWNERINDEX=1|TEXT=S1\n|RECORD=33|OWNERINDEX=1|TEXT=Ch.SchDoc\n").utf8)
        .write(to: folder.appending(path: "Top.SchDoc"))
    try Data((header + "|RECORD=1|UNIQUEID=RRRRRRRR\n|RECORD=34|OWNERINDEX=1|TEXT=R1\n").utf8).write(to: folder.appending(path: "Ch.SchDoc"))
    try Data(header.utf8).write(to: folder.appending(path: "X.SchDoc"))
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.appending(path: "X.SchDoc").path)
    try Data(("[Design]\n[Document1]\nDocumentPath=Top.SchDoc\n[Document2]\nDocumentPath=Ch.SchDoc\n[Document3]\nDocumentPath=X.SchDoc\n"
              + "[ProjectVariant1]\nDescription=V\nVariationCount=1\nVariation1=Designator=R1|UniqueId=\\SSSSSSS1\\RRRRRRRR|Kind=1\n").utf8)
        .write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"))
    let child = try #require(project.sheets.first { $0.lastPathComponent == "Ch.SchDoc" }).path
    let scene = try await project.sheetScene(at: child, variant: "V")
    #expect(scene.issue?.contains("not applied, showing Base") == true)
}
