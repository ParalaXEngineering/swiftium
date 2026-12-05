import Foundation
import Testing
import SwiftiumModel
@testable import SwiftiumDerived

@Test func planeRulesUsePriorityScopesAndSkipUnknownQueries() {
    var board = Board()
    let net = board.nets.append(.init(name:"GND")), other = board.nets.append(.init(name:"VCC"))
    let header = PrimitiveHeader(layer:PcbLayer(0x0103000F),net:net)
    board.planeRules = [.init(priority:2,style:"Direct"),.init(scope:"InNet('GND') and IsPad",priority:1,style:"Relief")]
    #expect(PCBPlaneArtwork.rule(board,clearance:false,kind:.pads,header:header).style == "Relief")
    #expect(PCBPlaneArtwork.rule(board,clearance:false,kind:.vias,header:header).style == "Direct")
    #expect(PCBPlaneArtwork.rule(board,clearance:false,kind:.pads,header:.init(layer:header.layer,net:other)).style == "Direct")
    // Unknown queries, advanced settings and second scopes are skipped; with nothing left, Altium's defaults apply.
    board.planeRules[1].scope = "InNetClass('unsupported')"
    #expect(PCBPlaneArtwork.rule(board,clearance:false,kind:.pads,header:header).style == "Direct")
    board.planeRules[0].supported = false
    #expect(PCBPlaneArtwork.rule(board,clearance:false,kind:.pads,header:header) == PCBPlaneArtwork.defaultConnection)
    #expect(PCBPlaneArtwork.rule(board,clearance:true,kind:.pads,header:header).clearance == 200_000)
    // An advanced rule's object-type rows (as Formats decodes them) apply each set to its own objects.
    board.planeRules = [.init(scope:"(InNet('GND')) and IsPad",style:"Relief"),.init(scope:"(InNet('GND')) and IsVia",style:"Direct")]
    #expect(PCBPlaneArtwork.rule(board,clearance:false,kind:.pads,header:header).style == "Relief")
    #expect(PCBPlaneArtwork.rule(board,clearance:false,kind:.vias,header:header).style == "Direct")
    // The built-in pad class and All combine with the object narrowing too.
    for scope in ["InPadClass('All Pads')","All"] {
        board.planeRules = [.init(scope:"(\(scope)) and IsPad",style:"Relief"),.init(scope:"(\(scope)) and IsVia",style:"Direct")]
        #expect(PCBPlaneArtwork.rule(board,clearance:false,kind:.pads,header:header).style == "Relief")
        // A via is not in the pad class, so under that scope the default decides.
        #expect(PCBPlaneArtwork.rule(board,clearance:false,kind:.vias,header:header).style == (scope == "All" ? "Direct" : PCBPlaneArtwork.defaultConnection.style))
    }
}

@Test func planeThermalMatchesIndependentAnnulusAndSpokePredicate() throws {
    let geometries = try PCBPlaneArtwork.thermal(center:.init(x:0,y:0),holeRadius:5000,expansion:3000,gap:2000,width:4000)
    #expect(geometries.count == 4)
    for x in stride(from:-11000.0,through:11000,by:317) { for y in stride(from:-11000.0,through:11000,by:431) {
        let r = hypot(x,y), u = (x+y)/sqrt(2), v = (y-x)/sqrt(2)
        if min(abs(r-8000),abs(r-10000),abs(abs(u)-2000),abs(abs(v)-2000)) < 120 { continue }
        let expected = r > 8000 && r < 10000 && abs(u) > 2000 && abs(v) > 2000
        let actual = geometries.contains { geometry in
            guard case let .polygon(rings,_) = geometry else { return false }
            return SceneTriangulation.contains(.init(x:x,y:y),in:rings[0])
        }
        #expect(actual == expected)
    } }
    #expect(try PCBPlaneArtwork.thermal(center:.init(x:0,y:0),holeRadius:5000,expansion:0,gap:1000,width:20000).isEmpty)
}

