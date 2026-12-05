import Foundation
import simd
import SwiftiumModel

/// What a whole-board STEP export writes, in the 3D view's frame: millimetres, origin at the centre of the outline's bounds,
/// bottom surface Z 0, top surface Z `board.high`.
public struct PCB3DExportPlan: Sendable {
    /// Rings (first the outline, then holes through it), counter-clockwise, extruded from `low` to `high`.
    public struct Prism: Sendable, Equatable {
        public var rings: [[SIMD2<Double>]]
        public var low, high: Double
    }
    /// One component body: its STEP model placed as the 3D view places it, and the envelope the 3D view draws for it
    /// (the fallback when the model cannot be read).
    public struct Part: Sendable {
        public var name: String
        public var bodySlot: UInt32
        public var modelID: String?
        public var transform: simd_double4x4
        public var envelope: Prism?
        public var color: SceneColor
    }
    public struct Hole: Sendable, Equatable {
        public var start, end: SIMD2<Double>
        public var diameter: Double
    }
    public var board: Prism
    public var holes: [Hole]
    public var parts: [Part]
    /// Designators of components the 3D view draws no body for (no STEP model, no extruded body).
    public var skipped: [String]
    public var issues: [String]

    /// What an export leaves out. Vias are always cut.
    public struct Options: Sendable, Equatable {
        /// Holes of component pads and of free pads (no component) cut from the board body.
        public var componentPadHoles = true, freePadHoles = true
        /// Holes of pads on mechanical layers (any component), which the NC drill files do not drill.
        public var mechanicalPadHoles = false
        /// Leave out 3D bodies that belong to no component.
        public var skipFreeBodies = false
        /// Component slots left out (a variant's Not Fitted parts); they are not listed as skipped.
        public var omitted: Set<UInt32> = []
        public init() {}

        /// An OutJob `ExportSTEPView` record (keys upper-cased, as `OutputJobPlan.configuration`): the options it sets, and one
        /// plain issue per key whose value the export cannot honour (the file is still written). Absent keys take the values of
        /// the TI corpus record (every pad hole, bodies and models, all components, no copper).
        public static func exportSTEPView(_ record: [String: String], board: Board) -> (options: Self, issues: [String]) {
            var options = Self(), issues: [String] = []
            func flag(_ key: String) -> Bool? { record[key.uppercased()].map { $0.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("True") == .orderedSame } }
            options.componentPadHoles = flag("IncludeElectricalPadHoles") ?? true
            options.freePadHoles = flag("IncludeFreePadHoles") ?? true
            options.skipFreeBodies = flag("SkipFreeBodies") ?? false
            options.mechanicalPadHoles = flag("IncludeMechanicalPadHoles") ?? true
            for (key, honoured, written) in [("ExportModelsOption", "2", "every 3D body is written (its STEP model, else its extruded envelope)"),
                                             ("ExportComponentOptions", "0", "every component is written"),
                                             ("ExportHolesOption", "0", "the board's through holes are cut as set by the pad hole options"),
                                             ("ExportCopperOption", "0", "no copper is written"),
                                             ("ComponentSuffixType", "0", "parts are named by designator")] {
                let value = record[key.uppercased()]?.trimmingCharacters(in: .whitespaces) ?? honoured
                if value != honoured { issues.append("\(key)=\(value) not applied: \(written).") }
            }
            if flag("ExportAsSinglePart") == true { issues.append("ExportAsSinglePart=True not applied: the file is an assembly with one part per body.") }
            let substacks = [#"^V9_SUBSTACK\d+_ID$"#, #"^LAYERSUBSTACK_V8_\d+ID$"#].map { pattern in
                board.layerStack.raw.count { $0.key.range(of: pattern, options: .regularExpression) != nil }
            }.max() ?? 0
            if flag("ExportFoldedBoard") ?? true, substacks > 1 { issues.append("ExportFoldedBoard=True not applied: the rigid-flex board is written flat.") }
            return (options, issues)
        }
    }
}

