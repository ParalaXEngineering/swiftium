import Foundation
import SwiftiumModel
import Testing

/// Naming plan section 7: golden headers, supplier values, cell parsing, new column names and detection. Synthetic fixtures only.
@Suite struct NamingConventionTests {
    private func d(_ text: String) -> Decimal { Decimal(string: text)! }

    // MARK: Golden headers

    @Test func goldenHeaders() {
        #expect(ColumnHeader.parse("Value, F") == .quantity(name: "Value", unit: "F"))
        #expect(ColumnHeader.parse("Operating Temperature, °C (min)") == .bound(name: "Operating Temperature", unit: "°C", side: .min))
        #expect(ColumnHeader.parse("Input Voltage, V (Max)") == .bound(name: "Input Voltage", unit: "V", side: .max))
        let dual = ColumnHeader.parse("Voltage Forward, V @ If, A")
        #expect(dual == .dual(name: "Voltage Forward", unit: "V", conditionName: "If", conditionUnit: "A"))
        #expect(dual.name == "Voltage Forward" && dual.unit == "V" && dual.conditionName == "If" && dual.conditionUnit == "A")
        for header in ["Slew Rate, V/µs", "Light Flux Test, lm/W", "Viewing angle, °", "Gain, dBi"] {
            guard case .quantity = ColumnHeader.parse(header) else { Issue.record("\(header) is not a quantity"); continue }
        }
        #expect(ColumnHeader.parse("Voltage Max, R") == .quantity(name: "Voltage Max", unit: "R"))
        #expect(Quantity.written(supplier: "5 V", header: .parse("Voltage Max, R")).outcome == .failed(.unitMismatch(found: "V", column: "R")))
        #expect(ColumnHeader.parse("_Tolerance") == .free("Tolerance"))
        #expect(ColumnHeader.parse("_Number of outputs") == .free("Number of outputs"))
        for header in ["Footprint Ref 2", "ComponentLink3URL", "library ref", "Footprint Ref", "Supplier Part Number 1", "__swiftium_id"] {
            #expect(ColumnHeader.parse(header) == .fixed(header))
        }
        for header in ["Height, mm", "Value, Ω", "Temp Min (°C)", "Capacitance", "Tolerance, %", "Voltage, V (max) @ Temp, °C"] {
            #expect(ColumnHeader.parse(header) == .other(header))
        }
        #expect(ColumnHeader.parse("Value, F").isQuantity && !ColumnHeader.parse("_Tolerance").isQuantity)
        #expect(ColumnHeader.quantityName(unit: "F") == "Capacitance" && ColumnHeader.quantityName(unit: "R") == "Resistance")
    }

    // MARK: Golden supplier values

    @Test(arguments: [
        ("Value, F", "0.0068 µF", "6.8n"), ("Value, F", "10000 pF", "10n"),
        ("Value, R", "383 kOhms", "383K"), ("Value, R", "4.7 Ω", "4.7R"), ("Value, R", "4.7 \u{2126}", "4.7R"),
        ("Value, R", "0.05 Ohm", "50m"), ("Value, R", "0 Ohm", "0R"),
        ("Current Input Bias, A", "45 nA", "45n"), ("Voltage Rating, V", "12VDC", "12"),
        ("Operating Voltage, V (min)", "±15V", "-15"), ("Operating Voltage, V (max)", "±15V", "15"),
        ("Operating Temperature, °C (min)", "-40°C ~ 85°C (TA)", "-40"), ("Operating Temperature, °C (max)", "-40°C ~ 85°C (TA)", "85"),
        ("Bandwidth, Hz", "1 MHz", "1M"),
        ("Current, A (min)", "1 ~ 10 mA", "1m"), ("Current, A (max)", "1 ~ 10 mA", "10m"), ("Frequency, Hz (min)", "100 ~ 200 kHz", "100K"),
        ("Slew Rate, V/µs", "0.5 V/µs", "500m"), ("Slew Rate, V/µs", "500 V/ms", "500m"), ("Slew Rate, V/µs", "0.5V/us", "500m"),
        ("Pitch, m", "2.54mm", "2.54m"), ("Pitch, m", "0.100\" (2.54mm)", "2.54m"), ("Height, m", "1 m", "1"),
        ("Value, H", "22 \u{03BC}H", "22\u{00B5}"), ("Frequency, Hz", "1.5 kHz", "1.5K"),
        ("Capacitance, F @ Frequency, Hz", "10pF @ 1MHz", "10p @ 1M"), ("Qg, C @ Voltage, V", "10nC @ 10V", "10n @ 10"),
        ("Value, R", "1.23456789 kΩ", "1.23456789K"), ("Value, F", "5.00 µF", "5µ"), ("Value, F", "1e-9 F", "1n"),
    ]) func converts(header: String, supplier: String, written: String) {
        #expect(Quantity.written(supplier: supplier, header: .parse(header)) == .init(text: written, outcome: .converted))
    }

