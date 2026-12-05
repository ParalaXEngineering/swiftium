import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumTestSupport
import Testing

@Suite struct CompileCompletenessTests {
    @Test(arguments: [0, 1, 2, 3, 4]) func portsAndLabelsFollowProjectScope(mode: Int) throws {
        var a = TestSheet(), b = TestSheet(), top = TestSheet()
        for (index, name) in ["A", "B"].enumerated() {
            let symbol = top.add("|RECORD=15|UNIQUEID=SYMBOL0\(index)")
            top.add("|RECORD=32|OWNERINDEX=\(symbol)|TEXT=\(name)")
            top.add("|RECORD=33|OWNERINDEX=\(symbol)|TEXT=\(name).SchDoc")
            top.add("|RECORD=16|OWNERINDEX=\(symbol)|NAME=UNUSED")
        }
        func populate(_ sheet: inout TestSheet, _ prefix: String) {
            for (index, record) in [18, 25, 17].enumerated() {
                sheet.part(prefix + String(index), prefix + String(index), pins: [("1", 100, index * 100)])
                sheet.add("|RECORD=\(record)|NAME=SIGNAL|TEXT=SIGNAL|LOCATION.X=100|LOCATION.Y=\(index * 100)|WIDTH=0")
            }
            sheet.part(prefix + "3", prefix + "3", pins: [("1", 100, 300)])
            sheet.add("|RECORD=18|NAME=VERTICAL|LOCATION.X=100|LOCATION.Y=300|WIDTH=0")
        }
        populate(&a, "A"); populate(&b, "B")
        var options = CompiledProject.Options(); options.scope = .init(hierarchyMode: mode)
        let project = CompiledProject(sheets: [("Top.SchDoc", try top.connectivity()), ("A.SchDoc", try a.connectivity()), ("B.SchDoc", try b.connectivity())], options: options)
        let hierarchical = [0, 2, 4].contains(mode)
        // Unwired ports remain separate in hierarchy mode; sheet entries select Automatic hierarchy.
        #expect(project.net(ofPin: "A3.1")?.members.count == (hierarchical ? 1 : 2))
        // SIGNAL power ports link same-name labels/ports unless power ports are local (strict hierarchy).
        #expect(project.net(ofPin: "A2.1")?.members.count == (mode == 4 ? 3 : 6))
        #expect(project.effectiveScope == (mode == 0 ? .hierarchical : options.scope))
    }

    @Test(arguments: [1, 2, 3, 4]) func portsAndLabelsJoinByName(mode: Int) throws {
        var a = TestSheet(), b = TestSheet()
        for (i, record) in [18, 25].enumerated() {
            a.part("A\(i)", "A\(i)", pins: [("1", 100, i * 100)])
            b.part("B\(i)", "B\(i)", pins: [("1", 100, i * 100)])
            a.add("|RECORD=\(record)|NAME=SIG|TEXT=SIG|LOCATION.X=100|LOCATION.Y=\(i * 100)|WIDTH=0")
            b.add("|RECORD=\(record)|NAME=SIG|TEXT=SIG|LOCATION.X=100|LOCATION.Y=\(i * 100)|WIDTH=0")
        }
        var options = CompiledProject.Options(); options.scope = .init(hierarchyMode: mode)
        let project = CompiledProject(sheets: [("A.SchDoc", try a.connectivity()), ("B.SchDoc", try b.connectivity())], options: options)
        #expect(project.net(ofPin: "A0.1")?.members.map(\.key) == ([1, 3].contains(mode) ? ["A0.1", "A1.1", "B0.1", "B1.1"] : ["A0.1", "A1.1"]))
        #expect(project.net(ofPin: "A1.1")?.members.map(\.key) == ([1, 3].contains(mode) ? ["A0.1", "A1.1", "B0.1", "B1.1"] : ["A0.1", "A1.1"]))
    }

