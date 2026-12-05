import Testing
import SwiftiumModel

/// PF4: Swiftium value display.
@Suite struct ValueDisplayTests {
    @Test func valueDisplayFoldsRangesAddsUnitsAndCleansUnderscores() {
        let headers = ["Voltage, V (min)", "_Tolerance", "Voltage, V (max)", "Value, F", "Package_", "Current, A (max)"]
        let cells = ValueDisplay.cells(headers: headers, values: ["10", "5%", "16", "100n", "0402", "2"])
        #expect(cells.map(\.label) == ["Voltage", "Tolerance", "Value", "Package", "Current (max)"])
        #expect(cells.map(\.text) == ["10 V ~ 16 V", "5%", "100 nF", "0402", "2 A"])
        #expect(cells.map(\.columns) == [[0, 2], [1], [3], [4], [5]])
        #expect(ValueDisplay.text(["", "16"], headers: ["Voltage, V (min)", "Voltage, V (max)"]) == "≤ 16 V")
        #expect(ValueDisplay.text(["100m", ""], headers: ["Voltage, V (min)", "Voltage, V (max)"]) == "≥ 100 mV")
        // Values that do not parse, and headers outside the grammar, stay as they are.
        #expect(ValueDisplay.text(["n/a"], headers: ["Voltage, V"]) == "n/a" && ValueDisplay.text(["16"], headers: ["Voltage"]) == "16")
        #expect(ValueDisplay.text(["4K7"], headers: ["Resistance, R"]) == "4.7 KΩ" && ValueDisplay.text(["25"], headers: ["Temperature, °C"]) == "25 °C")
        // Different units never pair; the shown names may differ from the parsed headers.
        #expect(ValueDisplay.pairs(["Voltage, V (min)", "Voltage, A (max)"]).isEmpty)
        #expect(ValueDisplay.cells(headers: ["Voltage, V (min)", "Voltage, V (max)"], values: ["1", "2"], names: ["Input Voltage, V (min)", "x"]).map(\.label) == ["Input Voltage"])
    }
}
