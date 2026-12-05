import SwiftiumEditor
import Testing

@MainActor @Test func navigatorGroupsHaveMeaningfulSharedIcons() {
    for kind in ShellPresentation.DocumentKind.allCases {
        #expect(ShellPresentation.groupSymbol(kind.rawValue) == kind.symbol)
    }
    #expect(ShellPresentation.groupSymbol("Variants") == "sw.variant")
    #expect(ShellPresentation.groupSymbol("Nets") == "sw.net-label")
    #expect(ShellPresentation.groupSymbol("Buses") == "sw.bus")
    #expect(ShellPresentation.groupSymbol("Harnesses") == "sw.harness")
    #expect(ShellPresentation.groupSymbol("Power ports") == "sw.eda-power-port")
}
