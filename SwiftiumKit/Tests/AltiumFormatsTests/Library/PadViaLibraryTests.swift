@testable import AltiumFormats
import AltiumContainer
import Foundation
import SwiftiumTestSupport
import Testing

@Suite struct PadViaLibraryTests {
    typealias P = PadViaLibrary.Property

    /// A template from `KEY=VALUE` pairs (TEMPLATE. prefixed unless the key is an IPC-4761 block key).
    static func template(_ kind: PadViaLibrary.Template.Kind, _ pairs: String) -> PadViaLibrary.Template {
        .init(kind: kind, properties: pairs.split(separator: "|").map { pair in
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            return P(kv[0].hasPrefix("TEMPLATE.") || kv[0].uppercased() != kv[0] || ["STRUCTURETYPE", "FEATURESCOUNT"].contains(kv[0]) || kv[0].hasPrefix("TYPE") || kv[0].hasPrefix("SIDE") || kv[0].hasPrefix("MATERIAL") ? kv[0] : "TEMPLATE." + kv[0], kv[1])
        })
    }

    /// The specimen names (keys as read with an independent reader; the last two from Altium's save of) the dynamic
    /// name rule must reproduce, or nil where it keeps the stored name.
    static let specimens: [(PadViaLibrary.Template, String?)] = [
        (template(.pad, "PAD.ISMULTILAYER=TRUE|PAD.MODE=0|PAD.PLATED=FALSE|PAD.HOLETYPE=0|PAD.HOLESIZE=30mil|PAD.STACKDATA0.SHAPE=1|PAD.STACKDATA0.SIZEX=60mil|PAD.STACKDATA0.SIZEY=60mil"), "c152hn76"),
        (template(.pad, "PAD.ISMULTILAYER=TRUE|PAD.MODE=1|PAD.PLATED=FALSE|PAD.HOLETYPE=0|PAD.HOLESIZE=30mil|PAD.STACKDATA0.SHAPE=1|PAD.STACKDATA0.SIZEX=60mil|PAD.STACKDATA0.SIZEY=60mil"), nil),
        (template(.pad, "PAD.ISMULTILAYER=FALSE|PAD.MODE=0|PAD.PLATED=FALSE|PAD.HOLETYPE=1|PAD.HOLESIZE=0mil|PAD.STACKDATA0.SHAPE=1|PAD.STACKDATA0.SIZEX=60mil|PAD.STACKDATA0.SIZEY=60mil"), "c152"),
        (template(.via, "VIA.HOLESIZE=28mil|VIA.MODE=0|VIA.MANUALSOLDERMASK=0|VIA.ISTENTING_TOP=FALSE|VIA.ISTENTING_BOTTOM=FALSE|VIA.STACKDATA.COUNT=1|VIA.STACKDATA0.DIAMETER=50mil"), "v127h71"),
        (template(.via, "VIA.HOLESIZE=50mil|VIA.MODE=0|VIA.MANUALSOLDERMASK=1|VIA.SOLDERMASKEXPANSION=0mil|VIA.SOLDERMASKBOTTOMEXPANSION=0mil|VIA.ISTENTING_TOP=TRUE|VIA.ISTENTING_BOTTOM=TRUE|VIA.STACKDATA.COUNT=1|VIA.STACKDATA0.DIAMETER=100mil"), "v254h127m0mx0"),
        (template(.via, "VIA.HOLESIZE=28mil|VIA.MODE=2|VIA.MANUALSOLDERMASK=1|VIA.SOLDERMASKEXPANSION=0mil|VIA.SOLDERMASKBOTTOMEXPANSION=0mil|VIA.ISTENTING_TOP=TRUE|VIA.ISTENTING_BOTTOM=FALSE|VIA.STACKDATA.COUNT=3|VIA.STACKDATA0.DIAMETER=50mil|VIA.STACKDATA1.DIAMETER=50mil|VIA.STACKDATA2.DIAMETER=50mil"), "v127h71m0"),
        (template(.via, "VIA.HOLESIZE=28mil|VIA.MODE=2|VIA.MANUALSOLDERMASK=1|VIA.SOLDERMASKEXPANSION=0mil|VIA.SOLDERMASKBOTTOMEXPANSION=0mil|VIA.ISTENTING_TOP=TRUE|VIA.ISTENTING_BOTTOM=TRUE|VIA.STACKDATA.COUNT=3|VIA.STACKDATA0.DIAMETER=78.7402mil|VIA.STACKDATA1.DIAMETER=39.3701mil|VIA.STACKDATA2.DIAMETER=50mil"), "v200h71z100x127m0mx0"),
        (template(.via, "VIA.HOLESIZE=9.8425mil|VIA.MODE=0|VIA.MANUALSOLDERMASK=0|VIA.ISTENTING_TOP=TRUE|VIA.ISTENTING_BOTTOM=FALSE|VIA.STACKDATA.COUNT=1|VIA.STACKDATA0.DIAMETER=19.685mil"), "v50h25m0"),
        (template(.via, "VIA.HOLESIZE=11.811mil|VIA.MODE=0|VIA.MANUALSOLDERMASK=0|VIA.ISTENTING_TOP=TRUE|VIA.ISTENTING_BOTTOM=TRUE|VIA.STACKDATA.COUNT=1|VIA.STACKDATA0.DIAMETER=25.5906mil"), "v65h30m0mx0"),
    ]

