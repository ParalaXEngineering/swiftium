import Foundation
import SwiftiumModel

public enum SchematicSceneBuilder {
    /// `designators` replaces the designator text of the listed components: a channel copy's physical designators (the
    /// multi-part letter is still added here).
    /// `text` resolves `=Name` special strings (texts, title block, text frames); `sourceName` is the sheet's file name.
    /// `variant` (nil: Base) is the one variant context: it names `=VariantName` too. `theme` recolours the build input only.
    /// `objects`: the sheet's owners and parameter values when known (`SheetDrag.objects`), else read from the whole sheet.
    /// `previous`: this build's scene of an earlier version of the sheet, built with the same other arguments, and the records
    /// that differ (`changedRecords`): the records whose drawing cannot have changed are copied from it (`scenePatch`), the
    /// same scene a full build gives; a change it cannot bound (the sheet record, a sheet parameter, an image, a variant)
    /// builds it whole.
    public static func build(_ stored: Schematic, fonts initialFonts: [SchematicFont] = [],
                             text textResolver: TextResolver = TextResolver(), sourceName: String? = nil,
                             variant: SchematicVariantAppearance? = nil, designators: [SchematicNodeID:String] = [:],
                             theme: SchematicTheme = .altium, objects known: SchematicObjects? = nil, excludingSheet: Bool = false, contacts knownContacts: SchematicContacts? = nil,
                             patching previous: (scene: SemanticScene, sheet: Schematic, changed: Set<SchematicNodeID>)? = nil) -> SemanticScene {
        let sheet = stored
        let typed = known?.over(sheet) ?? SchematicObjects(sheet)
        let reused = previous.flatMap { variant == nil && !excludingSheet ? Reuse($0.scene, from: $0.sheet, to: sheet, changed: $0.changed, objects: typed) : nil }
        WorkCount.record(reused == nil ? .scene : .scenePatch, sheet.document)
        let resolver = { var r = textResolver; r.variant = variant?.name; return r }()
        var objects: [PCBSceneObject] = [], issues: [SceneIssue] = [], bounds = SceneBounds.empty
        var images: [Data: SceneImagePixels] = [:], imageBytes = 128*1024*1024
        var fonts = initialFonts
                let unit = 100000.0
        // A library scene keeps an unknown name literally (`keepsUnknownLiteral`): a record without that column, not a problem.
        func resolve(_ value:String,owner:SchematicNodeID?) -> String? {
            resolver.resolve(value,owner:owner,in:typed,document:sourceName,variant:variant)
        }
        func point(_ p:SchematicPoint) -> ScenePoint { .init(x:Double(p.x),y:Double(p.y)) }
        func color(_ value:UInt32,_ alpha:Float = 1) -> SceneColor { .init(red:Float(value & 255)/255,green:Float((value>>8)&255)/255,blue:Float((value>>16)&255)/255,alpha:alpha) }
        func emit(_ id:SchematicNodeID,_ geometry:SceneGeometry,_ c:SceneColor) {
            objects.append(.init(identity:.schematic(id),layer:.schematic,geometry:geometry,color:c))
            for p in geometry.boundsCorners { bounds.include(p) }
        }
        func path(_ id:SchematicNodeID,_ points:[ScenePoint],_ width:Double,_ c:SceneColor,_ closed:Bool = false) {
            for (a,b) in zip(points,points.dropFirst()) { emit(id,.track(start:a,end:b,width:width),c) }
            if closed, let a = points.last, let b = points.first { emit(id,.track(start:a,end:b,width:width),c) }
        }
        func filled(_ id:SchematicNodeID,_ points:[ScenePoint],_ c:SceneColor,_ transparent:Bool = false) {
            do {
                emit(id,.polygon(contours:[points],mesh:try SceneTriangulation.triangulate([points])),c)
                // Altium's transparent fills use Darken, independently confirmed in production PDF graphics state.
                if transparent { objects[objects.count-1].blendMode = .darken }
            }
            catch { issues.append(.init(message:"Invalid schematic fill: \(error)",schematic:id)) }
        }
        /// `fontID` and `textColor` replace the node's font and colour (a pin's custom name or designator font).
        func text(_ id:SchematicNodeID,_ node:SchematicNode,_ value:String,_ anchor:ScenePoint? = nil,_ height:Double? = nil,_ rotation:Double? = nil,_ justification:Int? = nil,
                  fontID:Int? = nil,textColor:UInt32? = nil) {
            guard !value.isEmpty else { return }
            let fontID = fontID ?? node.font
            let index = fontID > 0 ? fontID-1 : 0, font = fonts.indices.contains(index) ? fonts[index] : SchematicFont()
            if fontID <= 0 { issues.append(.init(message:"Invalid font index \(fontID); substitute font used",schematic:id)) }
            let alignment = (0...8).contains(node.justification) ? node.justification : 0
            if alignment != node.justification { issues.append(.init(message:"Invalid text justification \(node.justification); default alignment used",schematic:id)) }
            let h = height ?? max(1,font.size)*unit
            var value = value.replacingOccurrences(of:"~1",with:"\n")
            if value.first == "=" {
                if let resolved = resolve(value,owner:node.parent) { value = resolved }
                else if !resolver.keepsUnknownLiteral { issues.append(.init(message:"Unresolved parameter text \(value) shown literally",schematic:id)) }
            }
            let annotation = [.pin,.sheetEntry,.powerPort,.port,.netLabel].contains(node.record) ? SchematicOverbar.decode(value) : (text:value,ranges:[])
            // Altium keeps glyphs readable: 180 and 270 degrees draw as 0 and 90 with the justification turned, and a
            // mirrored text (owned by a mirrored part) keeps its stored anchor and justification, glyphs unmirrored
            // (OpenRex PDF page 4: TP26 reads left to right from its location).
            let quarter = (node.orientation % 4 + 4) % 4
            let label = SceneText(anchor:anchor ?? point(node.location),height:h,strokeWidth:0,rotation:rotation ?? Double(quarter % 2)*90,mirrored:false,kind:1,font:font.name,text:annotation.text,justification:justification ?? (quarter >= 2 ? 8-alignment : alignment),bold:font.bold,italic:font.italic,underline:font.underline)
            emit(id,.text(label),color(textColor ?? node.color))
            for bar in SchematicOverbar.geometry(label,ranges:annotation.ranges) { emit(id,bar,color(textColor ?? node.color)) }
        }
        // What a port end can be wired to, as `SheetConnectivity` joins it: wire, bus and harness segments, hot spots of
        // the pins each component shows, and harness connector primary points. Built on the first port that needs it.
        var builtContacts: SchematicContacts?
        func contacts() -> SchematicContacts {
            if let knownContacts { return knownContacts }
            if builtContacts == nil { builtContacts = SchematicContacts(sheet, objects: typed) }
            return builtContacts!
        }
        func wired(_ q:SchematicPoint) -> Bool { contacts().touches(q) }
        /// I/O determines port tips; STYLE selects horizontal or vertical geometry. Unspecified ports are rectangles
        /// (owner K4). Sheet entries retain their existing STYLE fallback.
        func pointedEnds(_ node:SchematicNode,style:Int,inputAtStart:Bool) -> (start:Bool,end:Bool) {
            // A harness port or entry has no I/O type in Altium (not editable there): drawn bidirectional.
            if isHarness(node) { return (true,true) }
            return switch SchematicIOType(rawValue:Int(node.properties["IOTYPE"] ?? "") ?? 0) {
            case .input: (inputAtStart,!inputAtStart)
            case .output: (!inputAtStart,inputAtStart)
            case .bidirectional: (true,true)
            default: node.record == .port ? (false,false) : style & 3 == 0 ? (true,true) : (style & 1 != 0,style & 2 != 0)
            }
        }
        func isHarness(_ node:SchematicNode) -> Bool { !(node.properties["HARNESSTYPE"] ?? "").isEmpty }
        /// A harness port's or entry's colour: the touching harness line's, else Altium's default signal harness colour.
        func harnessColor(_ node:SchematicNode,at points:[SchematicPoint]) -> UInt32? {
            guard isHarness(node) || node.record == .port else { return nil }
            if let line = points.lazy.compactMap({ contacts().harnessColor(at:$0,in:sheet) }).first { return line }
            return isHarness(node) ? 15187117 : nil
        }
        // Each sheet symbol's or harness connector's entries, derived once per owner.
        var entries: [SchematicNodeID:SchematicEntry] = [:], entryOwners: Set<SchematicNodeID> = []
        func entry(_ id:SchematicNodeID,_ owner:SchematicNodeID?,_ owned:(SchematicNodeID) -> [SchematicEntry]?) -> SchematicEntry? {
            if let owner, entryOwners.insert(owner).inserted { for e in owned(owner) ?? [] { entries[e.id] = e } }
            return entries[id]
        }
        /// A port-like outline `length` long and `2*half` tall along `local`'s x axis, arrow ends `half` deep.
        func arrowOutline(_ local:(Double,Double) -> ScenePoint,length:Double,half:Double,start:Bool,end:Bool) -> [ScenePoint] {
            let arrow = min(half,length/2)
            var ps = [local(start ? arrow:0,-half),local(0,0),local(start ? arrow:0,half),
                      local(end ? length-arrow:length,half),local(length,0),local(end ? length-arrow:length,-half)]
            if !end { ps.remove(at:4) }
            if !start { ps.remove(at:1) }
            return ps
        }
        /// `ps` stroked in the node's line style. shortcut: observed 40/40 mil dashes and 20 mil dots; the dash-dot
        /// pattern (40 mil dash, dot 30 mil after it, 100 mil period) and other export patterns need reference validation.
        func styled(_ id:SchematicNodeID,_ node:SchematicNode,_ ps:[ScenePoint],_ lineWidth:Double,_ c:SceneColor,_ closed:Bool = false) {
            // The period and its marks in units: where each starts and how long it is (0: a dot).
            let patterns: [Int:(Double,[(Double,Double)])] = [1:(8,[(0,4)]),2:(2,[(0,0)]),3:(10,[(0,4),(7,0)])]
            guard let (period,marks) = patterns[node.lineStyle] else {
                path(id,ps,lineWidth,c,closed)
                if node.lineStyle != 0 { issues.append(.init(message:"Line style \(node.lineStyle) rendered solid",schematic:id)) }
                return
            }
            let stroke = node.lineStyle == 2 && node.properties["LINEWIDTH"] == nil ? unit*0.1 : lineWidth, step = unit*period
            let vertices = closed && !ps.isEmpty ? ps+[ps[0]] : ps
            let total = zip(vertices,vertices.dropFirst()).reduce(0.0) { $0+hypot($1.1.x-$1.0.x,$1.1.y-$1.0.y) }
            guard total.isFinite, total/step <= 100000 else {
                issues.append(.init(message:"Styled path exceeds display segment budget",schematic:id)); return
            }
            var distance = 0.0
            for (a,b) in zip(vertices,vertices.dropFirst()) {
                let length = hypot(b.x-a.x,b.y-a.y)
                guard length > 0 else { continue }
                func at(_ t:Double) -> ScenePoint { .init(x:a.x+(b.x-a.x)*t/length,y:a.y+(b.y-a.y)*t/length) }
                var offset = -distance.truncatingRemainder(dividingBy:step)
                while offset < length {
                    for (start,size) in marks.map({ (offset+$0.0*unit,$0.1*unit) }) where start < length {
                        if size == 0 {
                            if start >= 0 { emit(id,.pad(center:at(start),size:.init(x:stroke,y:stroke),rotation:0,shape:1,cornerRadius:0),c) }
                        } else if start+size > 0 { path(id,[at(max(0,start)),at(min(length,start+size))],stroke,c) }
                    }
                    offset += step
                }
                distance += length
            }
        }
        for id in sheet.drawingOrder {
            guard let storedNode = sheet.nodes[id] else { continue }
            if excludingSheet, case let .sheet(_, _, table) = storedNode.content { fonts = table; continue }
            if storedNode.hidden { continue }
            // The part/display mode test uses the component's direct member: a pin parameter (Altium writes part -1, mode 0
            // on every one) shows on its pin's part and display mode.
            var owner = storedNode.parent, member = storedNode, visible = true
            while let parent = owner, let parentNode = sheet.nodes[parent] {
                if case let .component(part,mode,_) = parentNode.content {
                    if (member.part != -1 && member.part != part) || member.displayMode != mode { visible = false }
                }
                member = parentNode
                if parentNode.record == .template,
                   let root = sheet.drawingOrder.first.flatMap({sheet.nodes[$0]}),root.properties["SHOWTEMPLATEGRAPHICS"]?.uppercased() == "F" { visible = false }
                owner = parentNode.parent
            }
            guard visible else { continue }
            if let reused, let (drawn, noted) = reused.runs(of: id, storedNode) {
                if case let .sheet(_, _, table) = storedNode.content { fonts = table }
                for object in reused.scene.objects[drawn] { objects.append(object); for p in object.geometry.boundsCorners { bounds.include(p) } }
                issues += reused.scene.issues[noted]
                continue
            }
            let node = theme.applied(to: storedNode)
            let p = point(node.location), c = color(node.color)
            // shortcut: provisional 4/10/20/40 mil width table from spec10; replace after independent Altium references.
            let width = [40000.0,100000,200000,400000][max(0,min(3,node.lineWidth))]
            let drawsStyle = switch node.content { case .path,.rectangle,.ellipse: true; case .arc: node.record != .pie; default: false }
            if node.lineStyle != 0, !drawsStyle { issues.append(.init(message:"Line style \(node.lineStyle) rendered solid",schematic:id)) }
            switch node.content {
            case let .sheet(w,h,table):
                fonts = table
                let corners = [ScenePoint(x:0,y:0),.init(x:Double(w),y:0),.init(x:Double(w),y:Double(h)),.init(x:0,y:Double(h))]
                filled(id,corners,color(node.properties["AREACOLOR"] == nil ? 16777215 : node.areaColor))
                let frame = SchematicSheetFrame.build(node:node,width:w,height:h,fonts:table,
                                                     field:{ resolver.field($0,sheet:id,in:typed) },sourceName:sourceName)
                for geometry in frame.geometry { emit(id,geometry,c) }
                issues += frame.issues.map { .init(message:$0,schematic:id) }
            case let .image(corner):
                let name = node.properties["FILENAME"] ?? ""
                guard let data = sheet.imageAssets[name] else {
                    issues.append(.init(message:sheet.imageProblems[name] ?? "Linked image unavailable: \(name)",schematic:id)); break
                }
                do {
                    let q = point(corner)
                    guard q.x > p.x, q.y > p.y, (0...3).contains(node.orientation),
                          (Double(node.properties["ROTATIONANGLE"] ?? "0") ?? .nan) == 0 else {
                        throw SceneImagePixels.Failure("Invalid image box or unsupported free rotation")
                    }
                    let pixels: SceneImagePixels
                    if let cached = images[data] { pixels = cached }
                    else { pixels = try SceneImagePixels.shared(encoded:data,byteBudget:imageBytes); images[data] = pixels; imageBytes -= pixels.rgba.count }
                    if pixels.sourceWidth != pixels.width || pixels.sourceHeight != pixels.height {
                        issues.append(.init(message:"Image \(name) downsampled from \(pixels.sourceWidth)x\(pixels.sourceHeight) to \(pixels.width)x\(pixels.height) for bounded 4096-pixel textures",schematic:id))
                    }
                    var size = ScenePoint(x:q.x-p.x,y:q.y-p.y)
                    if ["T","TRUE"].contains(node.properties["KEEPASPECT"]?.uppercased() ?? "") {
                        let ratio = Double(pixels.sourceWidth)/Double(pixels.sourceHeight)
                        if size.x/size.y > ratio { size.x = size.y*ratio } else { size.y = size.x/ratio }
                    }
                    let image = SceneImage(pixels:pixels,center:.init(x:(p.x+q.x)/2,y:(p.y+q.y)/2),size:size,
                                           rotation:Double(node.orientation)*90,mirrored:node.mirrored)
                    let corners = [p,ScenePoint(x:q.x,y:p.y),q,ScenePoint(x:p.x,y:q.y)]
                    if node.solid { filled(id,corners,color(node.areaColor),node.transparent) }
                    emit(id,.image(image),.init(red:1,green:1,blue:1))
                    if node.properties["SHOWBORDER"]?.uppercased() == "T" { path(id,corners,width,c,true) }
                } catch { issues.append(.init(message:"Image \(name): \(error)",schematic:id)) }
            case .component: break
            case .container:
                guard node.record == .parameterSet else { break }
                let angle = Double(node.orientation)*Double.pi/2
                func local(_ x:Double,_ y:Double) -> ScenePoint { .init(x:p.x+(x*cos(angle)-y*sin(angle))*unit,y:p.y+(x*sin(angle)+y*cos(angle))*unit) }
                let style = Int(node.properties["STYLE"] ?? "0") ?? 0
                if style == 1 {
                    // ponytail: Tiny marker dimensions are estimated; refine against a measured Altium export.
                    path(id,[p,local(2,0)],unit,c)
                    emit(id,.arc(center:local(4,0),radius:unit*2,startAngle:0,endAngle:360,width:unit),c)
                } else if style != 0 {
                    issues.append(.init(message:"Directive style \(style) unsupported",schematic:id))
                } else if node.properties["NAME"]?.uppercased() == "DIFFPAIR" {
                    path(id,[local(0,0),local(5,5)],unit*0.1,c)
                    path(id,[local(5,5),local(9,5),local(11,3),local(15,3),local(17,5),local(21,5)],unit,c)
                    path(id,[local(5,7.5),local(9,7.5),local(11,9.5),local(15,9.5),local(17,7.5),local(21,7.5)],unit,c)
                } else {
                    path(id,[p,local(6,0)],unit,c)
                    emit(id,.arc(center:local(12,0),radius:unit*6,startAngle:0,endAngle:360,width:unit),c)
                    text(id,node,"i",local(12,0),unit*10,0,4)
                }
            case let .path(points,closed):
                let ps = node.record == .bezier ? SchematicCurves.bezier(points.map(point)) : points.map(point)
                if closed && node.solid { filled(id,ps,color(node.areaColor),node.transparent) }
                let lineWidth = width*(node.record == .bus ? 4 : node.record == .signalHarness ? 2 : 1)
                styled(id,node,ps,lineWidth,c,closed)
                // Line-end shapes at the end vertices, pointing along their segments. shortcut: the size (2 units per
                // LINESHAPESIZE step, plus the line width) is an estimate without a measured Altium drawing.
                let shapeSize = unit*2*Double(max(0,min(3,Int(node.properties["LINESHAPESIZE"] ?? "0") ?? 0))+1)+lineWidth
                for (key,tip,from) in closed || ps.count < 2 ? [] : [("STARTLINESHAPE",ps[0],ps[1]),("ENDLINESHAPE",ps[ps.count-1],ps[ps.count-2])] {
                    let shape = Int(node.properties[key] ?? "0") ?? 0, length = hypot(tip.x-from.x,tip.y-from.y)
                    guard shape != 0, length > 0 else { continue }
                    let dx = (tip.x-from.x)/length, dy = (tip.y-from.y)/length
                    // `back` shape sizes from the tip along the segment, `side` across it.
                    func at(_ back:Double,_ side:Double) -> ScenePoint { .init(x:tip.x-(dx*back+dy*side)*shapeSize,y:tip.y-(dy*back-dx*side)*shapeSize) }
                    switch shape {
                    case 1,2,3,4:
                        // An arrow points at the end vertex; a tail opens towards it.
                        let v = shape <= 2 ? [at(1,0.5),tip,at(1,-0.5)] : [at(0,0.5),at(1,0),at(0,-0.5)]
                        if shape % 2 == 0 { filled(id,v,c) }
                        path(id,v,lineWidth,c,shape % 2 == 0)
                    case 5: emit(id,.pad(center:tip,size:.init(x:shapeSize,y:shapeSize),rotation:0,shape:1,cornerRadius:0),c)
                    case 6: filled(id,[at(-0.5,0.5),at(0.5,0.5),at(0.5,-0.5),at(-0.5,-0.5)],c)
                    default: issues.append(.init(message:"Line end shape \(shape) unsupported",schematic:id))
                    }
                }
            case let .rectangle(corner):
                let q = point(corner)
                var corners = [p,.init(x:q.x,y:p.y),q,.init(x:p.x,y:q.y)]
                var noteFold: [ScenePoint] = []
                if node.record == .note {
                    let left = min(p.x,q.x), right = max(p.x,q.x), bottom = min(p.y,q.y), top = max(p.y,q.y)
                    if node.properties["COLLAPSED"]?.uppercased() == "T" {
                        // Altium's collapsed icon is the small triangle at the note's top-left, without text or paper.
                        let icon = [ScenePoint(x:left+unit,y:top-unit*5),.init(x:left+unit*5,y:top-unit*5),.init(x:left+unit*3,y:top-unit*2)]
                        filled(id,icon,color(node.areaColor)); path(id,icon,width,c,true)
                        break
                    }
                    // ponytail: cap folds at half a tiny frame; otherwise use the 100 mil measured in a real board PDF.
                    let fold = min(unit*10,(right-left)/2,(top-bottom)/2)
                    corners = [.init(x:left,y:bottom),.init(x:right,y:bottom),.init(x:right,y:top-fold),
                               .init(x:right-fold,y:top),.init(x:left,y:top)]
                    noteFold = [.init(x:right-fold,y:top),.init(x:right-fold,y:top-fold),.init(x:right,y:top-fold)]
                }
                if node.record == .roundRectangle {
                    corners = SchematicCurves.roundedRectangle(p,q,radiusX:Double(node[coordinate:"CORNERXRADIUS"]),radiusY:Double(node[coordinate:"CORNERYRADIUS"]))
                }
                if node.record == .harnessConnector {
                    // Altium's harness side is a bracket pointing at the harness, its tip at the primary connection
                    // position (from the top, or the left on top/bottom sides), where the signal harness ends; the body is
                    // always filled. shortcut: 5 unit bracket depth is an estimate without an Altium reference.
                    let side = SchematicSide(rawValue:Int(node.properties["HARNESSCONNECTORSIDE"] ?? "") ?? 0) ?? .left
                    let vertical = side == .top || side == .bottom
                    let depth = vertical ? p.y-q.y : q.x-p.x, along = vertical ? q.x-p.x : p.y-q.y
                    let position = (Double(node.properties["PRIMARYCONNECTIONPOSITION"].flatMap { Int($0) } ?? 0)*unit
                        + Double(node.properties["PRIMARYCONNECTIONPOSITION_FRAC"].flatMap { Int($0) } ?? 0))
                    let tip = min(max(0,position),along), bracket = min(unit*5,depth/2)
                    func local(_ x:Double,_ y:Double) -> ScenePoint {
                        switch side { case .left: .init(x:p.x+x,y:p.y-y); case .right: .init(x:q.x-x,y:p.y-y)
                                      case .top: .init(x:p.x+y,y:p.y-x); case .bottom: .init(x:p.x+y,y:q.y+x) }
                    }
                    corners = [local(bracket,0),local(depth,0),local(depth,along),local(bracket,along),local(0,tip)]
                    filled(id,corners,color(node.areaColor))
                } else if node.solid || node.record == .note { filled(id,corners,color(node.areaColor),node.transparent) }
                if node.record == .textFrame || node.record == .note {
                    if node.record == .note || node.properties["SHOWBORDER"]?.uppercased() == "T" { styled(id,node,corners,width,c,true) }
                    let fontIndex = node.font > 0 ? node.font-1 : 0
                    let font = fonts.indices.contains(fontIndex) ? fonts[fontIndex] : SchematicFont()
                    // A frame whose whole text is a special string shows its value (no corpus frame has one; unverified).
                    var frameText = node.properties["TEXT"] ?? ""
                    if frameText.first == "=" {
                        if let resolved = resolve(frameText,owner:node.parent) { frameText = resolved }
                        else if !resolver.keepsUnknownLiteral { issues.append(.init(message:"Unresolved parameter text \(frameText) shown literally",schematic:id)) }
                    }
                    if !noteFold.isEmpty {
                        // Altium's PDF fold colours are the note's RGB mixed 1:4 with #EFEFEF, truncated to bytes.
                        func tint(_ shift: UInt32) -> Float { Float(((node.areaColor >> shift & 255)+4*239)/5)/255 }
                        filled(id,noteFold,.init(red:tint(0),green:tint(8),blue:tint(16)))
                        path(id,noteFold,width,color(0xBFBFBF),true)
                    }
                    let fold = noteFold.isEmpty ? 0 : noteFold[2].x-noteFold[0].x
                    let layout = SchematicTextFrame.layout(node:node,text:frameText,corner:q,font:font,fold:fold)
                    for line in layout.texts { emit(id,.text(line),color(UInt32(node.properties["TEXTCOLOR"] ?? "0") ?? 0)) }
                    issues += layout.issues.map { .init(message:$0,schematic:id) }
                } else { styled(id,node,corners,width,c,true) }
            case let .ellipse(rx,ry):
                let yRadius = ry == 0 ? rx : ry
                guard rx > 0,yRadius > 0 else { issues.append(.init(message:"Nonpositive ellipse radius omitted",schematic:id)); break }
                let ps = (0..<96).map { i in let a = Double(i)*2*Double.pi/96; return ScenePoint(x:p.x+Double(rx)*cos(a),y:p.y+Double(yRadius)*sin(a)) }
                if node.solid { filled(id,ps,color(node.areaColor),node.transparent) }; styled(id,node,ps,width,c,true)
            case let .arc(rx,ry,start,end):
                guard rx > 0,ry > 0 else { issues.append(.init(message:"Nonpositive arc radius omitted",schematic:id)); break }
                if node.record == .pie {
                    // A sector: the arc and both radii, filled when solid.
                    let ps = [p] + SchematicCurves.ellipticalArc(center:p,radiusX:Double(rx),radiusY:Double(rx),start:start,end:end)
                    if node.solid { filled(id,ps,color(node.areaColor),node.transparent) }
                    path(id,ps,width,c,true)
                } else if rx == ry,node.lineStyle == 0 { emit(id,.arc(center:p,radius:Double(rx),startAngle:start,endAngle:end,width:width),c) }
                else { styled(id,node,SchematicCurves.ellipticalArc(center:p,radiusX:Double(rx),radiusY:Double(ry),start:start,end:end),width,c) }
            case let .text(value):
                if node.record == .parameter, let parent = node.parent.flatMap({sheet.nodes[$0]}) {
                    if parent.record == .implementationParameters { continue }
                    // A hidden pin (the same bit as the pin case below) draws none of its parameters.
                    if case let .pin(_,flags,_,_) = parent.content, flags & 4 != 0 { continue }
                }
                // A directive's PCB rule parameter holds an encoded rule (`UNIONINDEX=0~1RULEKIND=...`) and is not shown on
                // the sheet even without ISHIDDEN (owner check in Altium, Urukul CTRL_LOGIC).
                if node.record == .parameter, node.parent.flatMap({sheet.nodes[$0]})?.record == .parameterSet,
                   node.properties["NAME"]?.caseInsensitiveCompare("Rule") == .orderedSame { continue }
                var displayed = value
                if node.record == .designator, let physical = node.parent.flatMap({ designators[$0] }) { displayed = physical }
                // A parameter the variant varies shows its variant value; expression terms use the same component overrides.
                if node.record == .parameter, let variant, let owner = node.parent.flatMap({ sheet.nodes[$0] }) {
                    if let name = node.properties["NAME"], let varied = variant.value(name, of: owner.uniqueID) { displayed = varied }
                }
                // SHOWNAME draws `Name: Value`, the value resolved first.
                if node.record == .parameter, node.properties["SHOWNAME"]?.uppercased() == "T", let name = node.properties["NAME"] {
                    if displayed.first == "=" {
                        if let resolved = resolve(displayed,owner:node.parent) { displayed = resolved }
                        else if !resolver.keepsUnknownLiteral { issues.append(.init(message:"Unresolved parameter text \(displayed) shown literally",schematic:id)) }
                    }
                    displayed = name + ": " + displayed
                }
                if node.record == .designator, let component = node.parent.flatMap(typed.component) {
                    if let letter = SchematicComponent.partLetter(component.currentPart,of:component.partCount) { displayed += letter }
                    else if component.partCount > 1, component.currentPart > 26 { issues.append(.init(message:"Multipart designator suffix above Z unverified",schematic:id)) }
                }
                text(id,node,displayed)
            case let .junction(size):
                let diameter = unit*Double([4,8,12,16][Int(max(0,min(3,size)))])
                emit(id,.pad(center:p,size:.init(x:diameter,y:diameter),rotation:0,shape:1,cornerRadius:0),c)
            case let .pin(length,flags,name,designator):
                if flags & 4 != 0 { continue }
                guard length >= 0 else { issues.append(.init(message:"Negative pin length omitted",schematic:id)); break }
                let angle = Double(flags & 3)*Double.pi/2, dx = cos(angle),dy = sin(angle)
                let end = ScenePoint(x:p.x+Double(length)*dx,y:p.y+Double(length)*dy)
                emit(id,.track(start:p,end:end,width:width),c)
                // Custom name and designator settings (SchLib PinTextData): 0x10 a font and colour of their own (drawn at
                // that font's size); 0x01 a position `margin` from the body edge along the pin, into the body for the name and
                // out along the pin for the designator, turned by (flags >> 2) & 3 quarters from the pin (0x02: from the
                // component). shortcut: the custom position follows the format notes, not a measured Altium drawing.
                func pinText(_ field:String,_ value:String,_ standard:ScenePoint,_ standardJustification:Int?,_ outward:Double) {
                    let custom = Int(node.properties["PIN\(field)_POSITIONCONGLOMERATE"] ?? "") ?? 0
                    let fontID = custom & 0x10 != 0 ? Int(node.properties[field+"_CUSTOMFONTID"] ?? "") ?? 1 : nil
                    let textColor = custom & 0x10 != 0 ? UInt32(node.properties[field+"_CUSTOMCOLOR"] ?? "") ?? 0 : nil
                    guard custom & 1 != 0 else { return text(id,node,value,standard,nil,Double(flags & 1)*90,standardJustification,fontID:fontID,textColor:textColor) }
                    let margin = Double(node[coordinate:field+"_CUSTOMPOSITION_MARGIN"])*outward
                    // Readable glyphs: a half turn keeps the angle and reverses which end of the text sits at the anchor.
                    let turns = ((custom & 2 == 0 ? flags & 3 : 0)+(custom >> 2) & 3) % 4, angle = Double(turns % 2)*Double.pi/2
                    let side = outward*(turns >= 2 ? -1 : 1), along = (cos(angle)*dx+sin(angle)*dy)*side, up = (cos(angle)*dy-sin(angle)*dx)*side
                    // Along the pin the text starts at the anchor and runs away from the body edge (the name centred on the pin
                    // line, the designator above it); across the pin it is centred and its near edge sits on the anchor.
                    var justification = abs(along) > 0.5 ? (along > 0 ? 0 : 2)+(outward < 0 ? 3 : 0) : (up > 0 ? 1 : 7)
                    if turns >= 2 { justification = 8-justification }
                    text(id,node,value,.init(x:p.x+margin*dx,y:p.y+margin*dy),nil,Double(turns % 2)*90,justification,fontID:fontID,textColor:textColor)
                }
                // Standard texts, measured on Altium PDFs (OpenRex: 2,000+ pins): drawn in the pin's font (FONTID,
                // default 1, the system font); the name 7 units into the body, centred on the pin line, its far end at the anchor;
                // the designator's near end 8 units out from the body edge whatever the pin length, its cell bottom on the pin line.
                // Vertical pins turn both texts 90 degrees, so the designator sits left of the pin.
                if flags & 8 != 0 { pinText("NAME",name,.init(x:p.x-unit*7*dx,y:p.y-unit*7*dy),(flags & 2 == 0 ? 5 : 3),-1) }
                if flags & 16 != 0 { pinText("DESIGNATOR",designator,.init(x:p.x+unit*8*dx,y:p.y+unit*8*dy),(flags & 2 == 0 ? 0 : 2),1) }
                func local(_ x:Double,_ y:Double) -> ScenePoint { .init(x:p.x+(x*dx-y*dy)*unit,y:p.y+(x*dy+y*dx)*unit) }
                let symbolWidth = (Int(node.properties["SYMBOL_LINEWIDTH"] ?? "0") ?? 0) == 0 ? unit*0.1 : unit
                let outer = Int(node.properties["SYMBOL_OUTER"] ?? node.properties["SYMBOL_OUTSIDE"] ?? "0") ?? 0
                let inner = Int(node.properties["SYMBOL_INNER"] ?? node.properties["SYMBOL_INSIDE"] ?? "0") ?? 0
                let innerEdge = Int(node.properties["SYMBOL_INNEREDGE"] ?? "0") ?? 0
                let outerEdge = Int(node.properties["SYMBOL_OUTEREDGE"] ?? "0") ?? 0
                if [2,33,34].contains(outer) {
                    // The flow glyph sits at the symbol body end, not the electrical connection end.
                    let points:[ScenePoint] = outer == 2 ? [local(6,2),p,local(6,-2)] :
                        outer == 33 ? [local(0,2),local(6,0),local(0,-2)] : [p,local(3,2),local(6,0),local(3,-2)]
                    filled(id,points,.init(red:1,green:1,blue:1)); path(id,points,symbolWidth,c,true)
                }
                if innerEdge == 3 { path(id,[local(0,3),local(-6,0),local(0,-3)],symbolWidth,c) }
                if outerEdge == 1 {
                    emit(id,.pad(center:local(3,0),size:.init(x:unit*6,y:unit*6),rotation:0,shape:1,cornerRadius:0),.init(red:1,green:1,blue:1))
                    emit(id,.arc(center:local(3,0),radius:unit*3,startAngle:0,endAngle:360,width:symbolWidth),c)
                }
                // The other IEEE glyphs the pin's Symbols section offers, as strokes in units: x along the pin from the
                // body edge (negative inside the body), y across it; inside symbols sit in the body next to the edge. shortcut:
                // shapes follow the IEEE/ANSI logic symbols, not a measured Altium drawing; an inside symbol and a clock overlap.
                let diamond = [(-3.5,1.5),(-5.5,0),(-3.5,-1.5),(-1.5,0)], strokes: [Int:[([(Double,Double)],Bool)]] = [
                    8:[([(-5.5,2),(-2,2),(-2,-2)],false)], 32:[(diamond,true)], 9:[(diamond,true),([(-5.5,-2),(-1.5,-2)],false)],
                    22:[(diamond,true),([(-5.5,-2),(-1.5,-2)],false),([(-5.5,0),(-1.5,0)],false)], 23:[(diamond,true),([(-5.5,2),(-1.5,2)],false)],
                    24:[(diamond,true),([(-5.5,2),(-1.5,2)],false),([(-5.5,0),(-1.5,0)],false)], 10:[([(-5.5,1.5),(-1.5,1.5),(-3.5,-1.5)],true)],
                    11:[([(-5.5,2),(-5.5,-2),(-1.5,0)],true)], 12:[([(-6,-1.5),(-5,-1.5),(-5,1.5),(-2.5,1.5),(-2.5,-1.5),(-1.5,-1.5)],false)],
                    13:[([(-6,-1.5),(-3,-1.5),(-3,1.5)],false),([(-4.5,-1.5),(-4.5,1.5),(-1.5,1.5)],false)],
                    30:[([(-1.5,0),(-5.5,0)],false),([(-4.5,1),(-5.5,0),(-4.5,-1)],false)]]
                let edges: [Int:[([(Double,Double)],Bool)]] = [4:[([(0,0),(0,2),(6,0)],true)], 17:[([(0,2),(6,0)],false)]]
                let outside: [Int:[([(Double,Double)],Bool)]] = [5:[([(1,0),(2,1.5),(3,0),(4,-1.5),(5,0)],false)], 6:[([(1,-2),(5,2)],false),([(1,2),(5,-2)],false)],
                                                                25:[([(2.5,-2),(2.5,2)],false),([(3.5,-2),(3.5,2)],false),([(1.5,0.7),(4.5,0.7)],false),([(1.5,-0.7),(4.5,-0.7)],false)]]
                for (points,closed) in (strokes[inner] ?? [])+(edges[outerEdge] ?? [])+(outside[outer] ?? []) { path(id,points.map { local($0.0,$0.1) },symbolWidth,c,closed) }
                if node.properties["ELECTRICAL"] == "1", outer == 0 {
                    // OpenRex's I/O glyph follows the inversion bubble (or an active-low edge), so both marks stay visible.
                    let offset = [1,4,17].contains(outerEdge) ? 6.0 : 0
                    for triangle in [[local(offset,0),local(offset+6,2),local(offset+6,-2)],
                                     [local(offset+7,2),local(offset+13,0),local(offset+7,-2)]] {
                        filled(id,triangle,.init(red:1,green:1,blue:1)); path(id,triangle,symbolWidth,c,true)
                    }
                }
                if (inner != 0 && strokes[inner] == nil) || (![0,2,33,34].contains(outer) && outside[outer] == nil) || ![0,3].contains(innerEdge) || (![0,1].contains(outerEdge) && edges[outerEdge] == nil) {
                    issues.append(.init(message:"Additional pin decorations unsupported",schematic:id))
                }
            case let .power(name,style):
                // Altium's power symbols in units, y pointing away from the hot spot, as measured on Altium PDFs: bar and
                // power ground (OpenRex), arrow, signal ground and circle (ODrive v3.5), earth (Einsy Rambo), circle (DM3370).
                // 10 mil strokes, the circle in the thinnest pen. The name sits against the symbol's far end (`extent`), its
                // text cell touching it above or below, 2 units clear beside it. shortcut: wave (3) and the cross-sheet
                // connector are estimates (no reference) and the GOST styles (7-10) draw as their plain counterparts.
                let quarter = (node.orientation % 4 + 4) % 4, a = (Double(quarter)-1)*Double.pi/2
                func local(_ x:Double,_ y:Double) -> ScenePoint { .init(x:p.x+(x*cos(a)-y*sin(a))*unit,y:p.y+(x*sin(a)+y*cos(a))*unit) }
                func line(_ ps:[(Double,Double)],_ closed:Bool = false) { path(id,ps.map { local($0.0,$0.1) },unit,c,closed) }
                var extent = 10.0
                if node.properties["ISCROSSSHEETCONNECTOR"]?.uppercased() == "T" {
                    // Its STYLE is a separate left/right enum; reverse the chevrons within the same envelope.
                    let tip = style == 1 ? 0.0 : 4, wing = 4-tip
                    for y0 in [0.0,4] { line([(-4,y0+wing),(0,y0+tip),(4,y0+wing)]) }
                    extent = 8
                } else {
                    let shape = (7...10).contains(style) ? [1,4,6,2][style-7] : style
                    line([(0,0),(0,[0,1].contains(shape) ? 4 : 10)])
                    switch shape {
                    case 0: emit(id,.arc(center:local(0,7),radius:unit*3,startAngle:0,endAngle:360,width:unit*0.1),c)
                    case 1: line([(-3,4),(3,4),(0,10)],true)
                    case 3:
                        line((0...8).map { (Double($0)*1.25-5,10+1.5*sin(Double($0)*Double.pi/4)) }); extent = 11.5
                    case 4: for (y,half) in [(10.0,10.0),(13,7),(16,4),(19,1)] { line([(-half,y),(half,y)]) }; extent = 20
                    case 5: line([(-10,10),(10,10),(0,20)],true); extent = 20
                    case 6: line([(-10,10),(10,10)]); for x in [-10.0,0,10] { line([(x,10),(x+5,20)]) }; extent = 20
                    default:
                        line([(-5,10),(5,10)])
                        if shape != 2 { issues.append(.init(message:"Power style \(style) uses disclosed bar approximation",schematic:id)) }
                    }
                }
                if node.properties["SHOWNETNAME"]?.uppercased() != "F" {
                    text(id,node,name,local(0,quarter % 2 == 1 ? extent : extent+2),nil,0,[3,1,5,7][quarter])
                }
            case let .port(name,w,h,style):
                guard (0...7).contains(style), w > 0, h > 0 else {
                    issues.append(.init(message:"Invalid port dimensions/style omitted",schematic:id)); break
                }
                let vertical = style >= 4, length = Double(w), half = Double(h)/2
                func local(_ x:Double,_ y:Double) -> ScenePoint { vertical ? .init(x:p.x+y,y:p.y-x) : .init(x:p.x+x,y:p.y+y) }
                // The wire end decides which end an input or output points at; unwired or wired at both, the location end.
                let otherEnd = SchematicPort(id,node)?.otherEnd ?? node.location
                // Connected to a harness, a port takes that harness line's colour for fill and border, and is drawn
                // bidirectional whatever its I/O type.
                let harness = harnessColor(node,at:[node.location,otherEnd])
                let ends = harness != nil ? (start:true,end:true) : pointedEnds(node,style:style,inputAtStart:!(wired(otherEnd) && !wired(node.location)))
                let ps = arrowOutline(local,length:length,half:half,start:ends.start,end:ends.end)
                filled(id,ps,harness.map { color($0) } ?? color(node.areaColor))
                let border = node.properties["BORDERWIDTH"].flatMap(Int.init).map { [10000.0,100000,200000,400000][max(0,min(3,$0))] } ?? unit*0.1
                path(id,ps,border,harness.map { color($0) } ?? c,true)
                if node.properties["PORTNAMEISHIDDEN"]?.uppercased() != "T" {
                    let alignment = Int(node.properties["ALIGNMENT"] ?? node.properties["ALIGMENT"] ?? "0") ?? 0
                    let inset = min(Double(h),length/2)
                    let x = alignment == 1 ? inset : alignment == 2 ? length-inset : length/2
                    var label = node
                    label.color = UInt32(node.properties["TEXTCOLOR"] ?? "") ?? node.color
                    text(id,label,name,local(x,0),nil,vertical ? 90:0,alignment == 1 ? (vertical ? 5:3) : alignment == 2 ? (vertical ? 3:5) : 4)
                }
            case .unsupported:
                if node.record == .noERC {
                    // ponytail: glyphs are estimates until native Altium glyph references are available.
                    let quarter = (node.orientation % 4 + 4) % 4, angle = Double(quarter)*Double.pi/2
                    func local(_ x: Double, _ y: Double) -> ScenePoint { .init(x: p.x+(x*cos(angle)-y*sin(angle))*unit, y: p.y+(x*sin(angle)+y*cos(angle))*unit) }
                    let symbol = (node.properties["SYMBOL"] ?? "Thin Cross").lowercased()
                    switch symbol {
                    case "checkbox":
                        path(id,[local(-4,-4),local(4,-4),local(4,4),local(-4,4)],unit*0.1,c,true)
                        path(id,[local(-3,0),local(-1,-2),local(3,3)],unit*0.1,c)
                    case "triangle":
                        path(id,[local(-4,-4),local(4,-4),local(0,4)],unit*0.1,c,true)
                    default:
                        let half = symbol == "small cross" ? 2.0 : 4.0, width = symbol == "thick cross" ? 0.4 : 0.1
                        path(id,[local(-half,-half),local(half,half)],unit*width,c)
                        path(id,[local(-half,half),local(half,-half)],unit*width,c)
                    }
                } else if node.record == .sheetEntry, let entry = entry(id,node.parent,{ typed.sheetSymbol($0)?.entries }) {
                    // A small port-like outline inside the symbol against its edge, pointed by I/O type as ports are (an
                    // input points into the symbol) in its ARROWKIND, then the name. shortcut: 10 x 6 unit outline, 2 unit
                    // gap and the Triangle / Arrow / Arrow Tail shapes are estimates; no sheet entry in the PDF references yet.
                    let side = entry.side ?? .left, e = point(entry.location)
                    let (dx,dy): (Double,Double) = switch side { case .left: (1,0); case .right: (-1,0); case .top: (0,-1); case .bottom: (0,1) }
                    func local(_ x:Double,_ y:Double) -> ScenePoint { .init(x:e.x+(x*dx-y*dy)*unit,y:e.y+(x*dy+y*dx)*unit) }
                    let style = Int(node.properties["STYLE"] ?? "") ?? 0, flipped = side == .right || side == .bottom
                    let styleEnds = flipped ? (style & 1) << 1 | (style & 2) >> 1 : style & 3
                    let ends = pointedEnds(node,style:styleEnds,inputAtStart:false)
                    let area = harnessColor(node,at:[]).map { color($0) } ?? color(node.areaColor), edge = harnessColor(node,at:[]).map { color($0) } ?? c
                    switch node.properties["ARROWKIND"]?.trimmingCharacters(in:.whitespaces).lowercased() ?? "" {
                    case "triangle","1":
                        // The pointed ends alone: a triangle, a diamond at both ends, a box at neither.
                        let ps: [ScenePoint] = switch (ends.start,ends.end) {
                        case (true,true): [local(0,0),local(5,3),local(10,0),local(5,-3)]
                        case (false,true): [local(0,-3),local(0,3),local(10,0)]
                        case (true,false): [local(10,-3),local(10,3),local(0,0)]
                        case (false,false): [local(0,-3),local(0,3),local(10,3),local(10,-3)]
                        }
                        filled(id,ps,area); path(id,ps,unit*0.1,edge,true)
                    case let kind where ["arrow","2","arrow tail","3"].contains(kind):
                        // A shaft with an open head at each pointed end; Arrow Tail adds a tail mark (a head turned the
                        // same way) at an unpointed end of a one-way entry.
                        func chevron(_ tip:Double,_ s:Double) { path(id,[local(tip-s*3,3),local(tip,0),local(tip-s*3,-3)],unit*0.1,c) }
                        path(id,[local(0,0),local(10,0)],unit*0.1,c)
                        if ends.end { chevron(10,1) }
                        if ends.start { chevron(0,-1) }
                        if kind == "arrow tail" || kind == "3", ends.start != ends.end { ends.end ? chevron(3,1) : chevron(7,-1) }
                    default:
                        let ps = arrowOutline(local,length:10,half:3,start:ends.start,end:ends.end)
                        filled(id,ps,area); path(id,ps,unit*0.1,edge,true)
                    }
                    var label = node
                    label.color = node.properties["TEXTCOLOR"].flatMap { UInt32($0) } ?? node.color
                    label.font = node.properties["TEXTFONTID"].flatMap { Int($0) } ?? node.font
                    let anchor = local(12,0)
                    switch side {
                    case .left: text(id,label,entry.name,anchor,nil,0,3)
                    case .right: text(id,label,entry.name,anchor,nil,0,5)
                    case .top: text(id,label,entry.name,anchor,nil,90,5)
                    case .bottom: text(id,label,entry.name,anchor,nil,90,3)
                    }
                } else if node.record == .harnessEntry, let entry = entry(id,node.parent,{ typed.harnessConnector($0)?.entries }) {
                    // The entry name inside the connector box against its side, in the entry's text font and colour (no
                    // entry glyph yet). Top and bottom entries read upwards, like Altium's vertical text.
                    var label = node
                    label.color = node.properties["TEXTCOLOR"].flatMap { UInt32($0) } ?? node.color
                    label.font = node.properties["TEXTFONTID"].flatMap { Int($0) } ?? node.font
                    let x = Double(entry.location.x), y = Double(entry.location.y), inset = unit*5
                    switch entry.side ?? .left {
                    case .left: text(id,label,entry.name,.init(x:x+inset,y:y),nil,0,3)
                    case .right: text(id,label,entry.name,.init(x:x-inset,y:y),nil,0,5)
                    case .top: text(id,label,entry.name,.init(x:x,y:y-inset),nil,90,5)
                    case .bottom: text(id,label,entry.name,.init(x:x,y:y+inset),nil,90,3)
                    }
                } else { issues.append(.init(message:"Record \(node.recordKind) visual unsupported; source retained",schematic:id)) }
            }
        }
        if let variant {
            issues += variant.apply(to:&objects,sheet:sheet)
            for object in objects { for point in object.geometry.boundsCorners { bounds.include(point) } }
        }
        return .init(objects:objects,semanticLayers:[.schematic],bounds:bounds,document:sheet.document,issues:issues)
    }

