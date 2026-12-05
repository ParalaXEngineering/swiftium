import Foundation
import SwiftiumModel

extension CompiledProject {
    /// The source sheet's resolver retained by this compile, including project and document system strings.
    public func schematicText(instance: Int) -> TextResolver { probeText[graph.sheetOf[instance]] }

    /// The selected variant's resolved drawing values by native part ID, scoped to a sheet file or channel copy.
    public func schematicVariantParameters(sheet: String, copy: String? = nil) -> [String: [String: String]] {
        var parameters: [String: [String: String]] = [:]
        for c in components {
            let instance = instances[c.instance]
            guard instance.sheet.caseInsensitiveCompare(sheet) == .orderedSame,
                  copy.map({ instance.path.caseInsensitiveCompare($0) == .orderedSame }) ?? true,
                  let uid = c.uniqueIDPath.split(separator: "\\").last else { continue }
            var values: [String: String] = [:]
            for key in schematicParameterNames[c.reference.uppercased()] ?? [] {
                values[key] = c.parameters.first { $0.key.caseInsensitiveCompare(key) == .orderedSame }?.value
            }
            if c.alternate != nil { values["Comment"] = c.comment }
            if !values.isEmpty { parameters[String(uid)] = values }
        }
        return parameters
    }
}

/// Explicit compiled-variant preview, as Altium draws it: a Not Fitted part greyed out with a cross over its body, an
/// alternate part in green. Sheet text (an "NF" note included) is never touched. Colours are configurable because projects
/// may omit drawing settings.
public struct SchematicVariantAppearance: Sendable {
    public var name: String
    public var notFittedUniqueIDs: Set<String>
    public var alternateUniqueIDs: Set<String>
    /// Parameter variations: a component's unique ID (upper-cased) to parameter name to its value in the variant, drawn in
    /// place of the sheet's (Altium shows the variant's values).
    public var parameters: [String: [String: String]]
    public var maskColor: SceneColor
    public var crossColor: SceneColor
    public var alternateColor: SceneColor
    public var issues: [String]
    public init(name:String,notFittedUniqueIDs:Set<String>,alternateUniqueIDs:Set<String> = [],parameters:[String:[String:String]] = [:],
                maskColor:SceneColor = .init(red:0.5,green:0.5,blue:0.5,alpha:0.5),
                crossColor:SceneColor = .init(red:1,green:0,blue:0),
                alternateColor:SceneColor = .init(red:0,green:0.6,blue:0),issues:[String] = []) {
        self.name = name; self.notFittedUniqueIDs = Set(notFittedUniqueIDs.map { $0.uppercased() })
        self.alternateUniqueIDs = Set(alternateUniqueIDs.map { $0.uppercased() })
        self.parameters = Dictionary(parameters.map { ($0.key.uppercased(), $0.value) }) { a, _ in a }
        self.maskColor = maskColor; self.crossColor = crossColor; self.alternateColor = alternateColor; self.issues = issues
    }

    /// A component's varied value of a parameter (by name, case-insensitively); a varied `=Name` value reads the varied
    /// parameters first.
    func value(_ name:String,of component:String) -> String? {
        guard let values = parameters[component.uppercased()] else { return nil }
        func lookup(_ n:String) -> String? { values.first { $0.key.caseInsensitiveCompare(n) == .orderedSame }?.value }
        guard let value = lookup(name) else { return nil }
        if value.first == "=", let referenced = lookup(value.dropFirst().trimmingCharacters(in:.whitespaces)), referenced.first != "=" { return referenced }
        return value
    }

    func apply(to objects:inout [PCBSceneObject],sheet:Schematic) -> [SceneIssue] {
        // Each varied part (Not Fitted wins over alternate) and every node it owns.
        var components:[SchematicNodeID:Bool] = [:], owners:[SchematicNodeID:SchematicNodeID] = [:]
        for id in sheet.nodes.ids {
            guard let node = sheet.nodes[id],node.record == .component else { continue }
            let uid = node.uniqueID.uppercased()
            if notFittedUniqueIDs.contains(uid) { components[id] = true } else if alternateUniqueIDs.contains(uid) { components[id] = false }
        }
        for id in sheet.nodes.ids {
            var owner:SchematicNodeID? = id
            while let current = owner {
                if components[current] != nil { owners[id] = current; break }
                owner = sheet.nodes[current]?.parent
            }
        }
        let background = objects.first(where: { $0.identity.schematic.map { sheet.nodes[$0]?.record == .sheet } ?? false })?.color ?? .init(red:1,green:1,blue:1)
        func blend(_ c:SceneColor,_ alpha:Float,over b:SceneColor) -> SceneColor {
            .init(red:c.red*alpha+b.red*(1-alpha),green:c.green*alpha+b.green*(1-alpha),blue:c.blue*alpha+b.blue*(1-alpha))
        }
        let masked = blend(maskColor,maskColor.alpha,over:background)
        var bodies:[SchematicNodeID:SceneBounds] = [:], alternates = Set<SchematicNodeID>()
        var result = issues.map { SceneIssue(message:$0) }
        for i in objects.indices {
            guard let id = objects[i].identity.schematic,let component = owners[id],let notFitted = components[component] else { continue }
            if case .image = objects[i].geometry {
                result.append(.init(message:"Variant masking of component-owned images unsupported",schematic:id));continue
            }
            guard notFitted else {
                // Fills are paled so the green lines and text drawn over them stay legible.
                if case .polygon = objects[i].geometry { objects[i].color = blend(alternateColor,0.3,over:.init(red:1,green:1,blue:1)) }
                else { objects[i].color = alternateColor }
                alternates.insert(component); continue
            }
            objects[i].color = masked
            if case .text = objects[i].geometry { continue }
            if sheet.nodes[id]?.record == .pin { continue }
            var bounds = bodies[component] ?? .empty
            for point in objects[i].geometry.boundsCorners { bounds.include(point) }
            bodies[component] = bounds
        }
        for component in sheet.drawingOrder where components[component] == true {
            guard let b = bodies[component],!b.isEmpty else {
                result.append(.init(message:"Not Fitted component has no visible symbol body",schematic:component));continue
            }
            // The cross spans the body (pins and text excluded), drawn after everything else.
            for (start,end) in [(ScenePoint(x:b.minX,y:b.minY),ScenePoint(x:b.maxX,y:b.maxY)),(ScenePoint(x:b.minX,y:b.maxY),ScenePoint(x:b.maxX,y:b.minY))] {
                objects.append(.init(identity:.schematic(component),layer:.schematic,geometry:.track(start:start,end:end,width:150_000),color:crossColor))
            }
        }
        result.append(.init(message:"Compiled variant \(name): \(bodies.count) Not Fitted symbols (grey, crossed), \(alternates.count) alternate parts (green); configurable preview drawing style used (project does not supply drawing settings)"))
        return result
    }
}