    @Test func offSheetConnectorsStayWithinTheirSheetSymbolAndRepeatCopy() throws {
        var top = TestSheet(), a = TestSheet(), b = TestSheet(), outside = TestSheet()
        for (name, file) in [("Repeat(CH,1,2)", " A.SchDoc ; B.SchDoc "), ("OUT", "Outside.SchDoc")] {
            let id = top.add("|RECORD=15|UNIQUEID=\(name)")
            top.add("|RECORD=32|OWNERINDEX=\(id)|TEXT=\(name)"); top.add("|RECORD=33|OWNERINDEX=\(id)|TEXT=\(file)")
        }
        func populate(_ sheet: inout TestSheet, _ ref: String) {
            sheet.part(ref, ref, pins: [("1", 100, 100)])
            sheet.add("|RECORD=17|TEXT=LINK|ISCROSSSHEETCONNECTOR=T|LOCATION.X=100|LOCATION.Y=100")
        }
        populate(&top, "T1"); populate(&a, "A1"); populate(&b, "B1"); populate(&outside, "C1")
        for mode in [1, 2, 3, 4] {
            var options = CompiledProject.Options(); options.scope = .init(hierarchyMode: mode)
            let project = CompiledProject(sheets: [("Top.SchDoc", try top.connectivity()), ("A.SchDoc", try a.connectivity()), ("B.SchDoc", try b.connectivity()), ("Outside.SchDoc", try outside.connectivity())], options: options)
            #expect(project.issues.isEmpty && project.instances.count == 6)
            #expect(project.net(ofPin: "T1.1")?.members.map(\.key) == ["T1.1"])
            #expect(project.net(ofPin: "C1.1")?.members.map(\.key) == ["C1.1"])
            #expect(project.net(ofPin: "A1_CH1.1")?.members.map(\.key) == ["A1_CH1.1", "B1_CH1.1"])
            #expect(project.net(ofPin: "A1_CH2.1")?.members.map(\.key) == ["A1_CH2.1", "B1_CH2.1"])
        }
        let flat = CompiledProject(sheets: [("A.SchDoc", try a.connectivity()), ("B.SchDoc", try b.connectivity())], options: .init())
        #expect(flat.net(ofPin: "A1.1")?.members.map(\.key) == ["A1.1", "B1.1"])
        var single = a
        single.part("A2", "A2", pins: [("1", 300, 100)])
        single.add("|RECORD=17|TEXT=LINK|ISCROSSSHEETCONNECTOR=T|LOCATION.X=300|LOCATION.Y=100")
        #expect(CompiledProject(sheets: [("A.SchDoc", try single.connectivity())], options: .init()).nets.count == 1)
    }

    @Test func manyConflictingPinsProduceOneViolationPerTypePair() throws {
        var sheet = TestSheet()
        for i in 0..<40 {
            sheet.part("U\(i)", "U\(i)", pins: [("1", 100, 100)])
            sheet.records[sheet.records.count - 1] += "|ELECTRICAL=4"
        }
        let value = try sheet.connectivity()
        // One conflicting type pair on a shared net must stay one finding as endpoint count grows.
        var options = CompiledProject.Options()
        var matrix = Array(repeating: Array(repeating: Character("N"), count: 17), count: 17); matrix[4][4] = "W"
        options.ercConnectionMatrix = matrix.map { String($0) }
        let compiled = CompiledProject(sheets: [("A.SchDoc", value)], options: options)
        let conflicts = compiled.violations.filter(\.isMatrix)
        #expect(conflicts.count == 1 && conflicts.first?.kind == "Nets containing multiple similar objects")
        // Every member listed once.
        let list = conflicts.first?.message.split(separator: "(").last?.dropLast().components(separatedBy: ", ") ?? []
        #expect(list.count == 40 && Set(list).count == 40, "\(list)")
    }

