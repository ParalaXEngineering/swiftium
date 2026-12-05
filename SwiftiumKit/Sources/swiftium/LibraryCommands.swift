import Foundation
import AltiumContainer
import AltiumFormats
import SwiftiumModel
import SwiftiumDerived
import SwiftiumRender
import SwiftiumSTEP
import SwiftiumSession
import SwiftiumBench
import Metal
import Synchronization

let libraryOptions: Set<String> = ["--item","--library","--part","--display-mode"]
struct SelectedLibrary {
    var board: Board?
    var schematic: Schematic?
    var fonts: [SchematicFont] = []
    var problems: [String]
}
func selectedLibrary(_ a:Arguments) async throws -> SelectedLibrary {
    guard let item = a.options["--item"] else { throw LibraryError.missingItem("Use --item <library item name>") }
    let kind = a.file.pathExtension.lowercased()
    let data:Data, effectiveKind:String
    if kind == "intlib" {
        guard let path = a.options["--library"] else { throw LibraryError.missingItem("Use --library <embedded stream path>") }
        data = try IntegratedLibrary(contentsOf:a.file).embeddedData(at:path); effectiveKind = URL(filePath:path.replacingOccurrences(of:"\\",with:"/")).pathExtension.lowercased()
    } else { data = try Data(contentsOf:a.file,options:.alwaysMapped); effectiveKind = kind }
    switch effectiveKind {
    case "pcblib":
        let footprint = try await PcbLibrary(data:data).footprint(named:item)
        return .init(board:footprint.board,schematic:nil,problems:footprint.problems.map(\.description))
    case "schlib":
        guard let part = Int(a.options["--part"] ?? "1"), let mode = Int(a.options["--display-mode"] ?? "0") else { throw LibraryError.malformed("Invalid part/display mode") }
        let symbol = try SchematicLibrary(data:data, sourceURL: kind == "intlib" ? nil : a.file).symbol(named:item,part:part,displayMode:mode)
        return .init(board:nil,schematic:symbol.schematic,fonts:symbol.fonts,problems:symbol.problems.map{"\($0.stream):\($0.offset) \($0.message)"})
    default: throw LibraryError.unsupported("Library type \(effectiveKind)")
    }
}
struct LibraryListing: Codable {
    var file: String
    var items: [LibraryItem] = []
    var components: [IntegratedComponent]?
    var embeddedStreams: [String]?
    var parameterRecordCount: Int?
    var counts: [String:Int]?
    var problems: [String] = []
}
func libraryListing(_ a:Arguments) async throws {
    var result = LibraryListing(file:a.file.path)
    if a.options["--item"] != nil {
        let selected = try await selectedLibrary(a)
        if let board = selected.board {
            result.counts = ["tracks":board.tracks.count,"arcs":board.arcs.count,"pads":board.pads.count,"vias":board.vias.count,"fills":board.fills.count,"regions":board.regions.count,"texts":board.texts.count,"bodies":board.bodies.count]
        } else if let sheet = selected.schematic {
            result.counts = [:]
            for id in sheet.nodes.ids { if let node = sheet.nodes[id] { result.counts![String(node.recordKind),default:0] += 1 } }
        }
        result.problems = selected.problems
    } else {
        let kind = a.file.pathExtension.lowercased()
        if kind == "intlib" {
            let library = try IntegratedLibrary(contentsOf:a.file)
            if let path = a.options["--library"] {
                let bytes = try library.embeddedData(at:path)
                if path.lowercased().hasSuffix(".schlib") { result.items = try SchematicLibrary(data:bytes).items }
                else if path.lowercased().hasSuffix(".pcblib") { result.items = try PcbLibrary(data:bytes).items }
                else { throw LibraryError.unsupported("Embedded library type") }
            } else { result.components = library.components; result.embeddedStreams = library.embeddedPaths; result.parameterRecordCount = library.parameters.count }
        } else if kind == "schlib" { result.items = try SchematicLibrary(contentsOf:a.file).items }
        else if kind == "pcblib" { result.items = try PcbLibrary(contentsOf:a.file).items }
        else { throw LibraryError.unsupported("List requires SchLib, PcbLib or IntLib") }
    }
    if a.json { print(try jsonLine(result)); return }
    for item in result.items { print("\(item.name)\t\(item.storage ?? "missing")\t\(item.issue ?? "")") }
    for item in result.components ?? [] { print("\(item.name)\t\(item.symbolPath)\t\(item.models.count) models") }
    for path in result.embeddedStreams ?? [] { print("embedded \(path)") }
    for (kind,count) in result.counts ?? [:] { print("\(kind) \(count)") }
    for problem in result.problems { print(problem) }
}
func libraryList(_ arguments:ArraySlice<String>) async throws { try await libraryListing(parse(arguments,options:libraryOptions)) }
/// Extract Sources through `LibraryExtraction.extract` (staged, reopened, published exclusively), the app's path too.
func libraryExtract(_ arguments:ArraySlice<String>) async throws {
    let a = parse(arguments,options:["--out"])
    guard a.file.pathExtension.lowercased() == "intlib", let output = a.options["--out"] else { throw CommandError.invalidArgument("extract <IntLib> --out <new-directory> [--json]") }
    let result = try await LibraryExtraction.extract(a.file,to:URL(filePath:output)), files = result.files, libPkg = result.libPkg.lastPathComponent
    struct Report: Encodable { let output, libPkg: String; let files: [LibraryExtraction.File]; let components: Int }
    if a.json { print(try jsonLine(Report(output:output,libPkg:libPkg,files:files,components:result.components))); return }
    for file in files { print("\(file.path)\t\(file.stream)\t\(file.bytes) bytes\(file.items.map { "\t\($0) items" } ?? "")") }
    print("Extracted \(files.count) files and \(libPkg) to \(output)")
}
/// Compiles a LibPkg's SchLib/PcbLib members into a new IntLib: staged, read back and checked, then published (never replaces).
func libraryCompileIntLib(_ arguments:ArraySlice<String>) async throws {
    let a = parse(arguments,options:["--out"])
    guard a.file.pathExtension.lowercased() == "libpkg", let output = a.options["--out"] else { throw CommandError.invalidArgument("compile-intlib <LibPkg> --out <new.IntLib> [--json]") }
    guard !FileManager.default.fileExists(atPath:output) else { throw CommandError.invalidArgument("compile-intlib output already exists") }
    let result = try await LibraryCompilation.compile(a.file,to:URL(filePath:output),replacing:false)
    struct Report: Encodable { let output: String; let components: Int; let libraries, problems: [String] }
    let report = Report(output:output,components:result.components,libraries:result.libraries,problems:result.problems)
    if a.json { print(try jsonLine(report)); return }
    for path in report.libraries { print("embedded \(path)") }
    for problem in report.problems { print(problem) }
    print("Compiled \(result.components) components into \(output)")
}
struct ProjectResolution: Codable { let file:String; let documents:[ProjectReference]; let problems:[String] }
func projectResolution(_ a:Arguments) async throws {
    let project = try await ProjectSession.open(a.file, document: checkedProject(a.file)), documents = project.references
    let result = ProjectResolution(file:a.file.path,documents:documents,problems:project.document.problems)
    if a.json { print(try jsonLine(result)); return }
    for ref in documents { print("\(ref.section) \(ref.status.rawValue) \(ref.path)\(ref.issue.map { " — " + $0 } ?? "")"); for path in ref.candidates { print("  \(path)") } }
}
func projectResolve(_ arguments:ArraySlice<String>) async throws { try await projectResolution(parse(arguments)) }
struct Scene3DInfo: Codable {
    var meshes, bodies, drillHoles: Int
    var stackRows, stackTriangles, barrelTriangles: Int
    var stepInstances, uniqueSTEPModels, stepTriangles: Int
    var originTicks: ScenePoint
    var thicknessMillimetres, radiusMillimetres: Double
    /// Bare stack (first progress snapshot) and finished scene with STEP models.
    var bareMilliseconds: Double?
    var sceneMilliseconds: Double
    /// `--frames`: building the Metal renderer of the finished scene (stack already uploaded) a second time in the process
    /// (the first also compiles its shaders), which the app does off the main actor.
    var metalRendererMilliseconds: Double?
    /// Mean offscreen Metal frame (encode, GPU, readback) over `--frames`.
    var metalFrameMilliseconds: Double?
    /// Process physical footprint at exit and its lifetime peak.
    var footprintBytes, peakFootprintBytes: Int?
    var camera: PCB3DViewState
    /// Bodies hidden as Not Fitted in `--variant`.
    var notFittedBodies: Int?
    var issues: [String]
    var output: String?
    var backend: String = "CPU projected geometry (--metal: offscreen Metal)"
}
func scene3d(_ arguments:ArraySlice<String>) async throws {
    let a = parse(arguments,options:["--output","--width","--height","--ortho","--orbit","--pan","--zoom","--explode","--hide","--frames","--project","--variant"],flags:["--metal"])
    // --project <PrjPcb> [--variant <name>]: the variant's Not Fitted bodies are hidden, as in the app's 3D view.
    if a.options["--variant"] != nil, a.options["--project"] == nil { throw LibraryError.malformed("--variant requires --project") }
    let project: ProjectSession
    if let path = a.options["--project"] { project = try await ProjectSession.open(URL(filePath: path)) }
    else { project = try await ProjectSession.open(document: a.file) }
    let board = try await project.pcb(at: a.file.path).current.document.board
    var notFitted: Set<UInt32>?
    if a.options["--project"] != nil {
        notFitted = try await project.compiled(variant: a.options["--variant"]).notFittedBodies(on: board)
    }
    let sceneStart = ContinuousClock.now, bare = Mutex<Double?>(nil)
    let input = try await project.input3D(at: a.file.path).input
    // Metal-only output uploads the stack as soon as it exists and drops its CPU meshes, as the app does; CPU output keeps them.
    let metal = a.flags.contains("--metal") || (a.options["--frames"] != nil && a.options["--output"] == nil), device = MTLCreateSystemDefaultDevice()
    let uploaded = Mutex<(PCB3DStackBuffers, stack: Int, barrels: Int)?>(nil)
    let upload: @Sendable (inout PCB3DScene, @Sendable () -> Bool) throws -> Void = { scene, cancelled in
        guard let device else { throw LibraryError.malformed("Metal GPU unavailable") }
        let counts = (scene.stack.reduce(0) { $0+$1.mesh.triangleCount }, scene.barrels.triangleCount)
        let buffers = try PCB3DStackBuffers(releasing:&scene, device:device, cancelled:cancelled)
        uploaded.withLock { $0 = (buffers, counts.0, counts.1) }
    }
    let scene = try await PCB3DLoader.build(input, prepare: metal ? upload : nil) { _ in bare.withLock { $0 = $0 ?? (ContinuousClock.now - sceneStart) / .milliseconds(1) } }
    let stack = uploaded.withLock { $0 }
    let sceneMilliseconds = (ContinuousClock.now - sceneStart) / .milliseconds(1)
    var camera = PCB3DViewState(); camera.reset(radius:scene.radiusMillimetres)
    func pair(_ value:String) throws -> (Double,Double) {
        let pieces = value.split(separator:",",omittingEmptySubsequences:false)
        guard pieces.count == 2,let x = Double(pieces[0]),let y = Double(pieces[1]),x.isFinite,y.isFinite else { throw LibraryError.malformed("Expected two finite camera coordinates") }
        return (x,y)
    }
    // --ortho top|bottom: the Orthographic Top View preset of that side, before the other camera options.
    if let side = a.options["--ortho"] {
        guard ["top","bottom"].contains(side) else { throw LibraryError.malformed("--ortho takes top or bottom") }
        camera.topView(bottom:side == "bottom")
    }
    if let value = a.options["--orbit"] { let (x,y) = try pair(value); camera.orbit(dx:x,dy:y) }
    if let value = a.options["--pan"] { let (x,y) = try pair(value); camera.pan(dx:x,dy:y) }
    if let value = a.options["--zoom"] { guard let factor = Double(value),factor.isFinite,factor > 0 else { throw LibraryError.malformed("Invalid camera zoom") }; camera.zoom(factor:factor) }
    // --hide 'L1,Top Overlay' takes stack row names; --explode 0...1 applies to Metal renders only.
    let names = Set((a.options["--hide"] ?? "").split(separator:",").map(String.init))
    var frame = PCB3DFrame(view:camera,explode:Double(a.options["--explode"] ?? "0") ?? 0,hiddenLayers:Set(scene.stack.filter { names.contains($0.name) }.map(\.layer)))
    frame.hiddenBodies = notFitted ?? []
    guard let width = Int(a.options["--width"] ?? "1024"),let height = Int(a.options["--height"] ?? "768"),(32...4096).contains(width),(32...4096).contains(height) else { throw LibraryError.malformed("Invalid 3D image size") }
    if let path = a.options["--output"] {
        let output = URL(filePath:path)
        try project.validateOutputDestination(output, additionalSources: [a.file])
        if let format = PCBVectorFormat(rawValue: output.pathExtension.lowercased()) {
            guard camera.isStraightOrthographic, frame.explode == 0, !a.flags.contains("--metal") else { throw LibraryError.malformed("PDF/SVG 3D output needs --ortho top|bottom without --orbit, no --explode and no --metal") }
            try SafeWrite.write(CoreGraphicsPCB3DRenderer.vector(format,scene:scene,board:input.board,parameters:input.parameters,view:camera,width:width,height:height,hiddenLayers:frame.hiddenLayers,hiddenBodies:frame.hiddenBodies), to:output)
        } else if a.flags.contains("--metal") {
            try SafeWrite.write(await MainActor.run { try MetalPCB3DRenderer(scene:scene,stack:stack?.0).png(frame:frame,width:width,height:height) }, to:output)
        } else {
            try SafeWrite.write(CoreGraphicsPCB3DRenderer.png(scene:scene,view:camera,width:width,height:height,hiddenLayers:frame.hiddenLayers,hiddenBodies:frame.hiddenBodies), to:output)
        }
    }
    var metalFrame: Double?, metalRenderer: Double?
    if let frames = a.options["--frames"].flatMap(Int.init), frames > 0 {
        (metalFrame, metalRenderer) = try await MainActor.run {
            _ = try MetalPCB3DRenderer(scene:scene,stack:stack?.0)
            let built = ContinuousClock.now
            let renderer = try MetalPCB3DRenderer(scene:scene,stack:stack?.0), start = ContinuousClock.now
            for i in 0..<frames { frame.view.yaw = camera.yaw + Double(i) * 0.05; _ = try renderer.image(frame:frame,width:width,height:height) }
            return ((ContinuousClock.now - start) / .milliseconds(1) / Double(frames), (start - built) / .milliseconds(1))
        }
    }
    let result = Scene3DInfo(meshes:scene.meshes.count,bodies:scene.bodyCount,drillHoles:scene.drillHoleCount,
        stackRows:scene.stack.count,stackTriangles:stack?.stack ?? scene.stack.reduce(0) { $0+$1.mesh.triangleCount },barrelTriangles:stack?.barrels ?? scene.barrels.triangleCount,stepInstances:scene.models.count,uniqueSTEPModels:Set(scene.models.map { ObjectIdentifier($0.geometry) }).count,stepTriangles:scene.models.reduce(0) { $0+$1.geometry.indices.count/3 },originTicks:scene.originTicks,thicknessMillimetres:scene.thicknessMillimetres,radiusMillimetres:scene.radiusMillimetres,bareMilliseconds:bare.withLock { $0 },sceneMilliseconds:sceneMilliseconds,metalRendererMilliseconds:metalRenderer,metalFrameMilliseconds:metalFrame,footprintBytes:Machine.footprint()?.current,peakFootprintBytes:Machine.footprint()?.peak,camera:camera,notFittedBodies:notFitted?.count,issues:scene.issues,output:a.options["--output"])
    print(try jsonLine(result))
}
