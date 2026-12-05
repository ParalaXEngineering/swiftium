import CoreGraphics
import Testing
import SwiftiumEditorWorkspace

@Test func placePartColumnRuleSwitchesAtTheThresholds() {
    #expect(PartPickerLayout.columns(for: 1000) == .threeColumns)
    #expect(PartPickerLayout.columns(for: 999) == .detailBelow)
    #expect(PartPickerLayout.columns(for: 700) == .detailBelow)
    #expect(PartPickerLayout.columns(for: 699) == .tableMenu)
}