    @Test func defaultPinMatrixMatchesEveryNativePinPair() throws {
        let rows = ["NNNNNNNN", "NNWNNNNW", "NWEENEEE", "NNENNNWE", "NNNNNNNN", "NNENNNNE", "NNEWNNWE", "NWEENEEN"].map(Array.init)
        for a in 0..<8 {
            for b in a..<8 {
                let project = try pair(a, b)
                let conflicts = project.violations.filter(\.isMatrix)
                #expect(conflicts.count == (rows[a][b] == "N" ? 0 : 1), "pair \(a), \(b)")
                if let conflict = conflicts.first { #expect(conflict.severity == (rows[a][b] == "E" ? .error : .warning)) }
            }
        }
        #expect(try pair(2, 2, marker: "").violations.allSatisfy { !$0.isMatrix })
        #expect(try pair(7, 2, marker: "|ISACTIVE=F").violations.contains { $0.isMatrix && $0.severity == .error })
        #expect(try pair(2, 2, marker: "|SUPPRESSALL=F|CONNECTIONPAIRSTOSUPPRESS=SEU_UNC").violations.contains(where: \.isMatrix))
    }

    /// Altium's "Nets containing multiple similar objects": the diagonal matrix cell, all members listed, its level that cell's.
    @Test func samePinTypeIsNetsContainingMultipleSimilarObjects() throws {
        let found = try pair(2, 2).violations.filter(\.isMatrix)
        #expect(found.count == 1 && found[0].kind == "Nets containing multiple similar objects" && found[0].severity == .error)
        #expect(found.first?.message.hasSuffix(" contains multiple Output Pins (U1-1, U2-1)") == true, "\(found)")
        #expect(found.first?.message.hasPrefix("Net ") == true)
        #expect(try pair(4, 4).violations.allSatisfy { !$0.isMatrix })
        // A marker naming the kind on one of two members leaves one: no finding; another kind's marker does not.
        #expect(try pair(2, 2, marker: "|SUPPRESSALL=F|ERRORKINDSETTOSUPPRESS=\"Nets containing multiple similar objects\"").violations.allSatisfy { !$0.isMatrix })
        #expect(try pair(2, 2, marker: "|SUPPRESSALL=F|ERRORKINDSETTOSUPPRESS=\"Nets with only one pin\"").violations.contains(where: \.isMatrix))
    }

    @Test func pinMatrixSpecificNativePairSuppressesOnlyMatchingActiveMarkers() throws {
        var options = CompiledProject.Options()
        options.ercConnectionMatrix = Array(repeating: String(repeating: "E", count: 17), count: 17)
        func conflicts(_ a: Int, _ b: Int, _ marker: String) throws -> Int {
            try pair(a, b, marker: "|SUPPRESSALL=F|CONNECTIONPAIRSTOSUPPRESS=" + marker, options: options)
                .violations.filter(\.isMatrix).count
        }
        #expect(try conflicts(1, 4, "PNB_PNR") == 0)
        #expect(try conflicts(4, 1, "PNB_PNR") == 0)
        #expect(try conflicts(1, 4, "SEU_UNC,PNB_PNR") == 0)
        #expect(try conflicts(1, 4, "PNB_PNR|ISACTIVE=F") == 1)
        #expect(try conflicts(1, 4, "PNB_PNR_EXTRA") == 1)
        #expect(try conflicts(1, 4, "SEU_UNC") == 1)
        #expect(try conflicts(1, 7, "PNB_PNR") == 1)
        #expect(try conflicts(2, 2, "PNB_PNR") == 1)
    }

    @Test func specificNativeMarkerAttachesToItsPhysicalWireGroup() throws {
        var options = CompiledProject.Options()
        options.ercConnectionMatrix = Array(repeating: String(repeating: "E", count: 17), count: 17)
        func conflicts(_ marker: String, y: Int = 200, passiveType: Int = 4) throws -> Int {
            var sheet = TestSheet()
            sheet.add("|RECORD=1|UNIQUEID=PART0001")
            sheet.add("|RECORD=34|OWNERINDEX=1|TEXT=U1")
            sheet.add("|RECORD=2|OWNERINDEX=1|ELECTRICAL=1|PINCONGLOMERATE=56|PINLENGTH=20|LOCATION.X=320|LOCATION.Y=200|DESIGNATOR=4")
            sheet.add("|RECORD=1|UNIQUEID=PART0002")
            sheet.add("|RECORD=34|OWNERINDEX=4|TEXT=R1")
            sheet.add("|RECORD=2|OWNERINDEX=4|ELECTRICAL=\(passiveType)|PINCONGLOMERATE=35|PINLENGTH=10|LOCATION.X=400|LOCATION.Y=230|DESIGNATOR=1")
            sheet.add("|RECORD=27|LOCATIONCOUNT=3|X1=340|Y1=200|X2=400|Y2=200|X3=400|Y3=220")
            sheet.wire((340, 300), (400, 300))
            sheet.add("|RECORD=22|LOCATION.X=350|LOCATION.Y=\(y)|SUPPRESSALL=F|CONNECTIONPAIRSTOSUPPRESS=" + marker)
            let connectivity = try sheet.connectivity()
            #expect(connectivity.groups.contains { $0.pins.count == 2 })
            return CompiledProject(sheets: [("A.SchDoc", connectivity)], options: options).violations.filter { $0.message.contains("conflicts with") }.count
        }
        #expect(try conflicts("PNB_PNR") == 0)
        #expect(try conflicts("PNB_PNR|ISACTIVE=F") == 1)
        #expect(try conflicts("SEU_UNC") == 1)
        #expect(try conflicts("PNB_PNR", passiveType: 7) == 1)
        #expect(try conflicts("PNB_PNR", y: 300) == 1)
    }

    @Test func nativeSpecificPairWireMarkersUseVerifiedPinTypes() throws {
        let url = Corpus.root.appending(path: "fixtures/design/kicad_kicad/eeschema/plugins/altium/issue22908/3_mpcie.SchDoc")
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("Native specific No ERC fixture missing: \(url.path)") }
        let source = try Data(contentsOf: url)
        let document = try SchematicDocument(data: source), sheet = document.schematic
        let connectivity = SheetConnectivity(sheet)
        let markers = sheet.drawingOrder.compactMap { id in sheet.nodes[id].flatMap { SchematicNoERC(id, $0) } }.filter { $0.connectionPairs == "PNB_PNR" }
        #expect(markers.count == 2 && markers.allSatisfy { $0.isActive && !$0.suppressAll })
        for marker in markers {
            var index = SchematicSegmentIndex()
            for (g, group) in connectivity.groups.enumerated() where group.layer == .wire {
                for id in group.wires {
                    if let node = sheet.nodes[id], node.record == .wire, let wire = SchematicWire(id, node) { index.add(wire.vertices.map(SchematicSegmentIndex.snapped), line: g) }
                }
            }
            var groups: Set<Int> = []
            index.touching(SchematicSegmentIndex.snapped(marker.location)) { groups.insert($0) }
            let types = Set(groups.flatMap { connectivity.groups[$0].pins.compactMap { connectivity.pins[$0].electrical?.rawValue } })
            #expect(types.contains(1) && types.contains(4))
        }
        var rows = Array(repeating: Array(repeating: Character("N"), count: 17), count: 17)
        rows[1][4] = "E"; rows[4][1] = "E"
        var options = CompiledProject.Options(); options.ercConnectionMatrix = rows.map { String($0) }
        func conflicts(_ value: Schematic) -> Int {
            CompiledProject(sheets: [(url.lastPathComponent, SheetConnectivity(value))], options: options).violations.filter { $0.message.contains("conflicts with") }.count
        }
        var inactive = sheet
        for id in markers.map(\.id) {
            var node = sheet.nodes[id]!; node.properties["ISACTIVE"] = "F"; try inactive.nodes.update(id, to: node)
        }
        #expect(conflicts(sheet) < conflicts(inactive))
        #expect(try Data(contentsOf: url) == source)
    }

