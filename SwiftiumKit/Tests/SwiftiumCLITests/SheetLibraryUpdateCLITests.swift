#if os(macOS)
import Foundation
import Testing
import AltiumFormats
import SwiftiumModel
import SwiftiumTestSupport

private final class SheetLibraryUpdateCLIMarker {}
/// PF5 preview: `update-from-library` with `preview` returns the part's change list and writes nothing.
@Test func sheetScriptUpdateFromLibraryPreviewWritesNothing() throws {
    let folder = Corpus.package.appending(path: ".build/pf5-cli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let input = folder.appending(path: "Input.SchDoc"), script = folder.appending(path: "Steps.json"), library = folder.appending(path: "L.SchLib")
    try LibraryFixture.schematic(unknown: false).write(to: library)
    let original = schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=AAAAAAAA|LIBREFERENCE=Symbol|SOURCELIBRARYNAME=L.SchLib|PARTCOUNT=3|CURRENTPARTID=1",
                                     "|RECORD=34|OWNERINDEX=1|TEXT=U1"])
    try original.write(to: input)
    try Data(#"[{"action":"update-from-library","slots":[1],"preview":true,"library":"\#(library.path)"}]"#.utf8).write(to: script)
    let result = try TestProcess.run(Bundle(for: SheetLibraryUpdateCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
        ["sheet-script", input.path, "--script", script.path, "--json"])
    #expect(result.status == 0, "\(result.out)\n\(result.err)")
    let json = try #require(JSONSerialization.jsonObject(with: Data(result.out.utf8)) as? [String: Any])
    let parts = try #require(json["changes"] as? [[String: Any]])
    #expect(parts.count == 1 && (parts[0]["designator"] as? String)?.hasPrefix("U1") == true && (parts[0]["changes"] as? [String])?.isEmpty == false)
    #expect((json["transactions"] as? [Any])?.isEmpty == true && json["dirty"] as? Bool == false)
    #expect(try Data(contentsOf: input) == original)
    // Per library component: its id, instance and changes with ids; `skip` with every change id still updates (one transaction).
    let components = try #require(json["components"] as? [[String: Any]])
    let changes = try #require(components.first?["changes"] as? [[String: Any]])
    #expect(components.count == 1 && components[0]["id"] as? String == "l.schlib|symbol" && (components[0]["instances"] as? [Any])?.count == 1)
    let skipped = changes.compactMap { $0["id"] as? String }
    #expect(skipped.count == changes.count)
    let skip = try JSONSerialization.data(withJSONObject: [["action": "update-from-library", "slots": [1], "library": library.path, "skip": ["l.schlib|symbol": skipped]]])
    try skip.write(to: script)
    let applied = try TestProcess.run(Bundle(for: SheetLibraryUpdateCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
        ["sheet-script", input.path, "--script", script.path, "--json"])
    #expect(applied.status == 0, "\(applied.out)\n\(applied.err)")
    let done = try #require(JSONSerialization.jsonObject(with: Data(applied.out.utf8)) as? [String: Any])
    #expect((done["transactions"] as? [Any])?.count == 1 && done["dirty"] as? Bool == true)
}
#endif
