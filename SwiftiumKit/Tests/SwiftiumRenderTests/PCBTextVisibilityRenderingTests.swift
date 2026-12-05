import Foundation
import Testing
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumRender

@Test func sharedSceneUsesRolesAndIndependentComponentVisibility() throws {
    for nameVisible in [false,true] {
        for commentVisible in [false,true] {
            var board = Board()
            let owner = board.components.append(.init(layer:PcbLayer(0x01000001),x:0,y:0,rotation:0,designator:"R1",pattern:"",nameVisible:nameVisible,commentVisible:commentVisible))
            for (designator,comment,component) in [(true,false,Optional(owner)),(false,true,owner),(false,false,owner),(true,true,owner),(true,false,nil),(false,true,nil),(true,false,ID<Component>(board.document,42))] {
                _ = board.texts.append(.init(header:.init(layer:PcbLayer(0x01030006),component:component),x:0,y:0,height:10_000,strokeWidth:1_000,rotation:0,mirrored:false,kind:0,font:"",text:"R1",isDesignator:designator,isComment:comment))
            }
            let ids = Set(PCBScene(board).objects.filter { $0.identity.kind == .texts }.compactMap { $0.identity.pcb?.slot })
            var expected: Set<UInt32> = [2,4,5,6]
            if nameVisible { expected.insert(0) }
            if commentVisible { expected.insert(1) }
            if nameVisible && commentVisible { expected.insert(3) }
            #expect(ids == expected)
        }
    }
}

@Test func hiddenComponentTextsNeverReachTheTopOrBottomThreeDSilk() throws {
    var board = Board()
    let owner = board.components.append(.init(layer:PcbLayer(0x01000001),x:0,y:0,rotation:0,designator:"R1",pattern:"",nameVisible:false,commentVisible:false))
    let outline = [ShapeVertex(x:0,y:0),.init(x:100_000,y:0),.init(x:100_000,y:100_000),.init(x:0,y:100_000)]
    /// Text primitives drawn per overlay row (top, bottom); a stroke text draws one primitive per pen segment.
    func silk(_ board:Board) -> [[UInt32]] {
        let scene = PCB3DScene.build(board:board,parameters:.init(outline:outline,thicknessTicks:10_000))
        return [0x01030006,0x01030007].map { layer in
            scene.stack.first { $0.layer == PcbLayer(UInt32(layer)) }!.mesh.primitives.map(\.ref).filter { $0.kind == .texts }.map(\.slot)
                .reduce(into: [UInt32]()) { if $0.last != $1 { $0.append($1) } }
        }
    }
    // The ordinary label deliberately equals the component designator.
    for layer in [PcbLayer(0x01030006),PcbLayer(0x01030007)] {
        _ = board.texts.append(.init(header:.init(layer:layer,component:owner),x:10_000,y:10_000,height:10_000,strokeWidth:1_000,rotation:0,mirrored:false,kind:0,font:"",text:"R1"))
    }
    #expect(silk(board) == [[0],[1]])
    for layer in [PcbLayer(0x01030006),PcbLayer(0x01030007)] {
        for designator in [true,false] {
            _ = board.texts.append(.init(header:.init(layer:layer,component:owner),x:50_000,y:designator ? 30_000 : 60_000,height:10_000,strokeWidth:1_000,rotation:0,mirrored:false,kind:0,font:"",text:"R1",isDesignator:designator,isComment:!designator))
        }
    }
    #expect(silk(board) == [[0],[1]])
    var component = try #require(board.components[owner])
    component.nameVisible = true; component.commentVisible = true
    try board.components.update(owner,to:component)
    #expect(silk(board) == [[0,2,3],[1,4,5]])
}
