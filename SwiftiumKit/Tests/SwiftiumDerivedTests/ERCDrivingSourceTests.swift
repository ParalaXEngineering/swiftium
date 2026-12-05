import Foundation
import SwiftiumDerived
import SwiftiumModel
import Testing

/// DF-1380: "Nets containing floating input pins" (Type11), "Nets with no driving source" (Type10), "Missing Component Models" (Type43).
@Suite struct ERCDrivingSourceTests {
    static let floating = "Nets containing floating input pins", noDriver = "Nets with no driving source", models = "Missing Component Models"

    /// A one-pin part with its pin's hot spot at (x, y), 10 mil units; `electrical` is the pin's native ELECTRICAL (0 Input, 2 Output, 4 Passive).
    private func part(_ sheet: inout TestSheet, _ reference: String, _ x: Int, _ y: Int, electrical: Int) {
        let c = sheet.add("|RECORD=1|UNIQUEID=\(reference)PART")
        sheet.add("|RECORD=34|OWNERINDEX=\(c)|TEXT=\(reference)")
        sheet.add("|RECORD=2|OWNERINDEX=\(c)|ELECTRICAL=\(electrical)|LOCATION.X=\(x - 10)|LOCATION.Y=\(y)|PINLENGTH=10|DESIGNATOR=1")
    }
    /// Two Input pins on one wire; `driver` adds an Output pin on it.
    private func inputs(driver: Bool = false, marker: String? = nil) -> TestSheet {
        var sheet = TestSheet()
        part(&sheet, "U1", 100, 100, electrical: 0); part(&sheet, "U2", 300, 100, electrical: 0)
        sheet.wire((100, 100), (300, 100))
        if driver { part(&sheet, "U3", 200, 100, electrical: 2) }
        if let marker { sheet.add("|RECORD=22|LOCATION.X=100|LOCATION.Y=100" + marker) }
        return sheet
    }
    /// An Input pin and a Passive pin on one wire; `powerPort` adds a power port on it.
    private func mixed(powerPort: Bool = false, marker: String? = nil) -> TestSheet {
        var sheet = TestSheet()
        part(&sheet, "U1", 100, 100, electrical: 0); part(&sheet, "R1", 300, 100, electrical: 4)
        sheet.wire((100, 100), (300, 100))
        if powerPort { sheet.add("|RECORD=17|TEXT=VCC|LOCATION.X=200|LOCATION.Y=100") }
        if let marker { sheet.add("|RECORD=22|LOCATION.X=100|LOCATION.Y=100" + marker) }
        return sheet
    }
    private func found(_ sheet: TestSheet, _ kind: String, levels: [String: Int] = [:], footprints: Set<String>? = nil) throws -> [CompiledProject.Violation] {
        var options = CompiledProject.Options(); options.ercErrorLevels = levels
        return CompiledProject(sheets: [("S", try sheet.connectivity())], options: options, footprintNames: footprints).violations.filter { $0.kind == kind }
    }

    @Test func onlyInputPinsAreFloatingAndADriverClearsIt() throws {
        let raised = try found(inputs(), Self.floating)
        #expect(raised.count == 1 && raised[0].severity == .error, "\(raised)")
        #expect(raised.first?.message.hasSuffix(" contains floating input pins (U1-1, U2-1)") == true, "\(raised)")
        #expect(try found(inputs(), Self.noDriver).isEmpty)
        #expect(try found(inputs(driver: true), Self.floating).isEmpty)
        #expect(try found(inputs(driver: true), Self.noDriver).isEmpty)
        #expect(try found(inputs(), Self.floating, levels: ["Type11": 1]).map(\.severity) == [.warning])
        #expect(try found(inputs(), Self.floating, levels: ["Type11": 0]).isEmpty)
        #expect(try found(inputs(), Self.floating, levels: ["Type11": 3]).map(\.severity) == [.fatal])
    }

    @Test func inputBesidePassiveHasNoDrivingSourceAndAPowerPortClearsIt() throws {
        let raised = try found(mixed(), Self.noDriver)
        #expect(raised.count == 1 && raised[0].severity == .warning, "\(raised)")
        #expect(raised.first?.message.hasSuffix(" has no driving source (U1-1)") == true, "\(raised)")
        #expect(try found(mixed(), Self.floating).isEmpty)
        #expect(try found(mixed(powerPort: true), Self.noDriver).isEmpty)
        #expect(try found(mixed(), Self.noDriver, levels: ["Type10": 0]).isEmpty)
        #expect(try found(mixed(), Self.noDriver, levels: ["Type10": 2]).map(\.severity) == [.error])
    }

