import AltiumContainer
import Foundation
import Testing
import AltiumFormats
import CryptoKit
import simd
import SwiftiumDerived
import SwiftiumModel
import SwiftiumTestSupport
@testable import SwiftiumSTEP

private func fixture(_ name: String) throws -> Data {
    try Data(contentsOf: #require(Bundle.module.url(forResource:name,withExtension:"step",subdirectory:"Fixtures")))
}
private func extents(_ mesh: PCB3DModelGeometry) -> (SIMD3<Double>,SIMD3<Double>) {
    var low = SIMD3<Double>(repeating:.infinity), high = SIMD3<Double>(repeating:-.infinity)
    for p in mesh.vertices { for axis in 0..<3 { low[axis] = min(low[axis],p[axis]); high[axis] = max(high[axis],p[axis]) } }
    return (low,high)
}
@Test func stepNormalizesUnitsRetainsPlacementsAndOutwardNormals() throws {
    let box = try STEPModelLoader.read(fixture("box-mm"))
    let (low,high) = extents(box)
    #expect(low == SIMD3(0,0,0)); #expect(high == SIMD3(2,3,4))
    var volume = 0.0
    for i in stride(from:0,to:box.indices.count,by:3) {
        let a = box.vertices[Int(box.indices[i])], b = box.vertices[Int(box.indices[i+1])], c = box.vertices[Int(box.indices[i+2])]
        let cross = SIMD3(b.y*c.z-b.z*c.y,b.z*c.x-b.x*c.z,b.x*c.y-b.y*c.x)
        volume += (a.x*cross.x+a.y*cross.y+a.z*cross.z)/6
    }
    #expect(abs(volume-24) < 1e-7)
    #expect(box.normals.allSatisfy { abs($0.x*$0.x+$0.y*$0.y+$0.z*$0.z-1) < 1e-6 })
    #expect(box.missingFaceCount == 0)
    let inch = try STEPModelLoader.read(fixture("box-inch"))
    #expect(abs(extents(inch).1.x-25.4) < 1e-7)
    #expect(abs(extents(inch).1.y-50.8) < 1e-7)
    #expect(abs(extents(inch).1.z-76.2) < 1e-7)
    let assembly = try STEPModelLoader.read(fixture("placed-pair"))
    #expect(extents(assembly).0 == SIMD3(0,0,0))
    #expect(extents(assembly).1 == SIMD3(12,23,34))
}
@Test func linkWithoutMeasuredOutlineFallsBackToA100MilSquare() async throws {
    let archive = try await EditableLibraryArchive.newLibrary(kind:.pcb),id = archive.original.order[0]
    let plain = FootprintEdit.linkSTEP(.init(modelID:"{"+UUID().uuidString+"}",name:"box.step",placement:.init(x:10_000_000,y:0),step:try fixture("box-mm")))
    let model = try LibraryEdit.footprint(id,plain).apply(to:archive.original), board = try #require(model.items[id]?.board)
    let slot = try #require(model.items[id]?.stepBodies.keys.first), bodyID = try #require(ComponentBodyID(board.document,slot)), body = try #require(board.bodies[bodyID])
    let xs = board.contours[body.contours.lowerBound].map(\.x.whole)
    #expect(xs.max()! - xs.min()! == 1_000_000)
}
@Test func linkedStepOutlineIsTheMeshFootprintRectangle() async throws {
    let archive = try await EditableLibraryArchive.newLibrary(kind:.pcb),id = archive.original.order[0]
    let payload = try fixture("box-mm")
    let plain = FootprintEdit.linkSTEP(.init(modelID:"{"+UUID().uuidString+"}",name:"box.step",placement:.init(x:10_000_000,y:0),step:payload))
    let edit = STEPModelLoader.outlining(plain)
    guard case let .linkSTEP(body) = edit else { Issue.record("not a link"); return }
    let mm = 10_000 / 0.0254
    #expect(body.outlineRect == [0,0,Int64((2*mm).rounded()),Int64((3*mm).rounded())])
    func points(_ e: FootprintEdit) throws -> [ContourPoint] {
        let model = try LibraryEdit.footprint(id,e).apply(to:archive.original), board = try #require(model.items[id]?.board)
        let slot = try #require(model.items[id]?.stepBodies.keys.first), bodyID = try #require(ComponentBodyID(board.document,slot)), body = try #require(board.bodies[bodyID])
        return Array(board.contours[body.contours.lowerBound])
    }
    let measured = try points(edit), square = try points(plain)
    #expect(measured.count == 4 && measured.map(\.x.whole).max()! - measured.map(\.x.whole).min()! == Int64((2*mm).rounded()))
    #expect(square.map(\.x.whole).max()! - square.map(\.x.whole).min()! == 1_000_000)
}
@Test func linkedStepOutlineTurnsMovesAndSurvivesSaving() async throws {
    let archive = try await EditableLibraryArchive.newLibrary(kind:.pcb),id = archive.original.order[0]
    let mm = 10_000 / 0.0254, w = Int64((2*mm).rounded()), h = Int64((3*mm).rounded())
    func link(_ placement: FootprintBodyPlacement) throws -> (EditableLibrary,EditableLibraryItem,UInt32) {
        let plain = FootprintEdit.linkSTEP(.init(modelID:"{"+UUID().uuidString+"}",name:"box.step",placement:placement,step:try fixture("box-mm")))
        let model = try LibraryEdit.footprint(id,STEPModelLoader.outlining(plain)).apply(to:archive.original)
        let item = try #require(model.items[id])
        return (model,item,try #require(item.stepBodies.keys.first))
    }
    func bounds(_ item: EditableLibraryItem,_ slot: UInt32) throws -> [Int64] {
        let board = try #require(item.board), bodyID = try #require(ComponentBodyID(board.document,slot)), body = try #require(board.bodies[bodyID])
        let xs = board.contours[body.contours.lowerBound].map(\.x.whole), ys = board.contours[body.contours.lowerBound].map(\.y.whole)
        return [xs.min()!,ys.min()!,xs.max()!,ys.max()!]
    }
    // 90 degrees turns (x,y) to (-y,x); the 3D Z rotation turns it the same way as the 2D one.
    let (_,turned,turnedSlot) = try link(.init(x:10_000,y:20_000,rotation:90))
    #expect(try bounds(turned,turnedSlot) == [10_000-h,20_000,10_000,20_000+w])
    let (zModel,zTurned,zSlot) = try link(.init(x:10_000,y:20_000,rotation:30,rotationZ:60))
    #expect(try bounds(zTurned,zSlot) == [10_000-h,20_000,10_000,20_000+w])
    // A placement edit moves the contour with the body.
    let model = try LibraryEdit.footprint(id,.placement(zSlot,.init(x:2_000_000,y:0))).apply(to:zModel), moved = try #require(model.items[id])
    #expect(try bounds(moved,zSlot) == [2_000_000,0,2_000_000+w,h])
    // Saving writes that contour (the record's point list) and reopening reads it.
    let bytes = try archive.preservingData(model)
    try await archive.verify(bytes,against:model)
    let saved = try PcbLibrary(data:bytes),footprint = try await saved.footprint(named:moved.name)
    let stream = try #require(footprint.source.streams.first { stream in stream.records.first.map { stream.bytes[$0.lowerBound] == 12 } == true })
    let raw = stream.bytes.withUnsafeBytes { Data($0[stream.records[0]]) }
    let length = raw.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset:23,as:UInt32.self).littleEndian) }
    let tail = raw.dropFirst(27+length)
    let count = tail.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset:0,as:UInt32.self).littleEndian) }
    let xs = (0..<count).map { i in tail.withUnsafeBytes { Double(bitPattern:$0.loadUnaligned(fromByteOffset:4+16*i,as:UInt64.self).littleEndian) } }
    #expect(count == 4 && Int64(xs.min()!.rounded()) == 2_000_000 && Int64(xs.max()!.rounded()) == 2_000_000+w)
}
@Test func linkedStepOutlineProjectsTheXTilt() throws {
    let plain = FootprintEdit.linkSTEP(.init(modelID:"{"+UUID().uuidString+"}",name:"box.step",placement:.init(rotationX:90),step:try fixture("box-mm")))
    guard case let .linkSTEP(body) = STEPModelLoader.outlining(plain), let r = body.outlineRect else { Issue.record("no outline"); return }
    let mm = 10_000 / 0.0254
    // 90 degrees about X: the 3 mm Y extent becomes the 4 mm height; Y spans [-4, 0] mm.
    #expect(r[2]-r[0] == Int64((2*mm).rounded()) && abs((r[3]-r[1]) - Int64((4*mm).rounded())) <= 1)
}
/// DF-119: an X/Y tilt change after linking re-measures the outline from the model; a refused STEP keeps the edit.
@Test func linkedStepOutlineIsMeasuredAgainAfterATiltChange() async throws {
    let archive = try await EditableLibraryArchive.newLibrary(kind:.pcb),id = archive.original.order[0]
    let mm = 10_000 / 0.0254, w = Int64((2*mm).rounded()), h = Int64((4*mm).rounded())
    let link = FootprintEdit.linkSTEP(.init(modelID:"{"+UUID().uuidString+"}",name:"box.step",step:try fixture("box-mm")))
    var model = try LibraryEdit.footprint(id,STEPModelLoader.outlining(link)).apply(to:archive.original)
    let item = try #require(model.items[id]), slot = try #require(item.stepBodies.keys.first), step = try #require(item.stepBodies[slot]?.step)
    let edit = FootprintEdit.placement(slot,.init(rotationX:90))
    #expect(edit.retilts(item) == slot)
    guard case .placement(_,_,nil) = STEPModelLoader.outlining(edit,step:Data("bad".utf8)) else { Issue.record("a refused STEP changed the edit"); return }
    model = try LibraryEdit.footprint(id,STEPModelLoader.outlining(edit,step:step)).apply(to:model)
    let board = try #require(model.items[id]?.board), bodyID = try #require(ComponentBodyID(board.document,slot)), row = try #require(board.bodies[bodyID])
    let points = board.contours[row.contours.lowerBound], xs = points.map(\.x.whole), ys = points.map(\.y.whole)
    // 90 degrees about X: the 4 mm height becomes the board-plane Y extent.
    #expect(xs.max()! - xs.min()! == w && abs((ys.max()! - ys.min()!) - h) <= 1)
    let bytes = try archive.preservingData(model)
    try await archive.verify(bytes,against:model)
}
@Test func stepRejectsMalformedLimitsAndCancellation() throws {
    #expect(throws:STEPError.self) { try STEPModelLoader.read(Data("bad input".utf8)) }
    #expect(throws:STEPError.self) { try STEPModelLoader.read(fixture("box-mm"),maximumTriangles:1) }
    #expect(throws:STEPError.self) { try STEPModelLoader.read(fixture("box-mm"),deflectionMillimetres:.nan) }
    do {
        _ = try STEPModelLoader.read(fixture("external-reference"))
        Issue.record("External STEP reference was accepted")
    } catch let error as STEPError { #expect(error.description.contains("External STEP references")) }
    let token = try STEPCancellation(); token.cancel()
    #expect(token.isCancelled)
    #expect(throws:STEPError.self) { try STEPModelLoader.read(fixture("box-mm"),cancellation:token) }
}
@Test func stepPlacementKeepsAbsoluteOriginsAndSharesGeometry() throws {
    let mesh = try STEPModelLoader.read(fixture("box-mm"))
    var board = Board()
    let ring = board.contours.append(outline:[.init(x:0,y:0),.init(x:1_000_000,y:0),.init(x:1_000_000,y:1_000_000),.init(x:0,y:1_000_000)])
    for _ in 0..<2 { _ = board.bodies.append(.init(header:.init(layer:PcbLayer(57)),contours:ring,standoffHeight:0,overallHeight:100_000)) }
    let outline = [ShapeVertex(x:0,y:0),.init(x:1_000_000,y:0),.init(x:1_000_000,y:1_000_000),.init(x:0,y:1_000_000)]
    let parameters = PCB3DParameters(outline:outline,thicknessTicks:600_000,bodies:[
        0:.init(modelType:1,projection:0,modelID:"shared",placement:.init(xTicks:500_000,yTicks:500_000,zTicks:100_000,rotation:90)),
        1:.init(modelType:1,projection:1,modelID:"shared",placement:.init(xTicks:500_000,yTicks:500_000,zTicks:100_000))])
    let scene = PCB3DScene.build(board:board,parameters:parameters,models:["shared":mesh])
    #expect(scene.models.count == 2 && scene.bodyCount == 2)
    #expect(scene.models[0].geometry === scene.models[1].geometry)
    let top = scene.models[0].position(SIMD3(2,3,4)), bottom = scene.models[1].position(SIMD3(2,3,4))
    #expect(abs(top.x+3) < 1e-7 && abs(top.y-2) < 1e-7 && abs(top.z-5.778) < 1e-7)
    #expect(abs(bottom.x-2) < 1e-7 && abs(bottom.y+3) < 1e-7 && abs(bottom.z+4.254) < 1e-7)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["SWIFTIUM_STEP_CORPUS"] == "1"))
func stepReferenceCorpusAccountsForEveryAsset() async throws {
    var entries = 0, triangles = 0, missingFaces = 0, failed = 0
    var styledEntries = 0, colouredEntries = 0, colouredTriangles = 0
    let stylePattern = try NSRegularExpression(pattern:#"\b(?:OVER_RIDING_)?STYLED_ITEM\s*\("#,options:.caseInsensitive)
    var cache: [SHA256.Digest:PCB3DModelGeometry] = [:]
    // OCCT identifies nine self-intersecting B-spline face boundaries in this source asset.
    let knownMissing = ["R2 Models/28":9]
    let knownDegenerate = ["R1 Models/11":2,"R1 Models/16":2,"R1 Models/93":2]
    let knownConverted = ["R3 Models/51":6]
    for reference in [Reference.r1,Reference.r2,Reference.r3] {
        let document = try CompoundFileForSTEP(reference)
        var meshes: [String:PCB3DModelGeometry] = [:]
        for model in document.models {
            entries += 1
            do {
            let payload = try document.stepPayload(modelID:model.id), hash = SHA256.hash(data:payload)
            let mesh: PCB3DModelGeometry
            if let previous = cache[hash] { mesh = previous }
            else { mesh = try STEPModelLoader.read(payload); cache[hash] = mesh }
            let text = String(decoding:payload,as:UTF8.self)
            let sourceStyles = stylePattern.numberOfMatches(in:text,range:NSRange(text.startIndex...,in:text))
            let coloured = mesh.materials.filter { $0.color != nil }.reduce(0) { $0+$1.indices.count/3 }
            #expect((sourceStyles == 0) == (coloured == 0),"Source style presence differs from imported colours for \(reference.id) \(model.streamPath)")
            if sourceStyles > 0 { styledEntries += 1 }
            if coloured > 0 { colouredEntries += 1 }; colouredTriangles += coloured
            print("STEP colours \(reference.id) \(model.streamPath): \(sourceStyles) source style entities, \(coloured)/\(mesh.indices.count/3) coloured triangles, \(mesh.unsupportedStyleCount) unsupported presentation styles")
            meshes[model.id] = mesh
            triangles += mesh.indices.count/3; missingFaces += mesh.missingFaceCount
            let key = "\(reference.id) \(model.streamPath)"
            #expect(mesh.missingFaceCount == knownMissing[key,default:0])
            #expect(mesh.invalidFaceCount == knownMissing[key,default:0])
            #expect(mesh.degenerateFaceCount == knownDegenerate[key,default:0])
            #expect(mesh.repairedFaceCount == knownConverted[key,default:0])
            print("STEP asset \(key): \(mesh.indices.count/3) triangles, \(mesh.missingFaceCount) missing faces, \(mesh.degenerateFaceCount) zero-area faces, \(mesh.repairedFaceCount) converted faces, \(mesh.missingFaceArea) missing mm2")
            } catch { failed += 1; print("STEP asset \(reference.id) \(model.streamPath): FAILED \(error)") }
        }
        let boardDocument = try await PcbDocument(contentsOf:Corpus.file(reference))
        let parameters = boardDocument.preview3DParameters()
        var placements = 0, broaderEnvelopes = 0, maximumError = 0.0, maximumMatchedError = 0.0
        for id in boardDocument.board.bodies.ids {
            guard let body = boardDocument.board.bodies[id], let metadata = parameters.bodies[id.slot], metadata.modelType == 1 else { continue }
            let placement = try #require(metadata.placement)
            let mesh = try #require(metadata.modelID.flatMap { meshes[$0] })
            let transform = PCB3DModelInstance.placement(placement,bottom:metadata.projection == 1,origin:.init(x:0,y:0),thickness:0)
            var actual = SceneBounds.empty, expected = SceneBounds.empty
            for point in mesh.vertices {
                let p = transform * SIMD4(point,1)
                actual.include(.init(x:p.x,y:p.y))
            }
            for contour in body.contours { for point in boardDocument.board.contours[contour] {
                expected.include(.init(x:point.x.doubleValue*0.00000254,y:point.y.doubleValue*0.00000254))
            } }
            let error = max(abs(actual.minX-expected.minX),abs(actual.minY-expected.minY),abs(actual.maxX-expected.maxX),abs(actual.maxY-expected.maxY))
            maximumError = max(maximumError,error); placements += 1
            let outside = max(expected.minX-actual.minX,expected.minY-actual.minY,actual.maxX-expected.maxX,actual.maxY-expected.maxY)
            #expect(outside <= 0.025,"STEP geometry lies outside its saved envelope for body \(id.slot)")
            if error > 0.025 { broaderEnvelopes += 1 }
            else { maximumMatchedError = max(maximumMatchedError,error) }
        }
        // Nine R3 saved outlines are larger than their models; all have zero X/Y rotation.
        #expect(broaderEnvelopes == (reference.id == "R3" ? 9 : 0))
        #expect(placements == ["R1":742,"R2":1033,"R3":85][reference.id])
        print("STEP placements \(reference.id): \(placements), broader envelopes \(broaderEnvelopes), maximum matched XY bound error \(maximumMatchedError) mm, maximum envelope difference \(maximumError) mm")
    }
    #expect(failed == 0)
    #expect(entries == 264)
    #expect(triangles > 0)
    #expect(missingFaces == 9) // Declared partial geometry, not a full-fidelity pass.
    print("STEP colour census: \(styledEntries) entries contain styles, \(colouredEntries) entries render colours, \(colouredTriangles) coloured triangles")
    print("STEP corpus: \(entries) entries, \(cache.count) unique payloads, \(triangles) triangles, \(missingFaces) missing faces")
}
private func CompoundFileForSTEP(_ reference: Reference) throws -> EmbeddedPCBModels {
    // PcbDocument is asynchronous; this payload-only census does not need a board model.
    try EmbeddedPCBModels(container:.init(data:Data(contentsOf:Corpus.file(reference))))
}

private func embeddedFixture(bodyProperties: String = "") async throws -> PcbDocument {
    let payload = [UInt8](try fixture("box-mm"))
    // RFC 1950 stream containing one stored DEFLATE block, independently assembled.
    #expect(payload.count < 65_536)
    let count = UInt16(payload.count), complement = ~count
    var compressed: [UInt8] = [0x78,0x01,0x01,UInt8(truncatingIfNeeded:count),UInt8(count>>8),UInt8(truncatingIfNeeded:complement),UInt8(complement>>8)] + payload
    var a: UInt32 = 1, b: UInt32 = 0
    for byte in payload { a = (a+UInt32(byte))%65_521; b = (b+a)%65_521 }
    let checksum = (b<<16)|a
    compressed += (0..<4).reversed().map { UInt8(truncatingIfNeeded:checksum>>($0*8)) }
    func le(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded:value>>($0*8)) } }
    func block(_ text: String) -> [UInt8] { le(text.utf8.count+1)+Array(text.utf8)+[0] }
    func body(_ id: String) -> [UInt8] {
        let text = "|V7_LAYER=MECHANICAL1|STANDOFFHEIGHT=0mil|OVERALLHEIGHT=100mil|MODEL.MODELTYPE=1|BODYPROJECTION=0|MODELID=\(id)|MODEL.2D.X=50mil|MODEL.2D.Y=50mil|MODEL.3D.DZ=0mil\(bodyProperties)"
        let header: [UInt8] = [57,12,0]+Array(repeating:255,count:10)+Array(repeating:0,count:5)
        let points: [Double] = [10000,10000,20000,10000,20000,20000,10000,20000]
        let plain = header+block(text)+le(4)+points.flatMap { point in (0..<8).map { UInt8(truncatingIfNeeded:point.bitPattern>>($0*8)) } }
        return [12]+le(plain.count)+plain
    }
    let board = "|VX0=0mil|VY0=0mil|VX1=100mil|VY1=0mil|VX2=100mil|VY2=100mil|VX3=0mil|VY3=100mil|LAYER1NAME=Top|LAYER32NAME=Bottom|LAYER57NAME=Mechanical1|LAYER1COPTHICK=1mil|LAYER1DIELHEIGHT=60mil|LAYER1NEXT=32|LAYER32COPTHICK=1mil|LAYER32NEXT=0"
    let metadata = ["A","B"].flatMap { block("|ID=\($0)|NAME=box.step|EMBED=TRUE|CHECKSUM=0|") }
    return try await PcbDocument(data:Data(TestCFB([("Board6/Data",block(board)),("ComponentBodies6/Data",body("A")+body("B")),
        ("Models/Header",le(2)),("Models/Data",metadata),("Models/0",compressed),("Models/1",compressed)]).bytes))
}

@Test func stepLoaderCachesByPayloadBoundsMemoryAndCancels() async throws {
    let document = try await embeddedFixture()
    let scene = try await PCB3DLoader.build(document.input3D)
    #expect(scene.models.count == 2)
    #expect(scene.models[0].geometry === scene.models[1].geometry)
    let limited = try await PCB3DLoader.build(document.input3D,maximumMeshBytes:1)
    #expect(limited.models.isEmpty && limited.bodyCount == 2)
    #expect(limited.issues.contains { $0.contains("budget exceeded") })
    let task = Task { try await PCB3DLoader.build(document.input3D) }
    task.cancel()
    await #expect(throws:CancellationError.self) { try await task.value }
}

@Test func stepColoursKeepFaceSolidAndAssemblyOccurrencesWithUnstyledFallback() throws {
    let mesh = try STEPModelLoader.read(fixture("coloured-assembly"))
    #expect(mesh.indices.count == 144)
    var trianglesByPart = [Int:Int]()
    for material in mesh.materials {
        for offset in stride(from:material.indices.lowerBound,to:material.indices.upperBound,by:3) {
            let points = (0..<3).map { mesh.vertices[Int(mesh.indices[offset+$0])] }
            let center = points.reduce(SIMD3<Double>.zero,+)/3
            let part = Int(center.x/10)
            trianglesByPart[part,default:0] += 1
            let expected: SceneColor?
            switch part {
            case 0: expected = .init(red:0.2,green:0.6,blue:0.3)
            case 1: expected = .init(red:0.8,green:0.5,blue:0.1)
            case 2: expected = center.z > 3.99 ? .init(red:0.1,green:0.3,blue:0.9,alpha:0.65) : .init(red:0.7,green:0.2,blue:0.4)
            default: expected = nil
            }
            if let expected {
                let actual = try #require(material.color)
                for channel in 0..<4 { #expect(abs(actual.rgba[channel]-expected.rgba[channel]) < 0.00001) }
            } else { #expect(material.color == nil) }
        }
    }
    #expect(trianglesByPart == [0:12,1:12,2:12,4:12])
    #expect(mesh.unsupportedStyleCount == 0)
    #expect(try STEPModelLoader.read(fixture("box-mm")).materials.allSatisfy { $0.color == nil })
}

@Test func stepBodyColourOverrideAndOpacityAreDecodedAndDiagnosed() async throws {
    let document = try await embeddedFixture(bodyProperties:"|BODYOVERRIDECOLOR=TRUE|BODYCOLOR3D=197121|BODYOPACITY3D=0.4")
    let parameters = document.preview3DParameters()
    #expect(parameters.bodies[0]?.overrideColor == true)
    #expect(parameters.bodies[0]?.opacity == 0.4)
    let scene = try await PCB3DLoader.build(document.input3D)
    let instance = try #require(scene.models.first)
    #expect(instance.overrideColor)
    let expected = SceneColor(red:1/255,green:2/255,blue:3/255,alpha:0.4)
    #expect(instance.surfaceColor(.init(red:1,green:0,blue:0)) == expected)
    #expect(scene.issues.contains { $0.contains("CPU diagnostic projections approximate") })
    for invalid in ["nan","-1","2","bad"] {
        let bad = try await embeddedFixture(bodyProperties:"|BODYOPACITY3D=\(invalid)")
        #expect(bad.preview3DParameters().bodies[0]?.opacity == 1)
        #expect(bad.preview3DParameters().issues.contains { $0.contains("invalid opacity") })
    }
}

@Test func stepBodyColourOverrideRejectsMalformedBoolean() async throws {
    for (value,expected) in [("T",true),("FALSE",false),("F",false)] {
        let document = try await embeddedFixture(bodyProperties:"|BODYOVERRIDECOLOR=\(value)")
        #expect(document.preview3DParameters().bodies[0]?.overrideColor == expected)
    }
    let document = try await embeddedFixture(bodyProperties:"|BODYOVERRIDECOLOR=bad")
    #expect(document.preview3DParameters().bodies[0]?.overrideColor == false)
    #expect(document.preview3DParameters().issues.contains { $0.contains("invalid colour override") })
}

@Test func footprintAuthoredSTEPReopensIntoVisible3DModel() async throws {
    let archive = try await EditableLibraryArchive.newLibrary(kind:.pcb),id = archive.original.order[0]
    let url = Corpus.root.appending(path:"ti-tmds62levm/3d/PROC181E1-1_BRD.step")
    guard FileManager.default.fileExists(atPath:url.path) else { try Test.cancel("Corpus STEP unavailable") }
    let payload = try Data(contentsOf:url)
    let value = FootprintSTEPBody(modelID:"{"+UUID().uuidString+"}",name:"Resistor.step",placement:.init(x:1_000_000,y:2_000_000,standoff:100_000,rotation:90),step:payload)
    let model = try LibraryEdit.footprint(id,.linkSTEP(value)).apply(to:archive.original)
    let bytes = try archive.preservingData(model)
    try await archive.verify(bytes,against:model)
    let reopened = try await EditableLibraryArchive(data:bytes,kind:.pcb),savedID = reopened.original.order[0]
    let item = reopened.original.items[savedID]!,board = try #require(item.board)
    let input = reopened.input3D(savedID,board:board,parameters:.init(),item:item)
    let scene = try await PCB3DLoader.build(input)
    #expect(scene.bodyCount == 1 && scene.models.count == 1)
    #expect(try #require(scene.models.first).geometry.indices.count > 0)
    #expect(try Data(contentsOf:url) == payload)
}