    @Test func pinMatrixUsesCompiledCrossSheetNetsAndOneEndpointPerMappedPin() throws {
        var a = TestSheet(), b = TestSheet()
        a.part("U1", "U1", pins: [])
        a.add("|RECORD=2|OWNERINDEX=1|LOCATION.X=90|LOCATION.Y=100|PINLENGTH=10|DESIGNATOR=1,2|ELECTRICAL=2")
        b.part("U2", "U2", pins: [])
        b.add("|RECORD=2|OWNERINDEX=1|LOCATION.X=90|LOCATION.Y=100|PINLENGTH=10|DESIGNATOR=1|ELECTRICAL=2")
        for record in ["|RECORD=17|TEXT=SIGNAL|LOCATION.X=100|LOCATION.Y=100"] { a.add(record); b.add(record) }
        let project = CompiledProject(sheets: [("A.SchDoc", try a.connectivity()), ("B.SchDoc", try b.connectivity())], options: .init())
        #expect(project.violations.filter(\.isMatrix).count == 1)
        b.add("|RECORD=22|LOCATION.X=100|LOCATION.Y=100")
        #expect(CompiledProject(sheets: [("A.SchDoc", try a.connectivity()), ("B.SchDoc", try b.connectivity())], options: .init()).violations.allSatisfy { !$0.isMatrix })
    }