    @Test func dynamicNamesReproduceTheSpecimens() {
        for (template, name) in Self.specimens { #expect(PadViaLibrary.dynamicName(template) == name) }
        // v127h716a and v127h714 are DYNAMICNAME FALSE (owner names): the rule gives their size name, the writer keeps theirs.
        #expect(PadViaLibrary.dynamicName(Self.specimens[3].0) == "v127h71")
        #expect(PadViaLibrary.milText(2) == "78.7402mil" && PadViaLibrary.milText(0.7112) == "28mil" && PadViaLibrary.millimetres("39.3701mil") == 1)
    }

    /// A new library with a simple and a top-middle-bottom via and an IPC-4761 block rereads as written; an unchanged reread is
    /// byte-identical; an edit keeps the other template's record bytes and clears the edited HASH; a new HASH is empty or omitted.
    @Test func roundTripKeepsUnchangedBytes() throws {
        var library = PadViaLibrary(name: "Vias.PvLib")
        var simple = library.newVia(hole: 0.3, top: 0.6)
        PadViaLibrary.setIpc4761(10, on: &simple)
        library.templates = [simple, library.newVia(hole: 0.7112, top: 2, middle: 1, bottom: 1.27)]
        #expect(library.templates.map { $0["TEMPLATE.TEMPLATENAME"] } == ["v60h30", "v200h71z100x127"])
        #expect(simple["SIDE1"] == "0" && simple["SIDE0"] == "2" && simple["STRUCTURETYPE"] == "10")
        // HASHVERSION as Altium writes it: 1.10 without an IPC-4761 block, 1.10.1 with one. I-b as Altium's save sets it.
        #expect(simple["TEMPLATE.HASHVERSION"] == "1.10.1" && library.templates[1]["TEMPLATE.HASHVERSION"] == "1.10")
        var ib = library.newVia(hole: 0.2, top: 0.45)
        PadViaLibrary.setIpc4761(2, on: &ib)
        let mask = ib.properties.firstIndex { $0.key == "TEMPLATE.VIA.MANUALSOLDERMASK" }!
        #expect(ib.properties[mask...].prefix(6).map { "\($0.key)=\($0.value)" } == ["MANUALSOLDERMASK=1", "SOLDERMASKEXPANSION=0mil", "SOLDERMASKBOTTOMEXPANSION=0mil",
                "USESEPARATEEXPANSIONS=FALSE", "ISTENTING_TOP=TRUE", "ISTENTING_BOTTOM=TRUE"].map { "TEMPLATE.VIA." + $0 })
        #expect(PadViaLibrary.dynamicName(ib) == "v45h20m0mx0")
        let data = try library.encoded()
        let reread = try PadViaLibrary(data: data)
        #expect(reread == library && reread.templates.allSatisfy { !$0.isChanged && $0["TEMPLATE.HASH"] == "" })
        #expect(try reread.encoded() == data)
        #expect(try !PadViaLibrary(data: library.encoded(newHash: .omitted)).templates.contains { $0["TEMPLATE.HASH"] != nil })