    @Test func partialFailuresAndStyles() {
        #expect(Quantity.written(supplier: "1.5 kOhms @ 100 MHz", header: .parse("Impedance, R")) == .init(text: "1.5K", outcome: .partial))
        let failures: [(String, String, QuantityFailure)] = [
            ("RDS, R", "30mOhm @ 5A, 4.5V", .severalConditions),
            ("Voltage Rating, V", "20 mA", .unitMismatch(found: "mA", column: "V")),
            ("Voltage Threshold, V", "1,8V", .ambiguousComma), ("Value, F", "1,000pF", .ambiguousComma),
            ("Voltage Threshold, V", "2.5V - 4.5V", .range), ("Voltage Threshold, V", "±1V", .range),
            ("Voltage Threshold, V", "4.5V, 10V", .list),
            ("Operating Temperature, °C (max)", "185°F", .unsupportedUnit("°F")),
            ("Bandwidth, Hz", "1", .unitNotStated), ("Bandwidth, Hz", "1M", .unitNotStated),
            ("Value, C", "25°C", .unitMismatch(found: "°C", column: "C")), ("Value, F", "N/A", .notANumber),
        ]
        for (header, supplier, failure) in failures {
            #expect(Quantity.written(supplier: supplier, header: .parse(header)) == .init(text: nil, outcome: .failed(failure)), "\(header) \(supplier)")
        }
        #expect(QuantityFailure.unitMismatch(found: "mA", column: "V").description == "unit mA, the column is V")
        #expect(QuantityFailure.unitNotStated.description == "no unit given")
        #expect(Quantity.written(supplier: "±5%", header: .parse("_Tolerance")) == .init(text: "±5%", outcome: .asIs))
        #expect(Quantity.written(supplier: "22 μH", header: .parse("Value, H"), style: .init(micro: .u)).text == "22u")
        #expect(Quantity.written(supplier: "1.5 kHz", header: .parse("Frequency, Hz"), style: .init(kilo: .lower)).text == "1.5k")
        #expect(Quantity.parse(supplier: "1m", unit: "m") == .failure(.unitNotStated))
        #expect(Quantity.parse(supplier: "1 m", unit: "m") == .success(.value(1)))
    }

    // MARK: Cell parsing

