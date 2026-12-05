import CoreText
import Foundation
import AltiumFormats
import SwiftiumTestSupport
import Testing
import SwiftiumModel
import SwiftiumDerived

@Suite struct PCBNetLabelTests {
    let top = PcbLayer(0x0100_0001)
    let visible = SceneBounds(minX: -2_000_000, minY: -2_000_000, maxX: 2_000_000, maxY: 2_000_000)

    @Test func cancelledDerivationReturnsNoLabels() async {
        let net = NetID(DocumentID(), 0)!
        let track = PCBSceneObject(identity: .init(.tracks, 0), layer: top, net: net,
                                   geometry: .track(start: .init(x: -1_000_000, y: 0), end: .init(x: 1_000_000, y: 0), width: 200_000))
        #expect(!PCBNetLabels.labels(objects: [track], netNames: [net: "GND"], visible: visible, ticksPerPoint: 1_000).isEmpty)
        let (gate, release) = AsyncStream<Void>.makeStream()
        let task = Task {
            for await _ in gate {}
            return PCBNetLabels.labels(objects: [track], netNames: [net: "GND"], visible: visible, ticksPerPoint: 1_000)
        }
        task.cancel(); release.finish()
        #expect(await task.value.isEmpty)
    }

    @Test func fittingLabelsStayInsideCopperAndReadable() throws {
        let net = NetID(DocumentID(), 0)!
        let pad = PCBSceneObject(identity: .init(.pads, 0), layer: top, net: net,
                                 geometry: .pad(center: .init(x: 0, y: 0), size: .init(x: 600_000, y: 400_000), rotation: 180, shape: 2, cornerRadius: 0))
        let track = PCBSceneObject(identity: .init(.tracks, 0), layer: top, net: net,
                                   geometry: .track(start: .init(x: 1_000_000, y: 1_000_000), end: .init(x: 0, y: 0), width: 200_000))
        var tiny = track; tiny.identity = .pcb(.init(.tracks, 1))
        tiny.geometry = .track(start: .init(x: 0, y: 0), end: .init(x: 1_000, y: 0), width: 1_000)
        let objects = [pad, track, tiny]
        let labels = PCBNetLabels.labels(objects: objects, netNames: [net: "GND"], visible: visible, ticksPerPoint: 1_000,
                                         padDesignators: [.init(.pads, 0): "1"])
        #expect(labels.count == 2)
        for label in labels {
            let source = try #require(objects.first { $0.identity == label.identity })
            guard case let .text(text) = label.geometry else { Issue.record("Expected text"); continue }
            #expect(label.layer == top && label.net == net && label.holes.isEmpty)
            #expect((-90...90).contains(text.rotation) && text.height/1_000 >= PCBNetLabels.minimumPointHeight)
            #expect(text.justification == 4 && !text.mirrored)
            let line = text.coreTextLine(pixelHeight: text.height), offset = text.anchorOffset(text.coreTextLine(pixelHeight: text.height))
            var ascent: CGFloat = 0, descent: CGFloat = 0
            let width = CTLineGetTypographicBounds(line, &ascent, &descent, nil), a = text.rotation * .pi/180
            for x in [offset.x, offset.x+width] { for y in [offset.y-descent, offset.y+ascent] {
                #expect(SceneHit.hits(source, at: .init(x: text.anchor.x+x*cos(a)-y*sin(a), y: text.anchor.y+x*sin(a)+y*cos(a)), tolerance: 0))
            } }
            if label.identity == pad.identity { #expect(text.text == "1 GND" && text.rotation == 0) }
            else { #expect(text.text == "GND" && text.rotation == 45) }
        }
        #expect(PCBNetLabels.labels(objects: objects, netNames: [net: "GND"], visible: visible, ticksPerPoint: 20_000).isEmpty)
        #expect(PCBNetLabels.labels(objects: objects, netNames: [:], visible: visible, ticksPerPoint: 1_000).isEmpty)
        #expect(PCBNetLabels.labels(objects: objects, netNames: [net: "GND"], visible: .init(minX: 3_000_000, minY: 3_000_000, maxX: 4_000_000, maxY: 4_000_000), ticksPerPoint: 1_000).isEmpty)
        for angle in [-270.0, -180, -90, 90, 180, 270, 359] {
            var rotated = pad
            rotated.geometry = .pad(center: .init(x: 0, y: 0), size: .init(x: 600_000, y: 400_000), rotation: angle, shape: 1, cornerRadius: 0)
            let label = try #require(PCBNetLabels.labels(objects: [rotated], netNames: [net: "GND"], visible: visible, ticksPerPoint: 1_000).first)
            if case let .text(text) = label.geometry { #expect((-90...90).contains(text.rotation)) }
        }
    }

    @Test func indexedQueryMatchesVisibleSceneLabels() {
        var board = Board()
        let net = board.nets.append(Net(name: "GND"))
        for i: Int64 in [0, 10_000_000] {
            board.tracks.append(Track(header: .init(layer: top, net: net), startX: i, startY: 0, endX: i+1_000_000, endY: 0, width: 200_000))
        }
        let scene = PCBScene(board), picker = PCBPicker(scene: scene, board: board, index: SpatialIndex(board))
        let labels = picker.netLabels(in: visible, ticksPerPoint: 1_000)
        #expect(labels.count == 1 && labels.first?.identity == .pcb(.init(.tracks, 0)))
        #expect(picker.netLabels(in: visible, ticksPerPoint: .nan).isEmpty)
        #expect(picker.netLabels(in: visible, ticksPerPoint: 20_000).isEmpty)
    }

    @Test func aSlotAlongTheLabelLeavesRoomBesideIt() throws {
        let net = NetID(DocumentID(), 0)!
        var pad = PCBSceneObject(identity: .init(.pads, 0), layer: top, net: net,
                                 geometry: .pad(center: .init(x: 0, y: 0), size: .init(x: 1_200_000, y: 600_000), rotation: 0, shape: 2, cornerRadius: 0))
        pad.holes = [SceneHole(center: .init(x: 0, y: 0), size: .init(x: 800_000, y: 300_000), shape: 2)]
        let label = try #require(PCBNetLabels.labels(objects: [pad], netNames: [net: "GND"], visible: visible, ticksPerPoint: 1_000).first)
        guard case let .text(text) = label.geometry else { Issue.record("Expected text"); return }
        #expect(text.rotation == 0 && abs(text.anchor.y) >= 150_000 + text.height/2)
    }

    @Test func onlyCurrentLayerCopperIsLabelled() {
        var board = Board()
        let net = board.nets.append(Net(name: "GND")), bottom = PcbLayer(0x0100_0020)
        for (i, layer) in [top, bottom].enumerated() {
            board.tracks.append(Track(header: .init(layer: layer, net: net), startX: Int64(i)*1_500_000, startY: 0, endX: Int64(i)*1_500_000+1_000_000, endY: 0, width: 200_000))
        }
        let picker = PCBPicker(scene: PCBScene(board), board: board, index: SpatialIndex(board))
        #expect(picker.netLabels(in: visible, ticksPerPoint: 1_000).count == 2)
        let current = picker.netLabels(in: visible, ticksPerPoint: 1_000, currentLayer: top)
        #expect(current.count == 1 && current.first?.layer == .pcb(top))
    }

    @Test func endpointTouchingSegmentInteriorJoinsTheVisibleRun() {
        let document = DocumentID(), net = NetID(document, 0)!, other = NetID(document, 1)!
        let through = track(0, net, .init(x: -1_000_000, y: 0), .init(x: 1_000_000, y: 0))
        let branch = track(1, net, .init(x: 0, y: 0), .init(x: 0, y: 1_000_000))
        // Midpoints are 500 screen points apart, so spacing cannot conceal two runs.
        for objects in [[through, branch], [branch, through]] {
            let labels = PCBNetLabels.labels(objects: objects, netNames: [net: "GND"], visible: visible, ticksPerPoint: 1_000)
            #expect(labels.map(\.identity) == [through.identity])
        }
        var separate = branch
        separate.net = other
        #expect(PCBNetLabels.labels(objects: [through, separate], netNames: [net: "GND", other: "VCC"], visible: visible, ticksPerPoint: 1_000).count == 2)
        separate.net = net; separate.layer = .pcb(PcbLayer(0x0100_0020))
        #expect(PCBNetLabels.labels(objects: [through, separate], netNames: [net: "GND"], visible: visible, ticksPerPoint: 1_000).count == 2)
        separate = branch
        separate.geometry = .track(start: .init(x: 0, y: 1), end: .init(x: 0, y: 1_000_001), width: 40_000)
        #expect(PCBNetLabels.labels(objects: [through, separate], netNames: [net: "GND"], visible: visible, ticksPerPoint: 1_000).count == 2)
    }

    @Test func fiveCollinearSegmentsGetOneLabel() throws {
        var board = Board()
        let net = board.nets.append(Net(name: "GND"))
        for i: Int64 in 0..<5 {
            board.tracks.append(Track(header: .init(layer: top, net: net), startX: i*300_000, startY: 0,
                                      endX: (i+1)*300_000, endY: 0, width: 100_000))
        }
        let picker = PCBPicker(scene: PCBScene(board), board: board, index: SpatialIndex(board))
        let labels = picker.netLabels(in: visible, ticksPerPoint: 1_000, currentLayer: top)
        #expect(labels.count == 1)
        #expect(labels.first?.identity == .pcb(.init(.tracks, 0)))
    }

    @Test func multilayerPadsKeepTheirLabelInBottomOnlyViews() throws {
        var board = Board()
        let net = board.nets.append(Net(name: "GND")), bottom = PcbLayer(0x0100_FFFF)
        let shape = PadShape(shape: 2, sizeX: 600_000, sizeY: 400_000)
        board.pads.append(Pad(header: .init(layer: PCBViewState.multiLayer, net: net), designator: "1", x: 0, y: 0,
                              top: shape, middle: shape, bottom: shape, holeSize: 100_000, rotation: 0, plated: true, stackMode: 0))
        let scene = PCBScene(board), picker = PCBPicker(scene: scene, board: board, index: SpatialIndex(board))
        #expect(scene.objects.filter { $0.identity == .pcb(.init(.pads, 0)) }.count == 2)
        var view = PCBViewState(hiddenLayers: [top])
        view.currentLayer = bottom
        let labels = picker.netLabels(in: visible, ticksPerPoint: 1_000, currentLayer: bottom)
        #expect(labels.count == 1)
        let label = try #require(labels.first)
        #expect(label.layer == .pcb(bottom) && label.multiLayer && view.shows(label))
        if case let .text(text) = label.geometry { #expect(text.text == "1 GND") }
    }

    @Test func paddedCandidatesDoNotConsumeTheVisibleRunsLabel() throws {
        var board = Board()
        let net = board.nets.append(Net(name: "GND"))
        board.tracks.append(Track(header: .init(layer: top, net: net), startX: 0, startY: 400_000,
                                  endX: 300_000, endY: 400_000, width: 40_000))
        board.tracks.append(Track(header: .init(layer: top, net: net), startX: 300_000, startY: 400_000,
                                  endX: 300_000, endY: 800_000, width: 40_000))
        let picker = PCBPicker(scene: PCBScene(board), board: board, index: SpatialIndex(board))
        let viewport = SceneBounds(minX: -500_000, minY: -500_000, maxX: 500_000, maxY: 500_000)
        let padded = SceneBounds(minX: -850_000, minY: -850_000, maxX: 850_000, maxY: 850_000)
        let labels = picker.netLabels(in: viewport, ticksPerPoint: 1_000, currentLayer: top, candidateBounds: padded)
        #expect(labels.count == 1)
        let label = try #require(labels.first)
        #expect(label.identity == .pcb(.init(.tracks, 0)))
        if case let .text(text) = label.geometry { #expect(text.anchor == .init(x: 150_000, y: 400_000)) }
        #expect(picker.netLabels(in: viewport, ticksPerPoint: 1_000, candidateBounds: .empty).isEmpty)
    }

    @Test func tracksNeverLabelOverAnotherPad() {
        let document = DocumentID(), net = NetID(document, 0)!, other = NetID(document, 1)!
        let track = PCBSceneObject(identity: .init(.tracks, 0), layer: top, net: net,
                                   geometry: .track(start: .init(x: -1_000_000, y: 0), end: .init(x: 1_000_000, y: 0), width: 100_000))
        for padNet: NetID? in [net, other, nil] {
            let pad = PCBSceneObject(identity: .init(.pads, 0), layer: top, net: padNet,
                                     geometry: .pad(center: .init(x: 0, y: 0), size: .init(x: 200_000, y: 200_000), rotation: 0, shape: 2, cornerRadius: 0))
            let labels = PCBNetLabels.labels(objects: [track, pad], netNames: [net: "GND", other: "VCC"], visible: visible, ticksPerPoint: 1_000)
            #expect(!labels.contains { $0.identity == track.identity })
            #expect(labels.count == (padNet == nil ? 0 : 1))
        }
    }

    @Test func nearbyRunsOfTheSameNetRespectScreenSpacing() {
        let net = NetID(DocumentID(), 0)!
        let short = track(0, net, .init(x: -400_000, y: 100_000), .init(x: 400_000, y: 100_000))
        let long = track(1, net, .init(x: -500_000, y: 0), .init(x: 500_000, y: 0))
        let near = PCBNetLabels.labels(objects: [short, long], netNames: [net: "GND"], visible: visible, ticksPerPoint: 1_000)
        #expect(near.map(\.identity) == [long.identity])
        #expect(PCBNetLabels.minimumSameNetPointSpacing == 150)
        let zoomed = PCBNetLabels.labels(objects: [short, long], netNames: [net: "GND"], visible: visible, ticksPerPoint: 500)
        #expect(zoomed.count == 2)
    }

    @Test func padLabelsKeepPriorityWithoutSameNetSpacing() {
        let net = NetID(DocumentID(), 0)!
        let pads = [0, 100_000].enumerated().map { i, y in
            PCBSceneObject(identity: .init(.pads, UInt32(i)), layer: top, net: net,
                           geometry: .pad(center: .init(x: 0, y: Double(y)), size: .init(x: 80_000, y: 80_000), rotation: 0, shape: 2, cornerRadius: 0))
        }
        let segment = track(0, net, .init(x: -400_000, y: -100_000), .init(x: 400_000, y: -100_000))
        let labels = PCBNetLabels.labels(objects: [segment] + pads, netNames: [net: "GND"], visible: visible, ticksPerPoint: 1_000)
        #expect(labels.map(\.identity) == pads.map(\.identity))
    }

    @Test func collidingTrackLabelsPreferTheLongestRun() {
        let document = DocumentID(), net = NetID(document, 0)!, other = NetID(document, 1)!
        let short = track(0, other, .init(x: 0, y: -500_000), .init(x: 0, y: 500_000))
        let long = track(1, net, .init(x: -1_000_000, y: 0), .init(x: 1_000_000, y: 0))
        let labels = PCBNetLabels.labels(objects: [short, long], netNames: [net: "GND", other: "VCC"], visible: visible, ticksPerPoint: 1_000)
        #expect(labels.map(\.identity) == [long.identity])
    }

    @Test func runsUseTheLongestVisibleSegmentThatFits() throws {
        let net = NetID(DocumentID(), 0)!
        let outside = track(0, net, .init(x: -10_000_000, y: 0), .init(x: -1_800_000, y: 0))
        let inside = track(1, net, .init(x: -1_800_000, y: 0), .init(x: 1_500_000, y: 0))
        let labels = PCBNetLabels.labels(objects: [outside, inside], netNames: [net: "GND"], visible: visible, ticksPerPoint: 1_000)
        #expect(labels.count == 1 && labels.first?.identity == inside.identity)
        if case let .text(text) = try #require(labels.first).geometry { #expect(text.anchor.x == -150_000) }
        let clipped = PCBNetLabels.labels(objects: [outside], netNames: [net: "GND"], visible: visible, ticksPerPoint: 1_000)
        if case let .text(text) = try #require(clipped.first).geometry { #expect(text.anchor.x == -1_900_000) }
        var thin = inside
        thin.geometry = .track(start: .init(x: -1_800_000, y: 0), end: .init(x: 1_500_000, y: 0), width: 1_000)
        let fallback = PCBNetLabels.labels(objects: [outside, thin], netNames: [net: "GND"], visible: visible, ticksPerPoint: 1_000)
        #expect(fallback.map(\.identity) == [outside.identity])
        let pad = PCBSceneObject(identity: .init(.pads, 0), layer: top,
                                 geometry: .pad(center: .init(x: -150_000, y: 0), size: .init(x: 100_000, y: 100_000), rotation: 0, shape: 2, cornerRadius: 0))
        let blocked = PCBNetLabels.labels(objects: [outside, inside, pad], netNames: [net: "GND"], visible: visible, ticksPerPoint: 1_000)
        #expect(blocked.map(\.identity) == [outside.identity])
    }

    @Test func runsStaySeparateAcrossNetsAndLayers() {
        let document = DocumentID(), net = NetID(document, 0)!, other = NetID(document, 1)!
        let first = track(0, net, .init(x: 0, y: 0), .init(x: -1_000_000, y: 0))
        var second = track(1, other, .init(x: 0, y: 0), .init(x: 1_000_000, y: 0))
        #expect(PCBNetLabels.labels(objects: [first, second], netNames: [net: "GND", other: "VCC"], visible: visible, ticksPerPoint: 1_000).count == 2)
        second.net = net; second.layer = .pcb(PcbLayer(0x0100_0020))
        #expect(PCBNetLabels.labels(objects: [first, second], netNames: [net: "GND"], visible: visible, ticksPerPoint: 1_000).count == 2)
    }

    @Test func runsDoNotJoinAtEndpointsOutsideTheView() {
        let net = NetID(DocumentID(), 0)!
        let a = track(0, net, .init(x: -1_000_000, y: 1_000_000), .init(x: 3_000_000, y: 0))
        let b = track(1, net, .init(x: 3_000_000, y: 0), .init(x: -1_000_000, y: -1_000_000))
        #expect(PCBNetLabels.labels(objects: [a, b], netNames: [net: "GND"], visible: visible, ticksPerPoint: 1_000).count == 2)
    }

    private func track(_ slot: UInt32, _ net: NetID, _ a: ScenePoint, _ b: ScenePoint) -> PCBSceneObject {
        PCBSceneObject(identity: .init(.tracks, slot), layer: top, net: net, geometry: .track(start: a, end: b, width: 40_000))
    }

    @Test func openRexViewportQueriesUseNearbyCopper() async throws {
        let url = Corpus.refs.appending(path: "imx6rex_openrex_v1i1/source/OpenRex_V1I1_PCB.PcbDoc")
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("Optional OpenRex candidate absent") }
        let board = try await PcbDocument(contentsOf: url).board, scene = PCBScene(board)
        let picker = PCBPicker(scene: scene, board: board, index: SpatialIndex(board))
        let center = scene.electricalBounds.center, clock = ContinuousClock()
        var total = 0
        let elapsed = clock.measure {
            for step in 0..<20 {
                let x = center.x + Double(step)*500_000
                let area = SceneBounds(minX: x-2_000_000, minY: center.y-2_000_000, maxX: x+2_000_000, maxY: center.y+2_000_000)
                let labels = picker.netLabels(in: area, ticksPerPoint: 2_000)
                #expect(labels.count < scene.objects.count/10)
                total += labels.count
            }
        }
        #expect(total > 0)
        print("OPENREX_NET_LABELS queries=20 labels=\(total) elapsed=\(elapsed)")
    }
}