        var edited = reread
        edited.templates[0]["TEMPLATE.HASH"] = "73EEE25"
        let hashed = try PadViaLibrary(data: edited.encoded())
        var changed = hashed
        changed.templates[0]["TEMPLATE.VIA.HOLESIZE"] = PadViaLibrary.milText(0.25)
        changed.templates.append(changed.newVia(hole: 0.2, top: 0.45))
        let out = try PadViaLibrary(data: changed.encoded(newHash: .omitted))
        #expect(out.templates.count == 3 && out.templates[0]["TEMPLATE.HASH"] == "" && out.templates[2]["TEMPLATE.HASH"] == nil)
        #expect(out.templates[1].properties == hashed.templates[1].properties)
        // A stored record that does not re-encode as read (a key without "=") is kept byte for byte beside an edited one.
        func raw(_ text: String) -> Data { PadViaLibrary.le(UInt32(text.utf8.count + 1)) + Data(text.utf8) + Data([0]) }
        let odd = Data([3]) + raw("|TEMPLATE.TEMPLATENAME=Odd|TEMPLATE.FLAG"), title = "PCB 6.0 Binary Pad Via Library File"
        let source = try CompoundFile.creating(streams: [
            "FileHeader": PadViaLibrary.le(35) + Data([35]) + Data(title.utf8), "PadViaLibrary/Header": Data([2, 0, 0, 0]),
            "PadViaLibrary/Data": raw("|PADVIALIBRARY.LIBRARYNAME=X") + Data([3]) + raw("|TEMPLATE.HASH=1|TEMPLATE.VIA.HOLESIZE=10mil") + odd])
        var mixed = try PadViaLibrary(data: source)
        mixed.templates[0]["TEMPLATE.VIA.HOLESIZE"] = "12mil"
        let mixedFile = try CompoundFile(data: mixed.encoded()), stream = mixedFile.bytes(of: mixedFile.stream("PadViaLibrary/Data")!)
        #expect(stream == raw("|PADVIALIBRARY.LIBRARYNAME=X") + Data([3]) + raw("|TEMPLATE.HASH=|TEMPLATE.VIA.HOLESIZE=12mil") + odd)
        let file = try CompoundFile(data: changed.encoded())
        #expect(file.bytes(of: file.stream("PadViaLibrary/Header")!) == Data([3, 0, 0, 0]))
        #expect(throws: (any Error).self) { try PadViaLibrary(data: Data("not a library".utf8)) }
    }

    /// Opt-in: every specimen in `<corpus>/pvlib` rewrites byte for byte (as read, and with every record re-encoded) and its
    /// dynamic names follow the rule (or are kept).
    @Test func specimensRewriteByteForByte() throws {
        let folder = Corpus.templates.appending(path: "pvlib")
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil))?.filter { $0.pathExtension.lowercased() == "pvlib" } ?? []
        guard !files.isEmpty else { try Test.cancel("No .PvLib specimens in \(folder.path)") }
        for url in files {
            let data = try Data(contentsOf: url), library = try PadViaLibrary(data: data)
            #expect(try library.encoded() == data, "\(url.lastPathComponent)")
            // Every record re-encoded (no stored bytes, no source container) gives the specimen's streams.
            var fresh = PadViaLibrary(name: "")
            fresh.header = library.header
            fresh.templates = library.templates.map { PadViaLibrary.Template(kind: $0.kind, properties: $0.properties) }
            let source = try CompoundFile(data: data), rebuilt = try CompoundFile(data: fresh.encoded())
            for path in ["FileHeader", "PadViaLibrary/Header", "PadViaLibrary/Data"] {
                #expect(rebuilt.stream(path).map { rebuilt.bytes(of: $0) } == source.stream(path).map { source.bytes(of: $0) }, "\(url.lastPathComponent) \(path)")
            }
            for t in library.templates where t["TEMPLATE.DYNAMICNAME"] == "TRUE" {
                if let name = PadViaLibrary.dynamicName(t) { #expect(name == t["TEMPLATE.TEMPLATENAME"]) }
            }
        }
    }
}