    @Test func noERCMarkerNamingTheKindSuppresses() throws {
        #expect(try found(inputs(marker: "|SUPPRESSALL=F|ERRORKINDSETTOSUPPRESS=\"\(Self.floating)\""), Self.floating).isEmpty)
        #expect(try found(inputs(marker: "|SUPPRESSALL=F|ERRORKINDSETTOSUPPRESS=\"\(Self.noDriver)\""), Self.floating).count == 1)
        #expect(try found(inputs(marker: "|SUPPRESSALL=T"), Self.floating).isEmpty)
        // DF-94: SuppressAll=F with no kind and no pair listed is a generic No ERC.
        #expect(try found(inputs(marker: "|SUPPRESSALL=F|CONNECTIONPAIRSTOSUPPRESS="), Self.floating).isEmpty)
        #expect(try found(inputs(marker: "|SUPPRESSALL=F|CONNECTIONPAIRSTOSUPPRESS=XXX_YYY"), Self.floating).count == 1)
        #expect(try found(mixed(marker: "|SUPPRESSALL=F|ERRORKINDSETTOSUPPRESS=\"\(Self.noDriver)\""), Self.noDriver).isEmpty)
        #expect(try found(mixed(marker: "|SUPPRESSALL=F|ERRORKINDSETTOSUPPRESS=\"\(Self.floating)\""), Self.noDriver).count == 1)
        #expect(try found(mixed(marker: "|SUPPRESSALL=F|ISACTIVE=F|ERRORKINDSETTOSUPPRESS=\"\(Self.noDriver)\""), Self.noDriver).count == 1)
    }

    /// A lone Input pin is a floating-input net and keeps its "Unconnected objects in net" finding.
    @Test func loneInputPinReportsBoth() throws {
        var sheet = TestSheet(); part(&sheet, "U1", 100, 100, electrical: 0)
        let raised = try found(sheet, Self.floating)
        #expect(raised.count == 1 && raised.first?.message.hasSuffix(" contains floating input pins (U1-1)") == true, "\(raised)")
        #expect(try found(sheet, "Unconnected objects in net").map(\.message) == ["Unconnected pin U1-1"])
        #expect(try found(sheet, Self.noDriver).isEmpty)
    }

    @Test func missingFootprintIsMissingComponentModels() throws {
        func sheet(marker: String? = nil) -> TestSheet {
            var sheet = TestSheet()
            part(&sheet, "R1", 100, 100, electrical: 4)
            let list = sheet.add("|RECORD=44|OWNERINDEX=1")
            sheet.add("|RECORD=45|OWNERINDEX=\(list)|MODELTYPE=PCBLIB|MODELNAME=0603|ISCURRENT=T")
            if let marker { sheet.add("|RECORD=22|LOCATION.X=100|LOCATION.Y=100" + marker) }
            return sheet
        }
        let raised = try found(sheet(), Self.models, footprints: ["0402"])
        #expect(raised.map(\.message) == ["Part R1 footprint 0603 is missing from project and installed PCB libraries"] && raised.map(\.severity) == [.warning], "\(raised)")
        #expect(try found(sheet(), Self.models, footprints: ["0603"]).isEmpty)
        #expect(try found(sheet(), Self.models).isEmpty)
        #expect(try found(sheet(), Self.models, levels: ["Type43": 3], footprints: []).map(\.severity) == [.fatal])
        #expect(try found(sheet(), Self.models, levels: ["Type43": 0], footprints: []).isEmpty)
        #expect(try found(sheet(marker: "|SUPPRESSALL=F|ERRORKINDSETTOSUPPRESS=\"\(Self.models)\""), Self.models, footprints: []).isEmpty)
        #expect(try found(sheet(marker: "|SUPPRESSALL=T"), Self.models, footprints: []).isEmpty)
        #expect(try found(sheet(marker: "|SUPPRESSALL=F|ERRORKINDSETTOSUPPRESS=\"\(Self.noDriver)\""), Self.models, footprints: []).count == 1)
    }
}