    /// The records of `sheet` that differ from `old`, a version of it (nil: not a version, or one with fewer slots).
    public static func changedRecords(from old: Schematic, to sheet: Schematic) -> Set<SchematicNodeID>? {
        guard old.document == sheet.document, let slots = sheet.nodes.slotsThatMayDiffer(from: old.nodes, growing: true) else { return nil }
        var changed = Set<SchematicNodeID>()
        for slot in slots {
            guard let id = SchematicNodeID(sheet.document, UInt32(slot)) else { return nil }
            if old.nodes[id] != sheet.nodes[id] { changed.insert(id) }
        }
        return changed
    }

    /// A previous scene's object and issue runs per record, and the records built again: the changed ones, every record of
    /// the top-level owner (part, sheet symbol, harness) of each changed one in either version (an owner's parameter values,
    /// part and entries are read by what it owns), and ports when wiring may have changed (a port's shape reads what touches
    /// its ends). nil when a change reaches further: the sheet record (fonts, title block, template graphics), a sheet
    /// parameter (`=Name` texts anywhere), an image (the decode budget is spent in drawing order) or the images themselves.
    struct Reuse {
        let scene: SemanticScene
        private var objectRuns: [SchematicNodeID: Range<Int>] = [:], issueRuns: [SchematicNodeID: Range<Int>] = [:]
        private var rebuilt: Set<SchematicNodeID>
        private let wiring: Bool

