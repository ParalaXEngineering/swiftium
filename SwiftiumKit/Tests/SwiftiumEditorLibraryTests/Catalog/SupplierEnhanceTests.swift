import SwiftiumModel
import SwiftiumSession
import Testing
@testable import SwiftiumEditorLibrary

/// Enhance (owner 2026-11-15): the shared "same value" comparison and the range split of a mapping into bound columns. Invented values.
@Test func sameValueReadsTheBoundOfARangeAndTheEngineeringValue() {
    let range = "-40°C ~ 85°C (TA)"
    #expect(SupplierFieldColumns.same("-40", range, column: "Temp Min", .none))
    #expect(SupplierFieldColumns.same("85", range, column: "_Temp_Max", .none))
    #expect(!SupplierFieldColumns.same("-45", range, column: "Temp Min", .none))
    #expect(SupplierFieldColumns.same("-40", range, column: "Operating Temperature, °C (min)", .swiftium))
    // No bound in the column name: the whole range is the value.
    #expect(!SupplierFieldColumns.same("-40", range, column: "Operating Temperature", .none))
    #expect(SupplierFieldColumns.same("1.2", "1.2V", column: "Voltage", .none))
    #expect(SupplierFieldColumns.same("1200mV", "1.2 V", column: "Voltage", .none))
    #expect(SupplierFieldColumns.same("4.7k", "4.7 kΩ", column: "Resistance", .none))
    #expect(!SupplierFieldColumns.same("5V", "5A", column: "Rating", .none))
    #expect(!SupplierFieldColumns.same("0603", "603", column: "Package", .none))
    #expect(!SupplierFieldColumns.same(nil, "1.2V", column: "Voltage", .none))
}

@Test func aRangeMappedIntoABoundColumnFillsBothBounds() {
    let columns = ["Operating Voltage A, V (min)", "Operating Voltage A, V (max)", "Temp Min", "Temp Max", "Notes"]
    let vcca = SupplierField.parameterKey("Voltage - VCCA")
    let swiftium = SupplierFieldColumns.boundSplit(vcca, columns[0], sample: "1.2V ~ 3.6V", columns: columns, .swiftium)
    #expect(swiftium.map(\.key) == [SupplierField.parameterKey("Voltage - VCCA", .min), SupplierField.parameterKey("Voltage - VCCA", .max)])
    #expect(swiftium.map(\.column) == [columns[0], columns[1]])
    let temperature = SupplierField.parameterKey("Operating Temperature")
    let none = SupplierFieldColumns.boundSplit(temperature, "Temp Max", sample: "-40°C ~ 85°C (TA)", columns: columns, .none)
    #expect(none.map(\.key) == [SupplierField.parameterKey("Operating Temperature", .max), SupplierField.parameterKey("Operating Temperature", .min)])
    #expect(none.map(\.column) == ["Temp Max", "Temp Min"])
    // Not a range, or a column without a bound: one pair as proposed.
    #expect(SupplierFieldColumns.boundSplit(temperature, "Temp Min", sample: "85°C", columns: columns, .none).map(\.key) == [temperature])
    #expect(SupplierFieldColumns.boundSplit(temperature, "Notes", sample: "-40°C ~ 85°C", columns: columns, .none).map(\.key) == [temperature])
    // The split side is written as its number into a unit column, and that number is the same as the cell.
    let part = SupplierPart(provider: .digikey, manufacturer: "Acme", manufacturerPartNumber: "X1", description: "", parameters: ["Operating Temperature": "-40°C ~ 85°C (TA)"])
    #expect(SupplierField.value(for: none[1].key, in: part, day: "", column: "Temp Min (°C)")?.text == "-40")
}
