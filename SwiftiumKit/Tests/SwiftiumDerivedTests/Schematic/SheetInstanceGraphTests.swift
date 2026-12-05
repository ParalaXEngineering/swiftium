import SwiftiumDerived
import SwiftiumModel
import Testing

/// Sheet symbols on a generated sheet: (unique ID, name, child file).
private func sheet(_ symbols: [(String, String, String)], entries: Bool = false) throws -> [SchematicSheetSymbol] {
    var s = TestSheet()
    for (uid, name, file) in symbols {
        let owner = s.add("|RECORD=15|UNIQUEID=\(uid)")
        s.add("|RECORD=32|OWNERINDEX=\(owner)|TEXT=\(name)"); s.add("|RECORD=33|OWNERINDEX=\(owner)|TEXT=\(file)")
        if entries { s.add("|RECORD=16|OWNERINDEX=\(owner)|NAME=CLK") }
    }
    return try s.connectivity().sheetSymbols
}

/// One elaboration: nested sheets, a sheet placed twice (channels numbered in placement order, their unique-ID paths), a
/// missing file, a cycle cut at the repeated ancestor, and the lookups navigation, variants and the compile use.
@Test func sheetInstanceGraphElaboratesNestedSheetsAndChannels() throws {
    let sheets = [("Top.SchDoc", try sheet([("TTTTTTT1", "MID", "mid.schdoc"), ("TTTTTTT2", "GONE", "Gone.SchDoc")])),
                  ("Mid.SchDoc", try sheet([("MMMMMMM1", "CH1", "Ch.SchDoc"), ("MMMMMMM2", "CH2", "sub\\Ch.SchDoc")])),
                  ("Ch.SchDoc", try sheet([])),
                  ("A.SchDoc", try sheet([("AAAAAAA1", "B", "B.SchDoc")])), ("B.SchDoc", try sheet([("BBBBBBB1", "A", "A.SchDoc")]))]
    var options = CompiledProject.Options(); options.scope = .hierarchical; options.channelDesignatorFormat = "$Component$ChannelAlpha"
    let graph = SheetInstanceGraph(sheets: sheets, options: options)
    #expect(graph.instances.map(\.sheet) == ["Top.SchDoc", "Mid.SchDoc", "Ch.SchDoc", "Ch.SchDoc", "A.SchDoc", "B.SchDoc", "A.SchDoc"])
    #expect(graph.instances.map(\.parent) == [nil, 0, 1, 1, nil, 4, 5] && graph.instances.map(\.depth) == [0, 1, 2, 2, 0, 1, 2])
    // The cut copy of A is its second placement, so a channel too.
    #expect(graph.instances.map(\.channel) == [nil, nil, 0, 1, nil, nil, 0])
    #expect(graph.instances[3].path == "\\TTTTTTT1\\MMMMMMM2" && graph.instances[3].symbol == "CH2")
    #expect(graph.sheetOf == [0, 1, 2, 2, 3, 4, 3] && graph.cut == [6] && graph.referenced == [1, 2, 3, 4])
    #expect(graph.missing[0] == ["Gone.SchDoc"] && graph.issues.count == 2)
    #expect(graph.children(of: 1) == [2, 3] && graph.sheets(atPath: "\\ttttttt1\\MMMMMMM1") == ["ch.schdoc"])
    // Physical designators and net names on a copy: the channel format, `_N`/`_P` tails kept last.
    #expect(graph.designator("R1", on: 3) == "R1B" && graph.designator("R1", on: 1) == "R1")
    #expect(graph.channelName("CLK_N", on: 2) == "CLKA_N" && graph.channelName("CLK", on: 1) == nil)
    // Flat scope: paths hold only channel symbols. Automatic scope with sheet entries is hierarchical.
    options.scope = .flat
    #expect(SheetInstanceGraph(sheets: sheets, options: options).instances.map(\.path)[0...3] == ["", "", "\\MMMMMMM1", "\\MMMMMMM2"])
    options.scope = .automatic
    let entries = [("Top.SchDoc", try sheet([("TTTTTTT1", "MID", "Mid.SchDoc")], entries: true)), ("Mid.SchDoc", try sheet([]))]
    #expect(SheetInstanceGraph(sheets: entries, options: options).instances.map(\.path) == ["", "\\TTTTTTT1"])
}