/// Two entries keep the 45/225-degree spokes; a square hole gets a square gap ring with spokes through its corners.
@Test func twoEntryAndSquareHoleThermalsMatchIndependentPredicates() throws {
    func covered(_ geometries:[SceneGeometry],_ p:ScenePoint) -> Bool {
        geometries.contains { if case let .polygon(rings,_) = $0 { return SceneTriangulation.contains(p,in:rings[0]) }; return false }
    }
    let center = ScenePoint(x:0,y:0)
    for (square,entries) in [(false,2),(true,4),(true,2)] {
        let hole = SceneHole(center:center,size:.init(x:10000,y:10000),shape:square ? 1 : 0)
        let geometries = try PCBPlaneArtwork.thermal(hole:hole,expansion:3000,gap:2000,width:4000,entries:entries)
        if !square { #expect(geometries.count == 2) }
        for x in stride(from:-15000.0,through:15000,by:317) { for y in stride(from:-15000.0,through:15000,by:431) {
            let r = square ? max(abs(x),abs(y)) : hypot(x,y), u = (x+y)/sqrt(2), v = (y-x)/sqrt(2)
            if min(abs(r-8000),abs(r-10000),abs(abs(u)-2000),abs(abs(v)-2000)) < 120 { continue }
            let expected = r > 8000 && r < 10000 && abs(v) > 2000 && (entries == 2 || abs(u) > 2000)
            #expect(covered(geometries,.init(x:x,y:y)) == expected)
        } }
    }
    // Two opposite spokes wider than the inner ring leave chords; wider than the outer ring, nothing.
    let chords = try PCBPlaneArtwork.thermal(center:center,holeRadius:5000,expansion:0,gap:4000,width:12000,entries:2)
    #expect(chords.count == 2 && covered(chords,.init(x:-6000,y:6000)) && !covered(chords,.init(x:2000,y:2000)))
    #expect(try PCBPlaneArtwork.thermal(center:center,holeRadius:5000,expansion:0,gap:1000,width:13000,entries:2).isEmpty)
}

@Test func negativePlaneArtworkUsesHoleClearanceAndNetPolicy() {
    var board = Board()
    let top = PcbLayer(0x01000001), plane = PcbLayer(0x01010001), bottom = PcbLayer(0x0100FFFF)
    for (i,l) in [top,plane,bottom].enumerated() { _ = board.layers.append(.init(layer:l,name:"L\(i)",stackPosition:i)) }
    let gnd = board.nets.append(.init(name:"GND")), power = board.nets.append(.init(name:"VCC"))
    let outline = board.shapeOutlines.append([.init(x:-100000,y:-100000),.init(x:100000,y:-100000),.init(x:100000,y:100000),.init(x:-100000,y:100000)])
    _ = board.polygons.append(.init(layer:plane,net:gnd,name:"plane",isSplitPlane:true,hatchStyle:"",trackWidth:0,shelved:false,outline:outline))
    board.planeRules = [.init(style:"Direct"),.init(isClearance:true,clearance:1000)]
    for (x,net) in [(Int64(0),gnd),(30000,power)] {
        _ = board.vias.append(.init(header:.init(layer:PcbLayer(0x0103000F),net:net),x:x,y:0,diameter:12000,holeSize:6000,startLayer:top,endLayer:bottom))
    }
    let preview = PCBScene(board), negative = PCBScene(board,negativePlaneArtwork:true)
    #expect(preview.objects.filter { $0.layer == plane }.count == 2)
    let apertures = negative.objects.filter { $0.layer == plane }
    #expect(apertures.count == 1)
    if case let .pad(center,size,_,_,_) = apertures.first?.geometry {
        #expect(center.x == 30000 && size.x == 8000 && size.y == 8000)
    } else { Issue.record("missing anti-pad") }
    board.planeRules[1].scope = "UnsupportedQuery"
    let fallback = PCBScene(board,negativePlaneArtwork:true).objects.filter { $0.layer == plane }
    if case let .pad(_,size,_,_,_) = fallback.first?.geometry, fallback.count == 1 { #expect(size.x == 406_000) } else { Issue.record("missing default anti-pad") }
}

@Test func slotThermalsMatchCapsuleAndFiniteSpokesAtEveryRotation() throws {
    for (length,diameter,expansion,gap,width) in [(170000.0,90000.0,30000.0,20000.0,50000.0),(270000,90000,30000,20000,50000),(320000,100000,50000,30000,200000)] {
        let inner = diameter/2+expansion, outer = inner+gap, offset = (length-diameter)/2
        for rotation in [0.0,37,90,180] {
            let center = ScenePoint(x:1234567,y:-765432), angle = rotation * .pi/180
            let geometry = try PCBPlaneArtwork.thermal(hole:.init(center:center,size:.init(x:length,y:diameter),rotation:rotation,shape:2),expansion:expansion,gap:gap,width:width)
            #expect(!geometry.isEmpty)
            let rings = geometry.compactMap { if case let .polygon(rings,_) = $0 { return rings[0] }; return nil }
            for x in stride(from:-offset-outer-123,through:offset+outer+123,by:3371) {
                for y in stride(from:-outer-227,through:outer+227,by:4327) {
                    let radius = hypot(max(0,abs(x)-offset),y)
                    var expected = radius > inner && radius < outer
                    var boundary = min(abs(radius-inner),abs(radius-outer))
                    for sx in [-1.0,1.0] { for sy in [-1.0,1.0] {
                        let along = ((x-sx*offset)*sx+y*sy)/sqrt(2)
                        let across = (-(x-sx*offset)*sy+y*sx)/sqrt(2)
                        if along > 0 && along < outer && abs(across) < width/2 { expected = false }
                        boundary = min(boundary,abs(along),abs(along-outer),abs(abs(across)-width/2))
                    } }
                    if boundary < 120 { continue }
                    let point = ScenePoint(x:center.x+x*cos(angle)-y*sin(angle),y:center.y+x*sin(angle)+y*cos(angle))
                    #expect(rings.contains { SceneTriangulation.contains(point,in:$0) } == expected)
                }
            }
            if width < inner*sqrt(2) {
                func strip(_ r:Double) -> Double { let h = width/2; return h*sqrt(r*r-h*h)+r*r*asin(h/r) }
                let expectedArea = .pi*(outer*outer-inner*inner)+4*offset*gap-4*(strip(outer)-strip(inner))
                let area = rings.reduce(0) { $0+abs(SceneTriangulation.area($1)) }
                #expect(abs(area-expectedArea) < expectedArea*0.003)
            } else {
                let point = ScenePoint(x:center.x-115000*sin(angle),y:center.y+115000*cos(angle))
                #expect(rings.contains { SceneTriangulation.contains(point,in:$0) })
                #expect(try PCBPlaneArtwork.thermal(center:center,holeRadius:diameter/2,expansion:expansion,gap:gap,width:width).isEmpty)
            }
        }
    }
}

@Test func slotThermalsRejectInvalidDimensionsAndSupportCircularLimit() throws {
    let center = ScenePoint(x:0,y:0)
    let circle = SceneHole(center:center,size:.init(x:10000,y:10000),rotation:90,shape:2)
    #expect(try PCBPlaneArtwork.thermal(hole:circle,expansion:3000,gap:2000,width:4000).count == 4)
    for hole in [SceneHole(center:center,size:.init(x:9000,y:10000),shape:2),
                 SceneHole(center:center,size:.init(x:12000,y:10000),shape:1),
                 SceneHole(center:center,size:.init(x:10000,y:10000),shape:3),
                 SceneHole(center:center,size:.init(x:20000,y:10000),rotation:.nan,shape:2)] {
        #expect(throws:PCBPlaneArtwork.Failure.self) { try PCBPlaneArtwork.thermal(hole:hole,expansion:3000,gap:2000,width:4000) }
    }
    for (expansion,gap,width) in [(-1.0,2000.0,4000.0),(3000,0,4000),(3000,2000,0),(3000,2000,Double.infinity)] {
        #expect(throws:PCBPlaneArtwork.Failure.self) { try PCBPlaneArtwork.thermal(hole:circle,expansion:expansion,gap:gap,width:width) }
    }
}

@Test func negativePlaneSlotThermalUsesRuleAndCombinedHoleRotation() {
    var board = Board()
    let plane = PcbLayer(0x01010001), gnd = board.nets.append(.init(name:"GND"))
    _ = board.layers.append(.init(layer:plane,name:"Plane",stackPosition:1))
    let outline = board.shapeOutlines.append([.init(x:-500000,y:-500000),.init(x:500000,y:-500000),.init(x:500000,y:500000),.init(x:-500000,y:500000)])
    _ = board.polygons.append(.init(layer:plane,net:gnd,name:"plane",isSplitPlane:true,hatchStyle:"",trackWidth:0,shelved:false,outline:outline))
    board.planeRules = [.init(scope:"IsPad",priority:1,style:"Relief",expansion:50000,airGap:30000,conductorWidth:200000,entries:4),.init(priority:2,style:"Direct")]
    board.padStacks.append(.init(innerSizeX:[],innerSizeY:[],innerShape:[],holeShape:2,slotLength:320000,
        slotRotation:60,offsetX:[],offsetY:[],roundedRectangle:false,alternativeShape:[],cornerRadius:[],removed:[],entries:[]))
    let shape = PadShape(shape:1,sizeX:0,sizeY:0)
    _ = board.pads.append(.init(header:.init(layer:PcbLayer(0x0103000F),net:gnd),designator:"",x:0,y:0,
        top:shape,middle:shape,bottom:shape,holeSize:100000,rotation:30,plated:true,stackMode:0,stack:0))
    let scene = PCBScene(board,negativePlaneArtwork:true)
    #expect(!scene.issues.contains { $0.message.hasPrefix("Plane ") })
    let rings = scene.objects.filter { $0.layer == plane }.compactMap { if case let .polygon(rings,_) = $0.geometry { return rings[0] }; return nil }
    #expect(rings.contains { SceneTriangulation.contains(.init(x:115000,y:0),in:$0) })
    #expect(!rings.contains { SceneTriangulation.contains(.init(x:0,y:115000),in:$0) })
    // Two entries keep the hole frame's 45/225-degree spokes: the 315-degree spoke (global (106k,216k) at 90 degrees) is gap.
    // Missing parameters take Altium's defaults.
    let spoke315 = ScenePoint(x:106000,y:216000)
    board.planeRules[0].airGap = nil
    func gaps(_ board:Board) -> (rings:[[ScenePoint]], issues:[String]) {
        let scene = PCBScene(board,negativePlaneArtwork:true)
        return (scene.objects.filter { $0.layer == plane }.compactMap { if case let .polygon(rings,_) = $0.geometry { return rings[0] }; return nil }, scene.issues.map(\.message))
    }
    #expect(!gaps(board).rings.contains { SceneTriangulation.contains(spoke315,in:$0) })
    board.planeRules[0].entries = 2
    let twoEntries = gaps(board)
    #expect(!twoEntries.issues.contains { $0.hasPrefix("Plane ") })
    #expect(twoEntries.rings.contains { SceneTriangulation.contains(spoke315,in:$0) })
    #expect(twoEntries.rings.contains { SceneTriangulation.contains(.init(x:180000,y:0),in:$0) }) // the default 10 mil air gap
    // Counts the dialog does not offer draw four, with a warning.
    board.planeRules[0].entries = 3
    let three = gaps(board)
    #expect(three.issues.contains("Plane thermals drawn with 4 entries: rule  sets 3"))
    #expect(!three.rings.contains { SceneTriangulation.contains(spoke315,in:$0) })
}

private func planeBoard(_ outlines:[[ShapeVertex]], nets:[String]) -> (Board, PcbLayer, [NetID]) {
    var board = Board()
    let plane = PcbLayer(0x01010001)
    _ = board.layers.append(.init(layer:plane,name:"Plane",stackPosition:1))
    let ids = nets.map { board.nets.append(.init(name:$0)) }
    for (outline,net) in zip(outlines,ids) {
        _ = board.polygons.append(.init(layer:plane,net:net,name:"",isSplitPlane:true,hatchStyle:"",trackWidth:0,shelved:false,outline:board.shapeOutlines.append(outline)))
    }
    board.planeRules = [.init(isClearance:true,clearance:20_000),.init(style:"Direct")]
    return (board,plane,ids)
}

@discardableResult private func throughVia(_ board:inout Board, net:NetID?, x:Int64, y:Int64 = 0, hole:Int64 = 50_000) -> ID<Pad> {
    board.pads.append(.init(header:.init(layer:PcbLayer(0x0103000F),net:net),designator:"",x:x,y:y,
        top:PadShape(shape:1,sizeX:100_000,sizeY:100_000),middle:PadShape(shape:1,sizeX:100_000,sizeY:100_000),bottom:PadShape(shape:1,sizeX:100_000,sizeY:100_000),
        holeSize:hole,rotation:0,plated:true,stackMode:0))
}

@Test func curvedSplitBoundaryOwnsHolesInsideItsArc() {
    // A split closed by a semicircle bulging right of x = 0: the arc vertex ends the arc at (0,100k), counter-clockwise from 270 degrees.
    let curved: [ShapeVertex] = [.init(x:-100_000,y:-100_000),.init(x:0,y:-100_000),
        .init(x:0,y:100_000,isArc:true,centerX:0,centerY:0,radius:100_000,startAngle:270,endAngle:90),.init(x:-100_000,y:100_000)]
    var (board,plane,nets) = planeBoard([curved],nets:["GND"])
    throughVia(&board,net:nets[0],x:90_000)   // inside the arc: direct, no aperture
    throughVia(&board,net:nets[0],x:0,y:150_000) // outside: cleared
    let scene = PCBScene(board,negativePlaneArtwork:true)
    let apertures = scene.objects.filter { $0.layer == plane }
    #expect(apertures.map { $0.identity.pcb?.slot } == [1])
    #expect(!scene.issues.contains { $0.message.hasPrefix("Plane ") || $0.message.hasPrefix("Split planes") })
}

@Test func overlappingSplitsGiveTheHoleToTheLaterSavedSplit() {
    let square: (Int64,Int64) -> [ShapeVertex] = { l,r in [.init(x:l,y:-500_000),.init(x:r,y:-500_000),.init(x:r,y:500_000),.init(x:l,y:500_000)] }
    var (board,plane,nets) = planeBoard([square(-500_000,200_000),square(-200_000,500_000)],nets:["A","B"])
    throughVia(&board,net:nets[0],x:0)
    #expect(PCBScene(board,negativePlaneArtwork:true).objects.filter { $0.layer == plane }.count == 1) // B wins: A's hole cleared
    throughVia(&board,net:nets[1],x:100_000)
    #expect(PCBScene(board,negativePlaneArtwork:true).objects.filter { $0.layer == plane }.count == 1) // B's hole connects
}

@Test func planeFallbacksDrawConnectionsClearancesAndSquareHoles() {
    var (board,plane,nets) = planeBoard([[.init(x:-500_000,y:-500_000),.init(x:500_000,y:-500_000),.init(x:500_000,y:500_000),.init(x:-500_000,y:500_000)]],nets:["GND"])
    board.planeIssues = ["Plane connection settings saved per object in Pads6/Data are not applied; plane rules decide"]
    board.planeRules[1] = .init(style:"NoConnect")
    let padID = throughVia(&board,net:nets[0],x:0)
    var scene = PCBScene(board,negativePlaneArtwork:true)
    // Saved per-object settings warn but do not stop the artwork; No Connect clears the same-net hole.
    #expect(scene.issues.contains { $0.message.hasPrefix("Plane connection settings") })
    if case let .pad(_,size,_,shape,_) = scene.objects.first(where: { $0.layer == plane })?.geometry { #expect(size.x == 90_000 && shape == 1) } else { Issue.record("missing No Connect clearance") }
    // A square hole clears a square with corners rounded to the clearance, and its relief is drawn without a warning.
    board.padStacks = [.init(innerSizeX:[],innerSizeY:[],innerShape:[],holeShape:1,slotLength:0,slotRotation:0,offsetX:[],offsetY:[],roundedRectangle:false,alternativeShape:[],cornerRadius:[],removed:[],entries:[])]
    var pad = board.pads[padID]!; pad.stack = 0; try? board.pads.update(padID,to:pad)
    scene = PCBScene(board,negativePlaneArtwork:true)
    if case let .pad(_,size,_,shape,corner) = scene.objects.first(where: { $0.layer == plane })?.geometry {
        #expect(size.x == 90_000 && shape == 9 && corner == 20_000)
    } else { Issue.record("missing square clearance") }
    board.planeRules[1] = .init(style:"Relief",expansion:10_000,airGap:10_000,conductorWidth:10_000,entries:4)
    scene = PCBScene(board,negativePlaneArtwork:true)
    let relief = scene.objects.filter { $0.layer == plane }.compactMap { if case let .polygon(rings,_) = $0.geometry { return rings[0] }; return nil }
    #expect(!relief.isEmpty && relief.contains { SceneTriangulation.contains(.init(x:0,y:40_000),in:$0) })
    #expect(!scene.issues.contains { $0.message.hasPrefix("Plane thermal") })
}

@Test func unsplitPlaneOwnerIsItsSavedLayerNetAndSingleLayerHolesAreProcessed() {
    var board = Board()
    let plane = PcbLayer(0x01010001)
    _ = board.layers.append(.init(layer:plane,name:"Plane",stackPosition:1,planeNetName:"GND"))
    let gnd = board.nets.append(.init(name:"GND")), other = board.nets.append(.init(name:"VCC"))
    board.planeRules = [.init(isClearance:true,clearance:20_000),.init(style:"Direct")]
    throughVia(&board,net:gnd,x:0)      // the plane's own net: direct, no aperture
    throughVia(&board,net:other,x:200_000)
    // A single-layer pad hole is drilled through the stack: its barrel meets the plane like any other.
    let template = throughVia(&board,net:gnd,x:400_000)
    var pad = board.pads[template]!
    pad.header.layer = PcbLayer(0x01000001)
    _ = board.pads.append(pad)
    pad.x = 600_000; pad.header.net = other
    _ = board.pads.append(pad)
    let apertures = PCBScene(board,negativePlaneArtwork:true).objects.filter { $0.layer == plane }.compactMap { $0.identity.pcb?.slot }.sorted()
    #expect(apertures == [1,4])
}

@Test func unknownSpanViaReachesEveryPlane() {
    var board = Board()
    let plane = PcbLayer(0x01010001)
    _ = board.layers.append(.init(layer:plane,name:"Plane",stackPosition:1,planeNetName:"GND"))
    let gnd = board.nets.append(.init(name:"GND")), other = board.nets.append(.init(name:"VCC"))
    board.planeRules = [.init(isClearance:true,clearance:20_000),.init(style:"Direct")]
    _ = board.vias.append(.init(header:.init(layer:PcbLayer(0x0103000F),net:other),x:0,y:0,diameter:100_000,holeSize:50_000,startLayer:PcbLayer(0x01000009),endLayer:PcbLayer(0x0100FFFF)))
    _ = gnd
    let apertures = PCBScene(board,negativePlaneArtwork:true).objects.filter { $0.layer == plane }.compactMap { $0.identity.pcb?.slot }
    #expect(apertures == [0])
}