        init?(_ scene: SemanticScene, from old: Schematic, to sheet: Schematic, changed: Set<SchematicNodeID>, objects typed: SchematicObjects) {
            guard scene.document == sheet.document, old.document == sheet.document, let root = sheet.drawingOrder.first, old.drawingOrder.first == root,
                  old.imageAssets == sheet.imageAssets, old.imageProblems == sheet.imageProblems else { return nil }
            self.scene = scene
            var tops = Set<SchematicNodeID>(), wiring = false
            for id in changed {
                guard id != root else { return nil }
                for (node, version) in [(old.nodes[id], old), (sheet.nodes[id], sheet)] {
                    guard let node else { continue }
                    guard node.record != .image, node.record != .parameter || (node.parent != nil && node.parent != root) else { return nil }
                    if node.record != .parameter && node.record != .designator { wiring = true }
                    // Owner cycles are cut on read and refused on write; the bound only keeps a damaged table from looping.
                    var top = id, steps = 0
                    while let parent = version.nodes[top]?.parent, parent != root, steps <= version.nodes.slotCount { top = parent; steps += 1 }
                    tops.insert(top)
                }
            }
            var rebuilt = changed.union(tops), stack = Array(tops), seen = tops
            while let owner = stack.popLast() {
                for child in typed.children(of: owner) where seen.insert(child).inserted { rebuilt.insert(child); stack.append(child) }
            }
            // Each record's objects and issues are one run in drawing order; a record found in two runs is built again.
            func runs<T>(_ items: [T], _ id: (T) -> SchematicNodeID?) -> [SchematicNodeID: Range<Int>] {
                var found: [SchematicNodeID: Range<Int>] = [:], start = 0
                while start < items.count {
                    var end = start + 1
                    guard let owner = id(items[start]) else { start = end; continue }
                    while end < items.count, id(items[end]) == owner { end += 1 }
                    if found[owner] == nil { found[owner] = start..<end } else { rebuilt.insert(owner) }
                    start = end
                }
                return found
            }
            objectRuns = runs(scene.objects) { $0.identity.schematic }
            issueRuns = runs(scene.issues) { $0.object?.schematic }
            // A rebuilt image would spend the decode budget again in a different order than a full build.
            guard !rebuilt.contains(where: { sheet.nodes[$0]?.record == .image }) else { return nil }
            self.rebuilt = rebuilt; self.wiring = wiring
        }

        /// The previous runs of a record drawn as before (nil: build it).
        func runs(of id: SchematicNodeID, _ node: SchematicNode) -> (Range<Int>, Range<Int>)? {
            guard !rebuilt.contains(id), !(wiring && node.record == .port) else { return nil }
            let drawn = objectRuns[id], noted = issueRuns[id]
            // A record that drew nothing and noted nothing is cheap to build again.
            guard drawn != nil || noted != nil else { return nil }
            return (drawn ?? 0..<0, noted ?? 0..<0)
        }
    }
}