    private func pair(_ a: Int, _ b: Int, marker: String? = nil, options: CompiledProject.Options = .init()) throws -> CompiledProject {
        var sheet = TestSheet()
        for (index, type) in [a, b].enumerated() {
            let owner = sheet.add("|RECORD=1|UNIQUEID=PART000\(index)")
            sheet.add("|RECORD=34|OWNERINDEX=\(owner)|TEXT=U\(index + 1)")
            sheet.add("|RECORD=2|OWNERINDEX=\(owner)|LOCATION.X=\(index * 100 + 90)|LOCATION.Y=100|PINLENGTH=10|DESIGNATOR=1|ELECTRICAL=\(type)")
        }
        sheet.wire((100, 100), (200, 100))
        if let marker { sheet.add("|RECORD=22|LOCATION.X=200|LOCATION.Y=100" + marker) }
        return CompiledProject(sheets: [("A.SchDoc", try sheet.connectivity())], options: options)
    }
}

extension CompileCompletenessTests {
    @Test func unconnectedPinsUseTheMatrixAndProjectOverrides() throws {
        for type in 0..<8 {
            var sheet = TestSheet()
            sheet.part("U1", "PART0001", pins: [])
            sheet.add("|RECORD=2|OWNERINDEX=1|DESIGNATOR=1|ELECTRICAL=\(type)|PINLENGTH=10")
            let input = [("A.SchDoc", try sheet.connectivity())]
            let compiled = CompiledProject(sheets: input, options: .init())
            #expect(compiled.violations.filter { $0.message.hasPrefix("Unconnected pin") }.count == (type == 0 ? 1 : 0))
            var options = CompiledProject.Options()
            options.ercConnectionMatrix = Array(repeating: String(repeating: "F", count: 17), count: 17)
            #expect(CompiledProject(sheets: input, options: options).violations.first { $0.message.hasPrefix("Unconnected pin") }?.severity == .fatal)
        }
        var sheet = TestSheet()
        sheet.part("U1", "PART0001", pins: [])
        sheet.add("|RECORD=2|OWNERINDEX=1|DESIGNATOR=1|ELECTRICAL=2|LOCATION.X=90|PINLENGTH=10")
        sheet.part("U2", "PART0002", pins: [])
        sheet.add("|RECORD=2|OWNERINDEX=4|DESIGNATOR=1|ELECTRICAL=7|LOCATION.X=90|PINLENGTH=10")
        var rows = Array(repeating: Array(repeating: Character("N"), count: 17), count: 17)
        rows[7][2] = "F" // A native matrix can store different levels in each direction.
        var options = CompiledProject.Options(); options.ercConnectionMatrix = rows.map { String($0) }
        let compiled = CompiledProject(sheets: [("A.SchDoc", try sheet.connectivity())], options: options)
        #expect(compiled.violations.first { $0.message.contains("conflicts with") }?.severity == .fatal)
    }
}

extension CompiledProject.Violation {
    /// A connection-matrix finding: a pair of different types, or Altium's same-type kind.
    var isMatrix: Bool { message.contains("conflicts with") || kind == "Nets containing multiple similar objects" }
}
