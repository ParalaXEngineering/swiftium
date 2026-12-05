import Testing
import SwiftiumModel
@testable import SwiftiumDerived

private func maskBoard(_ settings: PCBMaskSettings = .init()) -> Board {
    var board = Board()
    let shape = PadShape(shape:2,sizeX:1000,sizeY:600)
    _ = board.pads.append(Pad(header:.init(layer:PcbLayer(0x01000001)),designator:"1",x:0,y:0,
        top:shape,middle:shape,bottom:shape,holeSize:0,rotation:30,plated:true,stackMode:0,mask:settings))
    board.maskRules = [.init(paste:false,expansion:40),.init(paste:true,expansion:-20)]
    return board
}

@Test func maskRulesResolvePriorityManualOverrideAndUnknownScopes() throws {
    var board = maskBoard()
    board.maskRules.insert(.init(paste:false,name:"pad",scope:"IsPad",priority:1,expansion:70),at:0)
    board.maskRules[1].priority = 2
    func size(_ board:Board,_ layer:UInt32) throws -> ScenePoint {
        let object = try #require(PCBScene(board).objects.first { $0.layer.rawValue == layer })
        guard case let .pad(_,size,_,_,_) = object.geometry else { throw SceneTriangulationError.invalidContour }; return size
    }
    #expect(try size(board,0x0103000A) == .init(x:1140,y:740))
    #expect(try size(board,0x01030008) == .init(x:960,y:560))
    let id = board.pads.ids.first(where: { _ in true })!
    var pad = board.pads[id]!; pad.mask?.solderMode = 2; pad.mask?.solder = -100
    try board.pads.update(id,to:pad)
    #expect(try size(board,0x0103000A) == .init(x:800,y:400))
    board.maskRules[0].scope = "InNetClass('unknown')"
    #expect(try size(board,0x0103000A) == .init(x:800,y:400))
    // A rule whose scope is not parsed is skipped: the next matching rule applies, without an issue.
    pad.mask?.solderMode = 1; try board.pads.update(id,to:pad)
    #expect(try size(board,0x0103000A) == .init(x:1080,y:680))
    #expect(PCBScene(board).issues.allSatisfy { $0.message.hasPrefix("Prototype:") })
    board.maskRules[0].scope = "IsPad"; board.maskRules[0].expansion = nil // unsupported parameters: skipped too
    #expect(try size(board,0x0103000A) == .init(x:1080,y:680))
    // An unknown expansion mode takes the rule.
    pad.mask?.solderMode = 7; try board.pads.update(id,to:pad)
    #expect(try size(board,0x0103000A) == .init(x:1080,y:680))
}