extension PCB3DScene {
    /// The board body (outline and cutouts extruded over the stack thickness, through holes and slots of the NC drill files),
    /// and every body the 3D view draws: a STEP placement (`PCB3DModelInstance.placement`, as `place`) and/or its extruded
    /// envelope (as `bare`). Blind and buried holes stay inside the stack and are not cut.
    public static func exportPlan(board: Board, parameters: PCB3DParameters, options: PCB3DExportPlan.Options = .init()) throws -> PCB3DExportPlan {
        let scene = bare(board: board, parameters: parameters)
        guard let rings = boardRings(parameters) else { throw CommandError.invalidArgument("STEP export needs a valid board outline") }
        let scale = 0.00000254, origin = scene.originTicks, thickness = scene.thicknessMillimetres
        func local(_ p: ScenePoint) -> SIMD2<Double> { SIMD2((p.x - origin.x) * scale, (p.y - origin.y) * scale) }
        func counterClockwise(_ ring: [ScenePoint]) -> [SIMD2<Double>] {
            var ring = ring
            if ring.count > 1, ring.first == ring.last { ring.removeLast() }
            return (SceneTriangulation.area(ring) < 0 ? ring.reversed() : ring).map(local)
        }
        let drilled = try PCBFabrication.drillHoles(board) { free, mechanical in
            mechanical ? options.mechanicalPadHoles : free ? options.freePadHoles : options.componentPadHoles
        }
        var issues = drilled.warnings
        let blind = drilled.holes.filter { !$0.through }.count
        if blind > 0 { issues.append("\(blind) blind or buried holes are inside the stack and not cut from the board body.") }
        let holes = drilled.holes.filter(\.through).map { PCB3DExportPlan.Hole(start: local($0.start), end: local($0.end), diameter: $0.diameter * scale) }
        let enveloped = Set(scene.meshes.compactMap(\.bodySlot))
        var parts: [PCB3DExportPlan.Part] = [], covered: Set<UInt32> = []
        for id in board.bodies.ids {
            guard let body = board.bodies[id], let bottom = side(body, parameters.bodies[id.slot], board).bottom else { continue }
            if let component = body.header.component { if options.omitted.contains(component.slot) { continue } }
            else if options.skipFreeBodies { continue }
            let metadata = parameters.bodies[id.slot]
            var modelID: String?, transform = matrix_identity_double4x4
            // The guard `place` applies before it places a model.
            if isSTEP(metadata), let placement = metadata?.placement,
               [placement.rotation, placement.rotationX, placement.rotationY, placement.rotationZ].allSatisfy({ $0.isFinite && abs($0) <= 360_000 }) {
                modelID = metadata?.modelID
                transform = PCB3DModelInstance.placement(placement, bottom: bottom, origin: origin, thickness: thickness)
            }
            var envelope: PCB3DExportPlan.Prism?
            if enveloped.contains(id.slot) {
                let low = Double(body.standoffHeight) * scale, high = Double(body.overallHeight) * scale
                envelope = .init(rings: body.contours.map { counterClockwise(board.contours[$0].map { ScenePoint(x: $0.x.doubleValue, y: $0.y.doubleValue) }) },
                                 low: bottom ? -high : thickness + low, high: bottom ? -low : thickness + high)
            }
            guard modelID != nil || envelope != nil else { continue }
            let owner = body.header.component.flatMap { board.components[$0] }
            parts.append(.init(name: owner?.designator ?? "Body \(id.slot)", bodySlot: id.slot, modelID: modelID, transform: transform,
                               envelope: envelope, color: color(metadata)))
            if let component = body.header.component { covered.insert(component.slot) }
        }
        let skipped = board.components.ids.filter { !covered.contains($0.slot) && !options.omitted.contains($0.slot) }.compactMap { board.components[$0]?.designator }
        return .init(board: .init(rings: rings.map(counterClockwise), low: 0, high: thickness), holes: holes, parts: parts,
                     skipped: skipped, issues: issues)
    }
}