    @Test func cells() {
        let cases: [(String, String?, Quantity)] = [
            ("45mOhm", "R", .value(d("0.045"))), ("500 m", "R", .value(d("0.5"))), ("0.5", "V", .value(d("0.5"))),
            ("1500k", "R", .value(1500000)), ("220.0", "R", .value(220)), ("5u", "F", .value(d("0.000005"))), ("0µ", "F", .value(0)),
            ("4R7", "R", .value(d("4.7"))), ("4K7", "R", .value(4700)), ("500f", "F", .value(d("0.0000000000005"))),
            ("383K", nil, .value(383000)), ("6.8p", "F", .value(d("0.0000000000068"))),
        ]
        for (cell, unit, quantity) in cases { #expect(Quantity.parse(cell: cell, unit: unit) == .success(quantity), "\(cell)") }
        #expect(Quantity.parse(cell: "900m @ 10m", unit: "V", condition: "A") == .success(.dual(d("0.9"), d("0.01"))))
        #expect(Quantity.parse(cell: "272p", unit: "F", condition: "Hz") == .success(.dual(d("0.000000000272"), nil)))
        #expect(Quantity.parse(cell: "-", unit: "V") == .failure(.notANumber))
        #expect(Quantity.parse(cell: "None", unit: "V") == .failure(.notANumber))
        #expect(Quantity.parse(cell: "4R7", unit: "F") == .failure(.unsupportedUnit("R7")))
        #expect(Quantity.equal("6.8n", "6800 pF", header: .parse("Value, F")))
        #expect(Quantity.equal("2 mV", "0.002 V", header: .parse("Voltage, V")))
        #expect(!Quantity.equal("2 mV", "3 mV", header: .parse("Voltage, V")) && !Quantity.equal("2 mV", "-", header: .parse("Voltage, V")))
        let low = ColumnHeader.parse("Operating Temperature, °C (min)")
        #expect(Quantity.equal("-40°C ~ 85°C", "-40°C ~ 125°C", header: low) && Quantity.equal("-40", "-40°C ~ 85°C", header: low))
        #expect(!Quantity.equal("-40", "-40°C ~ 85°C", header: .parse("Operating Temperature, °C (max)")))
        #expect(Quantity.equal("600R", "600 Ohms @ 100 MHz", header: .parse("Impedance, R")))
        #expect(Quantity.display(cell: "6.8p", header: .parse("Value, F")) == "6.8 pF")
        #expect(Quantity.display(cell: "383K", header: .parse("Value, R")) == "383 KΩ")
        #expect(Quantity.display(cell: "900m @ 10m", header: .parse("Voltage Forward, V @ If, A")) == "900 mV @ 10 mA")
        #expect(Quantity.display(cell: "-", header: .parse("Value, F")) == "-")
        #expect(Quantity.format(.value(d("-0.000000000000000002")), unit: "F") == "-0.002f")
        #expect(Quantity.format(.value(d("12345000000000000")), unit: "Hz") == "12345T")
    }

    // MARK: New column names

    @Test func newColumnNames() {
        #expect(ColumnHeader.newColumnName(attribute: "Current - Input Bias", sample: "45 nA", convention: .swiftium) == ["Current Input Bias, A"])
        #expect(ColumnHeader.newColumnName(attribute: "Current - Reverse Leakage @ Vr", sample: "5 µA @ 75 V", convention: .swiftium)
                == ["Current Reverse Leakage, A @ Voltage, V"])
        #expect(ColumnHeader.newColumnName(attribute: "Operating Temperature", sample: "-40°C ~ 85°C (TA)", convention: .swiftium)
                == ["Operating Temperature, °C (min)", "Operating Temperature, °C (max)"])
        #expect(ColumnHeader.newColumnName(attribute: "Packaging", sample: "Tape & Reel", convention: .swiftium) == ["_Packaging"])
        #expect(ColumnHeader.newColumnName(attribute: "Voltage - Forward (Vf)", sample: "1.2 V", convention: .swiftium) == ["Voltage Forward, V"])
        #expect(ColumnHeader.newColumnName(attribute: "(Vf)", sample: "1.2 V", convention: .swiftium) == ["Vf, V"])
        #expect(ColumnHeader.newColumnName(attribute: "Pitch", sample: "0.100\" (2.54mm)", convention: .swiftium) == ["Pitch, m"])
        #expect(NamingDetection.detect([]).text(setting: .swiftium) == "Swiftium (set in Settings; not detected yet)")
        #expect(ColumnHeader.newColumnName(attribute: "Slew Rate", sample: "500 V/ms", convention: .swiftium) == ["Slew Rate, V/ms"])
        #expect(ColumnHeader.newColumnName(attribute: "Current - Input Bias", sample: "45 nA", convention: NamingConvention.none) == ["Current - Input Bias"])
    }

    // MARK: Detection

    private func table(_ names: [String]) -> CatalogTable {
        CatalogTable(schema: "main", name: "T", columns: names.enumerated().map {
            CatalogColumn(name: $1, ordinal: $0, type: "text", max_length: 0, nullable: true, collation: nil, codepage: nil)
        })
    }

    @Test func detection() {
        let units = ["F", "R", "H", "V", "A", "Hz", "W", "s", "m"]
        let quantities = (0..<81).map { "Q\($0), \(units[$0 % units.count])" }
        let frees = (0..<60).map { "_Free \($0)" }
        let fixed = ["Library Path", "Library Ref", "Manufacturer", "Manufacturer Part Number", "Description", "Case", "Series", "ROHS", "REACH", "PLM",
                     "Stock", "Thumbnail", "pcbCheck", "schCheck", "Contact Termination"]
            + (1...5).map { "Footprint Path \($0)" } + (1...5).map { "Footprint Ref \($0)" } + (1...5).map { "Supplier \($0)" } + (1...5).map { "Supplier Part Number \($0)" }
        // Two tables sharing names, plus internals: each distinct name counts once, `__swiftium_*` never.
        let owner = NamingDetection.detect([table(quantities + frees + ["__swiftium_id"]), table(fixed + ["Q0, F", "_Free 0"])])
        #expect((owner.quantity, owner.free, owner.fixed, owner.other, owner.basis) == (81, 60, 35, 0, 176))
        #expect(owner.detected == .swiftium && owner.effective(setting: nil) == .swiftium)
        #expect(owner.text(setting: nil) == "Swiftium (detected, 141 of 176 columns)")
        #expect(owner.text(setting: NamingConvention.none) == "None (set in Settings; detected Swiftium, 141 of 176)")
        #expect(owner.effective(setting: NamingConvention.none) == NamingConvention.none)

        let freeStyle = NamingDetection.detect([table(["Value", "Tolerance", "Voltage", "Temp Min (°C)", "Height, mm", "_Notes", "Library Ref"])])
        #expect(freeStyle.detected == NamingConvention.none && freeStyle.otherNames == ["Value", "Tolerance", "Voltage", "Temp Min (°C)", "Height, mm"])
        #expect(freeStyle.text(setting: nil) == "None (detected, no column carries a unit)")
        #expect(freeStyle.text(setting: .swiftium) == "Swiftium (set in Settings; detected None)")
        #expect(freeStyle.effective(setting: .swiftium) == .swiftium)

        #expect(NamingDetection.detect([table((0..<100).map { "Other \($0)" } + ["Value, F"])]).detected == .swiftium)
        #expect(NamingDetection.detect([table(fixed)]).detected == NamingConvention.none)

        let empty = NamingDetection.detect([])
        #expect(empty.basis == 0 && empty.detected == nil && empty.effective(setting: nil) == NamingConvention.none)
        #expect(empty.text(setting: nil) == "Not detected yet (no columns loaded)")
        #expect(empty.text(setting: .swiftium) == "Swiftium (set in Settings; not detected yet)")
    }

    /// DF-871: each table has its own detection, keyed `schema.name`.
    @Test func detectionByTable() {
        let mixed = NamingDetection.detectByTable([
            CatalogTable(schema: "main", name: "Caps", columns: [CatalogColumn(name: "Value, F", ordinal: 0, type: "text", max_length: 0, nullable: true, collation: nil, codepage: nil)]),
            CatalogTable(schema: "main", name: "Misc", columns: [CatalogColumn(name: "Value", ordinal: 0, type: "text", max_length: 0, nullable: true, collation: nil, codepage: nil)]),
        ])
        #expect(mixed["main.Caps"]?.detected == .swiftium && mixed["main.Misc"]?.detected == NamingConvention.none)
    }

    /// DF-870: a range carries a condition; a bound column takes its side `partial`. Newlines trim, an exponent past Decimal's range is refused.
    @Test func rangeWithConditionNewlinesAndExponent() {
        #expect(Quantity.parse(supplier: "1V ~ 2V @ 25°C", unit: "V", condition: "°C") == .success(.range(d("1"), d("2"), at: d("25"))))
        #expect(Quantity.written(supplier: "1V ~ 2V @ 25°C", header: .parse("Voltage, V (max)")) == .init(text: "2", outcome: .partial))
        #expect(Quantity.written(supplier: "1V ~ 2V", header: .parse("Voltage, V (min)")) == .init(text: "1", outcome: .converted))
        #expect(Quantity.parse(supplier: "45nF\r\n", unit: "F") == .success(.value(d("0.000000045"))))
        #expect(Quantity.parse(supplier: "1" + String(repeating: "0", count: 38) + " V", unit: "V") == .failure(.tooManyDigits))
        #expect(Quantity.parse(cell: "0." + String(repeating: "0", count: 130) + "1", unit: "V") == .failure(.notANumber))
    }
}