@Test func maskSuppressionTentingAndHoleSemantics() throws {
    var board = maskBoard(.init(solder:50,paste:-500,solderMode:2,pasteMode:2,fromHole:true))
    let id = board.pads.ids.first(where: { _ in true })!
    var pad = board.pads[id]!; pad.holeSize = 100; try board.pads.update(id,to:pad)
    let scene = PCBScene(board)
    #expect(!scene.objects.contains { $0.layer.rawValue == 0x01030008 })
    let opening = try #require(scene.objects.first { $0.layer.rawValue == 0x0103000A })
    #expect(opening.holes.isEmpty)
    if case let .pad(_,size,_,shape,_) = opening.geometry { #expect(size == .init(x:200,y:200)); #expect(shape == 1) }
    else { Issue.record("Expected hole-derived opening") }
    pad.header.flags |= 0x20; try board.pads.update(id,to:pad)
    #expect(!PCBScene(board).objects.contains { $0.layer.rawValue == 0x0103000A })
}

@Test func maskScopeBooleanSubsetDoesNotInventMatches() {
    var board = Board()
    let net = board.nets.append(.init(name:"GND")), component = board.components.append(.init(layer:PcbLayer(1),x:0,y:0,rotation:0,designator:"J9",pattern:""))
    let header = PrimitiveHeader(layer:PcbLayer(1),net:net,component:component)
    #expect(PCBMaskScope.matches("(InNet('GND') and IsPad) or InComponent('MH1')",kind:.pads,header:header,board:board) == true)
    #expect(PCBMaskScope.matches("not IsVia and InComponent('J9')",kind:.pads,header:header,board:board) == true)
    #expect(PCBMaskScope.matches("Unknown()",kind:.pads,header:header,board:board) == nil)
    #expect(PCBMaskScope.matches("(All) trailing",kind:.pads,header:header,board:board) == nil)
}

@Test func viaMaskUsesBottomOverrideAndRespectsBlindSpan() throws {
    var board = Board()
    let top = PcbLayer(0x01000001), mid = PcbLayer(0x01000002), bottom = PcbLayer(0x0100FFFF)
    for (i,layer) in [top,mid,bottom].enumerated() { _ = board.layers.append(.init(layer:layer,name:"L\(i)",stackPosition:i)) }
    let id = board.vias.append(.init(header:.init(layer:PcbLayer(0x0103000F)),x:0,y:0,diameter:1000,holeSize:300,
        startLayer:top,endLayer:bottom,mask:.init(solder:40,solderMode:2,bottomSolder:80,linked:true)))
    let scene = PCBScene(board)
    for (layer,expected) in [(UInt32(0x0103000A),1080.0),(0x0103000B,1160)] {
        let object = try #require(scene.objects.first { $0.layer.rawValue == layer })
        if case let .pad(_,size,_,_,_) = object.geometry { #expect(size.x == expected) }
    }
    #expect(!scene.objects.contains { [0x01030008,0x01030009].contains($0.layer.rawValue) })
    // @241 clear with a different @242 (never saved in the corpus): the bottom takes the top value.
    var via = board.vias[id]!; via.mask?.linked = false; try board.vias.update(id,to:via)
    let unlinked = try #require(PCBScene(board).objects.first { $0.layer.rawValue == 0x0103000B })
    if case let .pad(_,size,_,_,_) = unlinked.geometry { #expect(size.x == 1080) } else { Issue.record("Expected a via opening") }
    via.mask?.linked = true; via.endLayer = mid; try board.vias.update(id,to:via)
    #expect(!PCBScene(board).objects.contains { $0.layer.rawValue == 0x0103000B })
}

@Test func maskFromPhysicalHoleSurvivesZeroOrRemovedOuterCopper() throws {
    for removed in [false,true] {
        for ruleDriven in [false,true] {
            var board = maskBoard(.init(solder:50,solderMode:ruleDriven ? 1 : 2,fromHole:!ruleDriven))
            board.maskRules[0].fromHole = ruleDriven; board.maskRules[0].expansion = 50
            let id = board.pads.ids.first(where: { _ in true })!
            var pad = board.pads[id]!; pad.holeSize = 100
            if removed {
                board.padStacks.append(.init(innerSizeX:[],innerSizeY:[],innerShape:[],holeShape:0,slotLength:0,
                    slotRotation:0,offsetX:[],offsetY:[],roundedRectangle:false,alternativeShape:[],cornerRadius:[],
                    removed:[true],entries:[]))
                pad.stack = 0
            } else { pad.top = .init(shape:1,sizeX:0,sizeY:0) }
            try board.pads.update(id,to:pad)
            let scene = PCBScene(board)
            #expect(!scene.objects.contains { $0.layer.rawValue == 0x01000001 })
            #expect(!scene.objects.contains { $0.layer.rawValue == 0x01030008 })
            let opening = try #require(scene.objects.first { $0.layer.rawValue == 0x0103000A })
            if case let .pad(center,size,_,shape,_) = opening.geometry {
                #expect(center == .init(x:0,y:0)); #expect(size == .init(x:200,y:200)); #expect(shape == 1)
            } else { Issue.record("Expected physical-hole opening") }
            pad.header.flags |= 0x20; try board.pads.update(id,to:pad)
            #expect(!PCBScene(board).objects.contains { $0.layer.rawValue == 0x0103000A })
        }
    }
}

import AltiumFormats
import Foundation
import SwiftiumTestSupport

@Test func openRexPhysicalHolePathDoesNotAddOpeningsForNonzeroLands() async throws {
    let url = Corpus.refs.appending(path:"imx6rex_openrex_v1i1/source/OpenRex_V1I1_PCB.PcbDoc")
    guard FileManager.default.fileExists(atPath:url.path) else {
        try Test.cancel("Optional OpenRex V1I1 reference absent under SWIFTIUM_REFS")
    }
    let document = try await PcbDocument(contentsOf:url)
    var board = document.board
    // Zero lands now have their own mask candidates and refusals; this regression isolates the older hole-edge path.
    for id in Array(board.pads.ids) {
        let pad = board.pads[id]!
        if [pad.top,pad.middle,pad.bottom].allSatisfy({ $0.sizeX == 0 && $0.sizeY == 0 }) { try board.pads.remove(id) }
    }
    var issues: [SceneIssue] = []
    let added = PCBSceneBuilder.maskObjects(board,copper:[],issues:&issues)
    #expect(added.isEmpty)
    #expect(issues.isEmpty)
}

/// Editor-ux G2: without rules the Settings defaults open the mask; a pad with a hole gets no paste opening.
@Test func maskDefaultsOpenRulelessPadsAndHolesTakeNoPaste() throws {
    var board = maskBoard(); board.maskRules = []
    #expect(!PCBScene(board).objects.contains { $0.layer.rawValue == 0x0103000A })
    let drawn = PCBScene(board.withMaskDefaults(solder: 40_000, paste: 0))
    let solder = try #require(drawn.objects.first { $0.layer.rawValue == 0x0103000A })
    if case let .pad(_,size,_,_,_) = solder.geometry { #expect(size == .init(x: 81_000, y: 80_600)) } else { Issue.record("Expected a pad opening") }
    #expect(drawn.objects.contains { $0.layer.rawValue == 0x01030008 })
    let id = board.pads.ids.first(where: { _ in true })!
    var pad = board.pads[id]!; pad.holeSize = 100; try board.pads.update(id, to: pad)
    #expect(!PCBScene(board.withMaskDefaults(solder: 40_000, paste: 0)).objects.contains { $0.layer.rawValue == 0x01030008 })
    // The floating pad of a placement shows the opening it gets once placed.
    pad.holeSize = 0
    var footprint = Board().withMaskDefaults(solder: 40_000, paste: 0)
    let preview = try LibraryScene.preview(.pad(pad), kind: .pcb, footprint: footprint)
    let floating = try #require(preview.objects.first { $0.layer.rawValue == 0x0103000A })
    if case let .pad(_,size,_,_,_) = floating.geometry { #expect(size == .init(x: 81_000, y: 80_600)) } else { Issue.record("Expected a pad opening") }
    // A footprint whose stack lists only Top: a floating Multi-Layer pad gets no bottom opening, as once placed.
    footprint.layers.append(BoardLayer(layer: PcbLayer(0x0100_0001), name: "Top", stackPosition: 0))
    pad.header.layer = PcbLayer(0x0103_000F); pad.holeSize = 100
    let multi = try LibraryScene.preview(.pad(pad), kind: .pcb, footprint: footprint).objects.map(\.layer.rawValue)
    #expect(multi.contains(0x0103000A) && !multi.contains(0x0103000B))
}

@Test func resolvedPadShapeUsesTheTopSlotOfMixedStacks() {
    let pad = Pad(header:.init(layer:PcbLayer(0x01000001)),designator:"1",x:0,y:0,top:.init(shape:1,sizeX:100,sizeY:100),middle:.init(shape:1,sizeX:100,sizeY:100),bottom:.init(shape:1,sizeX:100,sizeY:100),holeSize:0,rotation:0,plated:true,stackMode:0)
    func stack(_ alt: [UInt8], _ radius: [UInt8], rounded: Bool) -> PadStack {
        .init(innerSizeX:[],innerSizeY:[],innerShape:[],holeShape:0,slotLength:0,slotRotation:0,offsetX:[],offsetY:[],roundedRectangle:rounded,alternativeShape:alt,cornerRadius:radius,removed:[],entries:[])
    }
    let top = PcbLayer(0x01000001), bottom = PcbLayer(0x0100FFFF)
    func shape(_ s: PadStack) -> UInt8? { resolvedPadShape(pad, stack: s, slot: 0, layer: top, top: top, bottom: bottom)?.shape.shape }
    var roundBottomOnly = [UInt8](repeating: 0, count: 32), radii = roundBottomOnly
    radii[31] = 25
    #expect(shape(stack(roundBottomOnly, radii, rounded: true)) == 1)
    roundBottomOnly[0] = 9; radii[0] = 25
    #expect(shape(stack(roundBottomOnly, radii, rounded: true)) == 9)
    #expect(resolvedPadShape(pad, stack: nil, slot: 0, layer: top, top: top, bottom: bottom)?.shape.shape == 1)
    // B55: without the @531 flag the per-layer bytes are defaults (alt 1, radius 0): a rectangular pad stays rectangular.
    var rect = pad; rect.top = .init(shape:2,sizeX:100,sizeY:100)
    let defaults = stack([UInt8](repeating: 1, count: 32), [UInt8](repeating: 50, count: 32), rounded: false)
    let resolved = resolvedPadShape(rect, stack: defaults, slot: 0, layer: top, top: top, bottom: bottom)
    #expect(resolved?.shape.shape == 2 && resolved?.radius == 0)
}

@Suite struct PCBMaskTests {
    @Test func platedZeroLandUsesSolderRuleInsteadOfHoleOrManualCache() throws {
        var board = maskBoard(.init(solder: 123, solderMode: 1))
        board.layers.append(BoardLayer(layer: PcbLayer(0x01000001), name: "Top", stackPosition: 0))
        board.layers.append(BoardLayer(layer: PcbLayer(0x0100FFFF), name: "Bottom", stackPosition: 1))
        board.maskRules[0].expansion = 40_000
        let id = board.pads.ids.first(where: { _ in true })!
        var pad = board.pads[id]!
        pad.header.layer = PcbLayer(0x0103000F)
        pad.top = .init(shape: 1, sizeX: 0, sizeY: 0); pad.middle = pad.top; pad.bottom = pad.top
        pad.holeSize = 787_402
        func openings() -> [PCBSceneObject] {
            PCBScene(board).objects.filter { [0x0103000A, 0x0103000B].contains($0.layer.rawValue) }
        }
        for hole in [Int64(787_402), 3_346_457] {
            pad.holeSize = hole; try board.pads.update(id, to: pad)
            let masks = openings()
            #expect(masks.count == 2)
            for mask in masks {
                if case let .pad(center, size, _, shape, _) = mask.geometry {
                    #expect(center == .init(x: 0, y: 0)); #expect(size == .init(x: 80_000, y: 80_000)); #expect(shape == 1)
                } else { Issue.record("Expected round zero-land solder opening") }
            }
        }
        board.padStacks.append(.init(innerSizeX: [], innerSizeY: [], innerShape: [], holeShape: 2,
            slotLength: 2_322_835, slotRotation: 0, offsetX: [], offsetY: [], roundedRectangle: false,
            alternativeShape: [], cornerRadius: [], removed: [], entries: []))
        pad.stack = 0; pad.holeSize = 1_299_213; try board.pads.update(id, to: pad)
        #expect(openings().count == 2)
        for opening in openings() {
            if case let .pad(_, size, _, shape, _) = opening.geometry { #expect(size == .init(x: 80_000, y: 80_000)); #expect(shape == 1) }
        }
        // Shape overrides, offsets or removed lands: the opening is the drawn land (or land 0) + 2 x expansion.
        board.padStacks[0].entries = [PcbLayer(0x01000001), PcbLayer(0x0100FFFF)].map {
            .init(layer: $0, shape: 1, sizeX: 1000, sizeY: 1000, cornerRadius: 0)
        }
        #expect(openings().count == 2)
        #expect(PCBScene(board).issues.allSatisfy { $0.message.hasPrefix("Prototype:") })
        // Non-plated, 0 x 0 land, mask from the hole: the hole + 2 x expansion.
        pad.plated = false; pad.mask?.fromHole = true; try board.pads.update(id, to: pad)
        #expect(openings().count == 2)
        for opening in openings() {
            if case let .pad(_, size, _, shape, _) = opening.geometry { #expect(size == .init(x: 2_402_835, y: 1_379_213) && shape == 1) }
        }
        pad.plated = true; pad.mask?.fromHole = false; try board.pads.update(id, to: pad)
        board.padStacks[0].entries = []
        pad.header.flags |= 0x20; try board.pads.update(id, to: pad)
        #expect(openings().map(\.layer.rawValue) == [0x0103000B])
        pad.header.flags = 0
        // B93, OpenRex: positive Manual (J16) and non-plated Rule (J15) zero lands open land 0 + 2 x expansion, without a warning.
        func sizes() -> [ScenePoint] { openings().compactMap { if case let .pad(_, size, _, _, _) = $0.geometry { size } else { nil } } }
        func quiet() -> Bool { PCBScene(board).issues.allSatisfy { $0.message.hasPrefix("Prototype:") } }
        pad.mask?.solderMode = 2; try board.pads.update(id, to: pad)
        #expect(sizes() == [.init(x: 246, y: 246), .init(x: 246, y: 246)] && quiet())
        let fabrication = try PCBFabrication(board: board, outline: GerberTests.outline, origin: .init(x: 0, y: 0), name: "B93")
        #expect(!fabrication.warnings.contains { $0.contains("Zero-land") || $0.contains("opening") })
        pad.mask?.solder = 0; try board.pads.update(id, to: pad)
        #expect(openings().isEmpty && quiet()) // land 0 + 0 collapses
        pad.mask?.solder = 123; pad.mask?.solderMode = 1; pad.plated = false; try board.pads.update(id, to: pad)
        #expect(sizes() == [.init(x: 80_000, y: 80_000), .init(x: 80_000, y: 80_000)] && quiet())
        // Rounded-rectangle stacks (alternative shape 9 everywhere) flash a pad-rotated square, as OpenRex's ROUNDEDRECT radius 0.
        board.padStacks[0].roundedRectangle = true
        board.padStacks[0].alternativeShape = .init(repeating: 9, count: 32); board.padStacks[0].cornerRadius = .init(repeating: 70, count: 32)
        for opening in openings() {
            if case let .pad(_, size, rotation, shape, _) = opening.geometry { #expect(size == .init(x: 80_000, y: 80_000) && shape == 2 && rotation == 30) }
        }
        #expect(openings().count == 2 && quiet()) // J15: non-plated Rule, 70 %
        board.padStacks[0].cornerRadius[0] = 50
        pad.plated = true; pad.mask?.solderMode = 2; try board.pads.update(id, to: pad)
        #expect(openings().count == 2 && quiet()) // J16: plated Manual
        // Mixed alternative shapes: the round land 0 + 2 x expansion.
        pad.mask?.solderMode = 1; pad.plated = false; try board.pads.update(id, to: pad)
        board.padStacks[0].alternativeShape[31] = 1
        for opening in openings() {
            if case let .pad(_, size, _, shape, _) = opening.geometry { #expect(size == .init(x: 80_000, y: 80_000) && shape == 1) }
        }
        #expect(openings().count == 2 && quiet())
        board.padStacks[0].roundedRectangle = false
        pad.plated = true; try board.pads.update(id, to: pad)
        // No parsed solder rule matches: nothing is drawn, with one warning naming the pad.
        board.maskRules[0].scope = "UnknownScope"
        #expect(openings().isEmpty)
        #expect(PCBScene(board).issues.map(\.message).contains("Solder opening not drawn: \(PrimitiveRef(.pads, id.slot))"))
        board.maskRules[0].scope = "All"
        // Einsy: a negative Manual expansion closes the zero land; any negative value collapses it.
        pad.stack = nil; pad.mask?.solderMode = 2
        for plated in [false, true] {
            pad.plated = plated; pad.mask?.solder = plated ? -200_000 : -1_120_000
            pad.holeSize = plated ? 150_000 : 1_181_102
            for solder in [pad.mask!.solder, -1] {
                pad.mask?.solder = solder; try board.pads.update(id, to: pad)
                #expect(openings().isEmpty)
                var issues: [SceneIssue] = []
                #expect(PCBSceneBuilder.maskObjects(board, copper: [], issues: &issues).isEmpty)
                #expect(issues.isEmpty)
            }
        }
    }

    /// A pad tented on a side has no custom solder opening there either (the other side keeps its own).
    @Test func tentedPadHasNoCustomSolderOpeningOnItsTentedSide() throws {
        var board = maskBoard(.init(solder: -999_989_999, solderMode: 2))
        board.customMaskShapes[0] = [0x0103000A, 0x0103000B].map { .init(layer: PcbLayer($0), shape: 1, sizeX: 680, sizeY: 680, cornerRadius: 0) }
        let id = board.pads.ids.first(where: { _ in true })!
        var pad = board.pads[id]!; pad.header.layer = PcbLayer(0x0103000F); try board.pads.update(id, to: pad)
        func layers() -> Set<UInt32> { Set(PCBScene(board).objects.map(\.layer.rawValue).filter { $0 >> 8 == 0x010300 }) }
        #expect(layers().isSuperset(of: [0x0103000A, 0x0103000B]))
        pad.header.flags |= 0x20; try board.pads.update(id, to: pad) // top tented
        #expect(!layers().contains(0x0103000A) && layers().contains(0x0103000B))
        pad.header.flags = 0x40; try board.pads.update(id, to: pad) // bottom tented
        #expect(layers().contains(0x0103000A) && !layers().contains(0x0103000B))
    }

    @Test func customPasteReplacesExpansionAndValidatesStackRepeats() throws {
        for (shape, percent) in [(UInt8(1), UInt8(0)), (9, 50), (9, 100)] {
            var board = maskBoard(.init(paste: -999_989_999, pasteMode: 2))
            let custom = PadStackEntry(layer: PcbLayer(0x01030008), shape: shape, sizeX: 600, sizeY: 2000, cornerRadius: percent)
            board.customMaskShapes[0] = [custom]
            board.padStacks = [.init(innerSizeX: [], innerSizeY: [], innerShape: [], holeShape: 0, slotLength: 0, slotRotation: 0,
                offsetX: [], offsetY: [], roundedRectangle: false, alternativeShape: [], cornerRadius: [], removed: [], entries: [custom])]
            let id = board.pads.ids.first(where: { _ in true })!
            var pad = board.pads[id]!; pad.stack = 0; try board.pads.update(id, to: pad)
            let scene = PCBScene(board)
            #expect(scene.issues.allSatisfy { $0.message.hasPrefix("Prototype:") }, "\(scene.issues)")
            let paste = scene.objects.filter { $0.layer.rawValue == 0x01030008 }
            #expect(paste.count == 1)
            if case let .pad(center, size, rotation, form, corner) = try #require(paste.first).geometry {
                #expect(center == .init(x: 0, y: 0) && size == .init(x: 600, y: 2000))
                #expect(rotation == 30 && form == shape && corner == 3 * Double(percent))
            } else { Issue.record("Expected custom pad geometry") }
            // A stack entry differing from CustomMaskShapes: the CustomMaskShapes entry is drawn.
            board.padStacks[0].entries[0].sizeX += 1
            #expect(PCBScene(board).objects.filter { $0.layer.rawValue == 0x01030008 }.count == 1)
            #expect(PCBScene(board).issues.allSatisfy { $0.message.hasPrefix("Prototype:") })
            board.padStacks[0].entries = []
            // An entry with a zero dimension opens nothing.
            for (x, y) in [(Int64(0), Int64(2000)), (600, 0), (0, 0)] {
                board.customMaskShapes[0]![0].sizeX = x; board.customMaskShapes[0]![0].sizeY = y
                #expect(!PCBScene(board).objects.contains { $0.layer.rawValue == 0x01030008 })
                #expect(PCBScene(board).issues.allSatisfy { $0.message.hasPrefix("Prototype:") })
            }
            // A solder entry stays dormant in Rule mode and replaces the expansion in custom mode (FBUNNY's bunny ROUND).
            board.customMaskShapes[0]![0] = .init(layer: PcbLayer(0x0103000A), shape: 1, sizeX: 680, sizeY: 680, cornerRadius: 0)
            let dormant = try #require(PCBScene(board).objects.first { $0.layer.rawValue == 0x0103000A })
            if case let .pad(_, size, _, _, _) = dormant.geometry { #expect(size == .init(x: 1080, y: 680)) } else { Issue.record("Expected a pad opening") }
            pad.mask?.solderMode = 2; pad.mask?.solder = -999_990_000
            try board.pads.update(id, to: pad)
            let solder = PCBScene(board).objects.filter { $0.layer.rawValue == 0x0103000A }
            #expect(solder.map(\.geometry) == [.pad(center: .init(x: 0, y: 0), size: .init(x: 680, y: 680), rotation: 30, shape: 1, cornerRadius: 0)])
            #expect(PCBScene(board).issues.allSatisfy { $0.message.hasPrefix("Prototype:") })
        }
    }

    /// The custom-paste sentinel without a paste entry is a huge negative expansion: no paste opening, no warning.
    @Test func customPasteSentinelWithoutPasteEntryOpensNoPaste() throws {
        for layer: UInt32 in [0x01000001, 0x0100FFFF, 0x0103000F] {
            var board = maskBoard(.init(paste: -999_990_000, pasteMode: 2))
            let id = try #require(board.pads.ids.first(where: { _ in true }))
            var pad = board.pads[id]!
            pad.header.layer = PcbLayer(layer)
            try board.pads.update(id, to: pad)
            for entries: [PadStackEntry] in [[], [.init(layer: PcbLayer(0x0103000A), shape: 1, sizeX: 680, sizeY: 680, cornerRadius: 0)]] {
                board.customMaskShapes[id.slot] = entries
                let scene = PCBScene(board)
                #expect(!scene.objects.contains { [0x01030008, 0x01030009].contains($0.layer.rawValue) })
                #expect(scene.issues.allSatisfy { $0.message.hasPrefix("Prototype:") })
            }
        }
    }

    @Test func tiTablelessSentinelSuppressesOnlyOrdinaryPaste() throws {
        for side: UInt32 in [0x01000001, 0x0100FFFF] {
            var board = maskBoard(.init(solder: 20_000, paste: -999_990_000, solderMode: 2, pasteMode: 2))
            let id = try #require(board.pads.ids.first(where: { _ in true }))
            var pad = board.pads[id]!
            pad.header.layer = PcbLayer(side)
            try board.pads.update(id, to: pad)
            let paste = PcbLayer(side == 0x01000001 ? 0x01030008 : 0x01030009)
            _ = board.fills.append(.init(header: .init(layer: paste), x1: -100, y1: -100, x2: 100, y2: 100, rotation: 0))
            let scene = PCBScene(board, artwork: true)
            #expect(!scene.issues.contains { $0.message.contains("Custom paste sentinel") })
            #expect(scene.objects.filter { $0.layer == paste }.map(\.identity.kind) == [.fills])
            var issues: [SceneIssue] = []
            #expect(PCBSceneBuilder.maskObjects(board, copper: [], issues: &issues).isEmpty)
            #expect(issues.isEmpty)
            board.padStacks = [.init(innerSizeX: [], innerSizeY: [], innerShape: [], holeShape: 0, slotLength: 0, slotRotation: 0,
                offsetX: [0], offsetY: [0], roundedRectangle: false, alternativeShape: [], cornerRadius: [],
                removed: [false, true, true, true, true] + Array(repeating: false, count: 27),
                entries: [.init(layer: PcbLayer(0x01800004), shape: pad.top.shape, sizeX: pad.top.sizeX, sizeY: pad.top.sizeY, cornerRadius: 50)])]
            pad.stack = 0
            try board.pads.update(id, to: pad)
            func suppressed(_ board: Board) -> Bool {
                let scene = PCBScene(board)
                return !scene.objects.contains { $0.layer == paste && $0.identity.kind == .pads } && !scene.issues.contains { $0.message.contains("Paste") }
            }
            #expect(suppressed(board))
            // Any stack or pad variant: the sentinel suppresses the pad's paste.
            for change in 0..<6 {
                var unsupported = board
                switch change {
                case 0: unsupported.padStacks[0].offsetX[0] = 1
                case 1: unsupported.padStacks[0].offsetY[0] = 1
                case 2: unsupported.padStacks[0].removed[side == 0x01000001 ? 0 : 31] = true
                case 3: unsupported.padStacks[0].roundedRectangle = true
                case 4: unsupported.padStacks[0].entries[0].sizeX += 1
                default: unsupported.padStacks[0].entries.append(.init(layer: PcbLayer(0x01000002), shape: 1, sizeX: 100, sizeY: 100, cornerRadius: 0))
                }
                #expect(suppressed(unsupported), "\(change)")
            }
            for change in 0..<4 {
                var unsupported = board
                var row = pad
                switch change {
                case 0: row.mask?.paste = -999_989_999
                case 1: row.stackMode = 2
                case 2: row.holeSize = 100
                default: row.header.layer = PcbLayer(0x0103000F)
                }
                try unsupported.pads.update(id, to: row)
                #expect(suppressed(unsupported), "\(change)")
            }
        }
    }

    @Test func dormantCustomMetadataDoesNotOverrideOrdinaryMasks() throws {
        for mode: UInt8 in [1, 2] {
            var board = maskBoard(.init(solder: 0, paste: 0, solderMode: mode, pasteMode: mode))
            board.maskRules = [.init(paste: false, name: "Solder", priority: 1, expansion: 0), .init(paste: true, name: "Paste", priority: 1, expansion: 0)]
            let layers: [UInt32] = [0x01030008, 0x01030009, 0x0103000A, 0x0103000B]
            board.customMaskShapes[0] = layers.map { .init(layer: PcbLayer($0), shape: 1, sizeX: 680_000, sizeY: 680_000, cornerRadius: 0) }
            board.padStacks = [.init(innerSizeX: [], innerSizeY: [], innerShape: [], holeShape: 0, slotLength: 0, slotRotation: 0,
                offsetX: [], offsetY: [], roundedRectangle: false, alternativeShape: [], cornerRadius: [], removed: [], entries: board.customMaskShapes[0]!.map {
                    var row = $0; row.cornerRadius = 50; return row
                })]
            let id = board.pads.ids.first(where: { _ in true })!
            var pad = board.pads[id]!; pad.stack = 0; try board.pads.update(id, to: pad)
            let scene = PCBScene(board)
            #expect(!scene.issues.contains { $0.message.contains("Custom") })
            #expect(scene.objects.filter { [0x01030008, 0x0103000A].contains($0.layer.rawValue) }.count == 2)
            // A Rule cache equal to the sentinel remains dormant; Manual sentinel activates empty opposite-side paste.
            pad.mask?.paste = -999_990_000; try board.pads.update(id, to: pad)
            if mode == 1 { #expect(PCBScene(board).objects.contains { $0.layer.rawValue == 0x01030008 }) }
            pad.mask?.pasteMode = 2; try board.pads.update(id, to: pad)
            board.padStacks[0].entries = []
            board.customMaskShapes[0] = [.init(layer: PcbLayer(0x01030009), shape: 1, sizeX: 0, sizeY: 0, cornerRadius: 0)]
            #expect(!PCBScene(board).objects.contains { [0x01030008, 0x01030009].contains($0.layer.rawValue) })
            #expect(!PCBScene(board).issues.contains { $0.message.contains("Custom") })
        }
    }

    /// B84: a Rule-mode through-hole pad with dormant custom metadata opens the saved rule, viewer and export alike, without a warning.
    @Test func complexThroughHoleSolderUsesSavedRuleDespiteDormantCustomShapes() throws {
        for matchingNativeCase in [true, false] {
            var board = Board()
            board.maskRules = [.init(paste: false, name: "Solder", priority: 1, expansion: 40_000)]
            let entries: [PadStackEntry] = [0x0103000A, 0x0103000B].map {
                .init(layer: PcbLayer($0), shape: 1, sizeX: 680_000, sizeY: 680_000, cornerRadius: 50)
            }
            board.padStacks = [.init(innerSizeX: [], innerSizeY: [], innerShape: [], holeShape: 0, slotLength: 0, slotRotation: 0,
                offsetX: [], offsetY: [], roundedRectangle: false, alternativeShape: [], cornerRadius: [], removed: [], entries: entries)]
            let shape = PadShape(shape: 1, sizeX: matchingNativeCase ? 240_000 : 250_000, sizeY: 240_000)
            for slot in 0..<4 {
                let id = board.pads.append(.init(header: .init(layer: PcbLayer(0x0103000F)), designator: "SCREW", x: Int64(slot) * 400_000 + 200_000, y: 500_000,
                    top: shape, middle: shape, bottom: shape, holeSize: 100_000, rotation: 0, plated: true, stackMode: 2, stack: 0,
                    mask: .init(solder: 40_000, paste: 40_000, solderMode: 1, pasteMode: 1)))
                if slot != 2 { board.customMaskShapes[id.slot] = entries.map { var entry = $0; entry.cornerRadius = 0; return entry } }
            }
            let scene = PCBScene(board)
            #expect(scene.issues.allSatisfy { $0.message.hasPrefix("Prototype:") }, "\(scene.issues)")
            let openings = scene.objects.filter { [0x0103000A, 0x0103000B].contains($0.layer.rawValue) }
            #expect(openings.count == 8)
            for opening in openings {
                guard case let .pad(_, size, _, form, _) = opening.geometry else { Issue.record("Expected solder pad"); continue }
                #expect(size == .init(x: matchingNativeCase ? 320_000 : 330_000, y: 320_000))
                #expect(form == 1)
            }
            let output = try PCBFabrication(board: board, outline: GerberTests.outline, origin: .init(x: 0, y: 0), name: "B84")
            #expect(!output.warnings.contains { $0.contains("B84") || $0.contains("opening") })
            if matchingNativeCase {
                for side in ["TopMask", "BottomMask"] {
                    let film = String(decoding: try #require(output.files.first { $0.name == "B84-\(side).gbr" }).data, as: UTF8.self)
                    #expect(film.contains("C,0.8128"))
                    #expect(!film.contains("C,0.7112"))
                }
            }
        }
    }

    @Test func primitiveTrackAndSuppressedArcFollowNativeWidths() throws {
        var board = Board()
        _ = board.tracks.append(.init(header: .init(layer: PcbLayer(0x01000001)), startX: 0, startY: 0, endX: 1000, endY: 0, width: 150))
        _ = board.tracks.append(.init(header: .init(layer: PcbLayer(0x0100FFFF)), startX: 0, startY: 1000, endX: 1000, endY: 1000, width: 150))
        _ = board.arcs.append(.init(header: .init(layer: PcbLayer(0x01000001)), centerX: 0, centerY: 0, radius: 500, startAngle: 0, endAngle: 90, width: 100))
        board.primitiveMasks = ["Track": [0: .init(solder: .manual(30)), 1: .init(solder: .manual(30))], "Arc": [0: .init(paste: .manual(-1000))]]
        let scene = PCBScene(board)
        #expect(scene.issues.allSatisfy { $0.message.hasPrefix("Prototype:") }, "\(scene.issues)")
        let openings = scene.objects.filter { [0x0103000A, 0x0103000B].contains($0.layer.rawValue) }
        #expect(openings.count == 2)
        for object in openings {
            if case let .track(_, _, width) = object.geometry { #expect(width == 210) }
            else { Issue.record("Expected expanded track") }
        }
        #expect(!scene.objects.contains { $0.layer.rawValue == 0x01030008 })
        // Paste Rule takes the paste rule; without one the opening is not drawn and named.
        board.primitiveMasks["Track"]![0]!.paste = .rule
        #expect(PCBScene(board).issues.map(\.message).contains("Paste opening not drawn: Track(0)"))
        board.maskRules = [.init(paste: true, expansion: 10)]
        let pasted = try #require(PCBScene(board).objects.first { $0.layer.rawValue == 0x01030008 })
        if case let .track(_, _, width) = pasted.geometry { #expect(width == 170) } else { Issue.record("Expected expanded track") }
        // A positive arc expansion draws width + 2e; zero-width sources are not drawn, nor are their openings.
        board.primitiveMasks["Arc"]![0]!.paste = .manual(100)
        #expect(PCBScene(board).objects.contains { if case let .arc(_, _, _, _, width) = $0.geometry { $0.layer.rawValue == 0x01030008 && width == 300 } else { false } })
        let trackID = board.tracks.ids.first(where: { $0.slot == 0 })!
        var track = board.tracks[trackID]!; track.width = 0; try board.tracks.update(trackID, to: track)
        let arcID = board.arcs.ids.first(where: { _ in true })!
        var arc = board.arcs[arcID]!; arc.width = 0; try board.arcs.update(arcID, to: arc)
        let messages = PCBScene(board).issues.map(\.message)
        #expect(messages.contains("Solder opening not drawn: Track(0)") && messages.contains("Paste opening not drawn: Track(0), Arc(0)"), "\(messages)")
        // A fill grows like a land; a negative track expansion narrows it.
        _ = board.fills.append(.init(header: .init(layer: PcbLayer(0x01000001)), x1: 0, y1: 0, x2: 100, y2: 50, rotation: 0))
        board.primitiveMasks["Fill"] = [0: .init(solder: .manual(5))]
        board.primitiveMasks["Track"]![1]!.solder = .manual(-50)
        let grown = PCBScene(board).objects
        #expect(grown.contains { $0.identity == .pcb(.init(.fills, 0)) && $0.layer.rawValue == 0x0103000A && $0.geometry == .pad(center: .init(x: 50, y: 25), size: .init(x: 110, y: 60), rotation: 0, shape: 2, cornerRadius: 0) })
        #expect(grown.contains { if case let .track(_, _, width) = $0.geometry { $0.layer.rawValue == 0x0103000B && width == 50 } else { false } })
    }

    @Test func regionRuleGrowthIsUnionOfContourAndRoundEdges() throws {
        var board = Board()
        let vertices: [ShapeVertex] = [.init(x: 0, y: 0), .init(x: 1000, y: 0), .init(x: 1000, y: 1000), .init(x: 0, y: 1000)]
        let contour = board.contours.append(outline: vertices.map { ContourPoint(x: $0.x, y: $0.y) })
        let outline = board.shapeOutlines.append(vertices + [vertices[0]])
        let header = PrimitiveHeader(layer: PcbLayer(0x01000001))
        _ = board.regions.append(.init(header: header, kind: 0, contours: contour, layerByte: 1))
        _ = board.shapeBasedRegions.append(.init(header: header, kind: 0, outline: outline, holes: 0..<0, layerByte: 1))
        board.maskRules = [.init(paste: false, expansion: 50)]
        board.primitiveMasks = ["Region": [0: .init(solder: .rule)]]
        let ring: [ScenePoint] = [.init(x: 0, y: 0), .init(x: 1000, y: 0), .init(x: 1000, y: 1000), .init(x: 0, y: 1000)]
        let copper = PCBSceneObject(identity: .init(.shapeBasedRegions, 0), layer: PcbLayer(0x01000001), geometry: .polygon(contours: [ring], mesh: try SceneTriangulation.triangulate([ring])))
        var issues: [SceneIssue] = []
        func resolved() -> [PCBSceneObject] { PCBSceneBuilder.maskObjects(board, copper: [copper], issues: &issues) }
        let objects = resolved()
        #expect(issues.isEmpty && objects.count == 5)
        #expect(objects.allSatisfy { $0.layer.rawValue == 0x0103000A })
        #expect(objects.filter { if case let .track(_, _, width) = $0.geometry { return width == 100 }; return false }.count == 4)
        board.primitiveMasks["Region"]![0]!.solder = .manual(0)
        #expect(resolved().count == 1)
        // A negative expansion shrinks the region (paste too); one that consumes it opens nothing.
        board.primitiveMasks["Region"]![0]! = .init(solder: .manual(-100), paste: .manual(-100))
        let shrunk = resolved()
        #expect(issues.isEmpty && shrunk.map(\.layer.rawValue) == [0x0103000A, 0x01030008])
        for object in shrunk {
            guard case let .polygon(contours, _) = object.geometry else { Issue.record("Expected a polygon"); continue }
            let xs = contours.flatMap { $0.map(\.x) }, ys = contours.flatMap { $0.map(\.y) }
            #expect(contours.count == 1 && xs.min() == 100 && xs.max() == 900 && ys.min() == 100 && ys.max() == 900, "\(contours)")
        }
        board.primitiveMasks["Region"]![0]! = .init(solder: .manual(-600))
        #expect(resolved().isEmpty && issues.isEmpty)
        // Holes: the outline grows and the hole shrinks by the same band.
        let rings = [ring, [ScenePoint(x: 400, y: 400), .init(x: 400, y: 600), .init(x: 600, y: 600), .init(x: 600, y: 400)]]
        let holed = PCBSceneObject(identity: .init(.regions, 0), layer: PcbLayer(0x01000001), geometry: .polygon(contours: rings, mesh: try SceneTriangulation.triangulate(rings)))
        board.primitiveMasks["Region"]![0]! = .init(solder: .manual(50))
        #expect(PCBSceneBuilder.maskObjects(board, copper: [holed], issues: &issues).count == 9 && issues.isEmpty)
        // A kind-2 region is not drawn (PCBSceneBuilder), so neither is its opening.
        let id = board.regions.ids.first(where: { _ in true })!
        var region = board.regions[id]!; region.kind = 2; try board.regions.update(id, to: region)
        #expect(!PCBScene(board).objects.contains { $0.layer.rawValue == 0x0103000A })
        board.primitiveMasks = [:]; issues = []
        #expect(resolved().isEmpty && issues.isEmpty)
    }

    /// A ShapeBasedRegions6 twin that does not match its Regions6 record is not the mask's source: the opening follows Regions6.
    @Test func regionMaskFollowsRegions6WhenTwinsDiverge() throws {
        let points: [ContourPoint] = [.init(x: 0, y: 0), .init(x: 1000, y: 0), .init(x: 1000, y: 1000), .init(x: 0, y: 1000)]
        for difference in ["none", "reverse", "fraction", "layer", "flags", "net", "kind", "shift", "curve", "gap", "missingPlain"] {
            var board = Board()
            let header = PrimitiveHeader(layer: PcbLayer(0x01000001))
            let contours = board.contours.append(outline: points)
            if difference == "missingPlain" { board.regions.skipSlot() }
            else { _ = board.regions.append(.init(header: header, kind: 0, contours: contours)) }
            var vertices = points.map { ShapeVertex(x: $0.x.whole, y: $0.y.whole) }
            if difference == "reverse" { vertices = Array(vertices.reversed()); vertices.append(vertices.removeFirst()) }
            if difference == "fraction" { vertices[0].x += 1 }
            if difference == "shift" { vertices[0].x += 2 }
            if difference == "curve" { vertices[1].isArc = true }
            let outline = board.shapeOutlines.append(vertices + [vertices[0]])
            var twinHeader = header
            if difference == "layer" { twinHeader.layer = PcbLayer(0x0100FFFF) }
            if difference == "flags" { twinHeader.flags = 0x20 }
            if difference == "net" { twinHeader.net = board.nets.append(.init(name: "different")) }
            if difference == "gap" { board.shapeBasedRegions.skipSlot() }
            _ = board.shapeBasedRegions.append(.init(header: twinHeader, kind: difference == "kind" ? 1 : 0, outline: outline, holes: 0..<0))
            board.primitiveMasks = ["Region": [0: .init(solder: .manual(50))]]
            let scene = PCBScene(board)
            #expect(!scene.issues.contains { $0.message.contains("opening") }, "\(difference)")
            let openings = scene.objects.filter { [0x0103000A, 0x0103000B].contains($0.layer.rawValue) }
            // The region and its four 2e-wide edge bands, on the Regions6 record's side.
            #expect(openings.map(\.layer.rawValue) == (["missingPlain", "kind"].contains(difference) ? [] : Array(repeating: 0x0103000A, count: 5)), "\(difference)")
            if let opening = openings.first, case let .polygon(contours, _) = opening.geometry, difference != "fraction" { // a matched twin within a tick is drawn as saved
                #expect(contours.flatMap { $0 }.allSatisfy { [0, 1000].contains($0.x) && [0, 1000].contains($0.y) }, "\(difference)")
            }
        }
    }

    @Test func alternativeRectangleIgnoresSavedRadiusForCopperAndSolder() throws {
        var board = maskBoard(.init(solder: 50, paste: 0, solderMode: 2, pasteMode: 2))
        board.padStacks = [.init(innerSizeX: [], innerSizeY: [], innerShape: [], holeShape: 0, slotLength: 0, slotRotation: 0,
            offsetX: [], offsetY: [], roundedRectangle: true, alternativeShape: [2], cornerRadius: [50], removed: [], entries: [])]
        let id = board.pads.ids.first(where: { _ in true })!
        var pad = board.pads[id]!; pad.stack = 0; try board.pads.update(id, to: pad)
        for shape in [UInt8(2), 9] {
            board.padStacks[0].alternativeShape[0] = shape
            let scene = PCBScene(board)
            for layer in [UInt32(0x01000001), 0x0103000A] {
                let object = try #require(scene.objects.first { $0.layer.rawValue == layer })
                if case let .pad(_, _, _, form, radius) = object.geometry {
                    #expect(form == shape)
                    #expect(shape == 2 ? radius == 0 : radius > 0)
                } else { Issue.record("Expected pad geometry") }
            }
        }
        board.padStacks[0].entries = [.init(layer: PcbLayer(0x01000001), shape: 2, sizeX: 1000, sizeY: 600, cornerRadius: 50)]
        let resolved = resolvedPadShape(pad, stack: board.padStacks[0], slot: 0, layer: PcbLayer(0x01000001), top: PcbLayer(0x01000001), bottom: PcbLayer(0x0100FFFF))
        #expect(resolved?.shape.shape == 2 && resolved?.radius == 0)
    }
}
