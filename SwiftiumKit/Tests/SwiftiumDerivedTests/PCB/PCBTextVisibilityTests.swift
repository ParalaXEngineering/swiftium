import Foundation
import Testing
import AltiumFormats
import SwiftiumTestSupport
import SwiftiumModel
import SwiftiumDerived

@Test func openRexHiddenTextRolesAreAbsentFromSharedTwoDAndThreeDScenes() async throws {
    let url = Corpus.refs.appending(path:"imx6rex_openrex_v1i1/source/OpenRex_V1I1_PCB.PcbDoc")
    guard FileManager.default.fileExists(atPath:url.path) else { try Test.cancel("Optional OpenRex candidate absent") }
    let document = try await PcbDocument(contentsOf:url), board = document.board
    let scene = PCBScene(board)
    let visible = Set(scene.objects.filter { $0.identity.kind == .texts }.compactMap { $0.identity.pcb?.slot })
    var names = 0, comments = 0, ordinary = 0
    for id in board.texts.ids {
        let text = try #require(board.texts[id])
        if text.isDesignator || text.isComment {
            let owner = try #require(text.header.component), component = try #require(board.components[owner])
            #expect(!component.nameVisible && !component.commentVisible)
            #expect(!visible.contains(id.slot))
            if text.isDesignator { names += 1 }
            if text.isComment { comments += 1 }
        } else {
            ordinary += 1
            #expect(visible.contains(id.slot))
        }
    }
    #expect(names == 1080 && comments == 1080 && ordinary == 1275)
    #expect(visible.count == 1275)
    let threeD = PCB3DScene.build(board:board,parameters:document.preview3DParameters())
    let threeDVisible = Set(threeD.stack.flatMap { $0.mesh.primitives.map(\.ref) }.filter { $0.kind == .texts }.map(\.slot))
    // Mechanical text and blank resolved special strings produce no physical glyphs.
    let stackLayers = Set(threeD.stack.map(\.layer))
    let onStack = Set(scene.objects.filter {
        guard $0.identity.kind == .texts, $0.layer.pcb.map(stackLayers.contains) == true else { return false }
        switch $0.geometry {
        case let .text(text): return !text.text.allSatisfy(\.isWhitespace)
        case .track: return true // stroke text plots as round-pen tracks
        default: return false
        }
    }.compactMap { $0.identity.pcb?.slot })
    #expect(threeDVisible == onStack)
    print("OPENREX_TEXT_VISIBILITY designators=\(names) comments=\(comments) ordinary=\(ordinary) visible=\(visible.count)")
}
