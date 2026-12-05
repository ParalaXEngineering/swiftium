import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import AltiumFormats

@Suite struct StackupTextTests {
    /// Generated, no corpus bytes: older-style booleans, a duplicate key, an unknown key and a segment without `=`.
    static let sample = "\u{FEFF}|STACKUPVERSION=1|LAYERMASTERSTACK_V8ID={A}|LAYERMASTERSTACK_V8ID={B}|FUTUREKEY=x=y|NOEQUALS"
        + "|LAYER_V8_0LAYERID=16777217|LAYER_V8_0ID={00000001-0000-4000-8000-000000000001}|LAYER_V8_0NAME=Top|LAYER_V8_0USEDBYPRIMS=TRUE|LAYER_V8_0COPTHICK=1.4mil"
        + "|LAYER_V8_1LAYERID=17039361|LAYER_V8_1ID={00000002-0000-4000-8000-000000000002}|LAYER_V8_1NAME=Core|LAYER_V8_1DIELTYPE=1|LAYER_V8_1DIELHEIGHT=1.5mm|LAYER_V8_1DIELCONST=4.5|LAYER_V8_1DIELMATERIAL=FR-4"
        + "|LAYER_V8_2LAYERID=16842751|LAYER_V8_2ID={00000003-0000-4000-8000-000000000003}|LAYER_V8_2NAME=Bottom|LAYER_V8_2COPTHICK=35um"
        + "|LAYER_V8_3LAYERID=16908289|LAYER_V8_3NAME=Mechanical 1|LAYER_V8_3MECHENABLED=False"
        + "|VIASPAN_V8_{S}_0NAME=Thru 1:2|VIASPAN_V8_{S}_0TYPE=0|VIASPAN_V8_{S}_0FIRSTLAYERID={00000001-0000-4000-8000-000000000001}"
        + "|VIASPAN_V8_{S}_0LASTLAYERID={00000003-0000-4000-8000-000000000003}|"

    @Test func unknownKeysOrderAndFramingWriteBackIdentical() throws {
        let data = Data(Self.sample.utf8), text = try StackupText(data: data)
        #expect(text.data == data && text.hasBOM && text.endsWithBar)
        #expect(text.entries.filter { $0.key == "LAYERMASTERSTACK_V8ID" }.map(\.value) == ["{A}", "{B}"])
        #expect(text.entries.contains(.init(key: "FUTUREKEY", value: "x=y")) && text.entries.contains(.init(key: "NOEQUALS", value: nil)))
        #expect(text.properties["LAYERMASTERSTACK_V8ID"] == "{A}")
        let stack = text.stack
        #expect(stack.layers.map(\.name) == ["Top", "Core", "Bottom"])
        #expect(stack.totalThicknessTicks == 14000 + 590551 + 13780)
        #expect(text.spans == [.init(name: "Thru 1:2", kind: "Thru", first: "Top", last: "Bottom")])
        var unframed = text
        unframed.hasBOM = false; unframed.endsWithBar = false
        #expect(try StackupText(data: unframed.data).data == unframed.data)
    }

    @Test func refusesOtherFiles() {
        #expect(throws: (any Error).self) { try StackupText(data: Data("|RECORD=Board|STACKUPVERSION=1".utf8)) }
        #expect(throws: (any Error).self) { try StackupText(data: Data("|STACKUPVERSION=2|X=1".utf8)) }
        #expect(throws: (any Error).self) { try StackupText(data: Data([0x7C, 0xFF, 0xFE])) }
    }

    @Test func writerRefusesValuesThatBreakTheLine() throws {
        var stack = try StackupText(data: Data(Self.sample.utf8)).stack
        stack.layers[0].name = "Top|Layer"
        #expect(throws: (any Error).self) { try StackupText(stack: stack, guid: { "{X}" }) }
    }

    /// Every `.stackup` of the corpus rereads to its own bytes and decodes a stack (18 files in the full corpus).
    @Test func corpusRoundTripsByteIdentical() throws {
        let files = Corpus.files()
            .filter { $0.pathExtension.lowercased() == "stackup" }
        guard !files.isEmpty else { try Test.cancel("No .stackup files under \(Corpus.root.path) (set SWIFTIUM_CORPUS)") }
        for url in files {
            let data = try Data(contentsOf: url), text = try StackupText(data: data)
            #expect(text.data == data, "\(url.lastPathComponent)")
            #expect(text.stack.copperLayerCount > 0, "\(url.lastPathComponent)")
        }
    }

    /// Field edits replace the saved values in place, in their saved unit; every other byte stays (older file, no `$LSM$` keys).
    @Test func editsReplaceValuesInPlace() throws {
        let core = PcbConstraintEdit.LayerRef(guid: "{00000002-0000-4000-8000-000000000002}", layerID: 17039361, name: "Core")
        let bottom = PcbConstraintEdit.LayerRef(guid: "{00000003-0000-4000-8000-000000000003}", layerID: 16842751, name: "Bottom")
        var text = try StackupText(data: Data(Self.sample.utf8))
        try text.apply(.layerThickness(core, "60mil"))
        try text.apply(.layerThickness(bottom, "1.4mil"))
        try text.apply(.layerName(core, "Core 1"))
        try text.apply(.layerType(.init(guid: core.guid, layerID: core.layerID, name: "Core 1"), .prepreg))
        let expected = Self.sample.replacingOccurrences(of: "DIELHEIGHT=1.5mm", with: "DIELHEIGHT=1.524mm").replacingOccurrences(of: "COPTHICK=35um", with: "COPTHICK=35.56um")
            .replacingOccurrences(of: "NAME=Core|", with: "NAME=Core 1|").replacingOccurrences(of: "DIELTYPE=1", with: "DIELTYPE=2")
        #expect(String(decoding: text.data, as: UTF8.self) == expected)
        #expect(text.stack.layers[1].kind == .prepreg && text.stack.layers[1].thicknessTicks == 600000)

        // Refused, the text unchanged: a stale reference, a name taken (ignoring case, mechanical rows too), a layer edit, a
        // value that disagrees with its twin and a per-substack override.
        let before = text
        for edit: PcbConstraintEdit in [.layerName(core, "X"), .layerName(bottom, "mechanical 1"), .layerName(bottom, " Bottom"),
                                        .addLayer(of: bottom, below: true, plane: false, name: nil), .layerThickness(bottom, "0mil")] {
            #expect(throws: (any Error).self) { try text.apply(edit) }
            #expect(text == before)
        }
        for twin in ["|LAYER_V8_2$LSM$Thickness=2mil", "|LAYER_V8_2_{S}$LSM$Thickness=35um"] {
            var other = try StackupText(data: Data(Self.sample.replacingOccurrences(of: "|LAYER_V8_3", with: twin + "|LAYER_V8_3").utf8))
            #expect(throws: (any Error).self) { try other.apply(.layerThickness(bottom, "2mil")) }
        }
    }

    static let top = PcbConstraintEdit.LayerRef(guid: "{00000001-0000-4000-8000-000000000001}", layerID: 16777217, name: "Top")
    static let bottom = PcbConstraintEdit.LayerRef(guid: "{00000003-0000-4000-8000-000000000003}", layerID: 16842751, name: "Bottom")

    /// The `LAYER_V8_` rows as their saved `field=value` segments, and every other segment.
    static func split(_ text: StackupText) -> (rows: [[String]], others: [String]) {
        var rows: [[String]] = [], others: [String] = []
        for e in text.entries {
            let segment = e.value.map { "\(e.key)=\($0)" } ?? e.key, rest = e.key.dropFirst(9), digits = rest.prefix(while: \.isNumber)
            guard e.key.hasPrefix("LAYER_V8_"), let i = Int(digits) else { others.append(segment); continue }
            if i == rows.count { rows.append([]) }
            rows[i].append(String(segment.dropFirst(9 + digits.count)))
        }
        return (rows, others)
    }

    /// Add Layer: a copper row in the shape of the nearest copper row of the kind and a dielectric row in the
    /// shape of the one above the insertion point, with Altium's defaults (`Layer <n>`, 1 oz foil, `PP-006` prepreg named the
    /// lowest free `Dielectric <n>`), inserted as whole rows; later rows renumbered, every other segment as saved, the thru span
    /// renamed. Remove takes them out again: add then remove gives the original bytes.
    @Test func addAndRemoveLayerRows() throws {
        let original = try StackupText(data: Data(Self.sample.utf8)), before = Self.split(original)
        var text = original
        try text.apply(.addLayer(of: Self.top, below: true, plane: false, name: nil))
        let stack = text.stack, after = Self.split(text)
        #expect(stack.layers.map(\.name) == ["Top", "Core", "Layer 1", "Dielectric 1", "Bottom"])
        #expect(stack.layers.map(\.layerID) == [16777217, 17039361, 16777218, 17039362, 16842751])
        #expect(stack.layers[2].kind == .signal && stack.layers[2].thicknessTicks == 13780)
        #expect(stack.layers[3].kind == .prepreg && stack.layers[3].thicknessTicks == 28000 && stack.layers[3].dielectricConstant == 4.1)
        #expect(stack.layers[3].material == "PP-006")
        let guids = stack.layers.compactMap(\.guid)
        #expect(guids.count == 5 && Set(guids).count == 5)
        #expect(after.rows.count == before.rows.count + 2)
        #expect(Array(after.rows[0..<2]) == Array(before.rows[0..<2]) && Array(after.rows[4...]) == Array(before.rows[2...]))
        #expect(after.rows[2].filter { !$0.hasPrefix("ID=") } == before.rows[0].filter { !$0.hasPrefix("ID=") }.map {
            ["LAYERID=16777217": "LAYERID=16777218", "NAME=Top": "NAME=Layer 1", "USEDBYPRIMS=TRUE": "USEDBYPRIMS=FALSE", "COPTHICK=1.4mil": "COPTHICK=1.378mil"][$0] ?? $0
        })
        // In the copied row's unit (`1.5mm`).
        #expect(after.rows[3].filter { !$0.hasPrefix("ID=") } == ["LAYERID=17039362", "NAME=Dielectric 1", "DIELTYPE=2", "DIELHEIGHT=0.07112mm", "DIELCONST=4.1", "DIELMATERIAL=PP-006"])
        #expect(after.others == before.others.map { $0 == "VIASPAN_V8_{S}_0NAME=Thru 1:2" ? "VIASPAN_V8_{S}_0NAME=Thru 1:3" : $0 })
        #expect(try StackupText(data: text.data).data == text.data)

        // A named plane above Bottom: the file has no plane row, so the nearest copper row is copied as a plane.
        var planed = text
        try planed.apply(.addLayer(of: Self.bottom, below: false, plane: true, name: "GND"))
        #expect(planed.stack.layers.map(\.name) == ["Top", "Core", "Layer 1", "Dielectric 1", "GND", "Dielectric 2", "Bottom"])
        #expect(planed.stack.layers[4].kind == .plane && planed.stack.layers[4].layerID == 16842753)
        #expect(planed.spans.first?.name == "Thru 1:4")

        let mid = try #require(stack.layers[2].guid)
        var removed = planed
        try removed.apply(.removeLayer(.init(guid: try #require(planed.stack.layers[4].guid), layerID: 16842753, name: "GND")))
        try removed.apply(.removeLayer(.init(guid: mid, layerID: 16777218, name: "Layer 1")))
        #expect(removed.data == original.data)
    }

    /// Altium 26.1.1's file shape (rows, values typed): the new rows keep the neighbours' `$LSM$` keys in their
    /// order with the default foil and prepreg; library details of the copied material are dropped. Symmetry: on and off
    /// round-trip, on is refused on an asymmetric stack, an add that breaks symmetry clears the lock.
    static let lsm = "|STACKUPVERSION=1|LAYERMASTERSTACK_V8ID={M}|LAYERSUBSTACK_V8_0ID={S}|LAYERSUBSTACK_V8_0SYMMETRIC=False"
        + "|LAYER_V8_0LAYERID=16777217|LAYER_V8_0ID={00000001-0000-4000-8000-000000000001}|LAYER_V8_0TYPEID={F4ECCD87-2CFB-4F37-BE50-4F3A272B4D01}|LAYER_V8_0NAME=Top"
        + "|LAYER_V8_0COPTHICK=0.689mil|LAYER_V8_0$LSM$Thickness=0.689mil|LAYER_V8_0$LSM$ComponentPlacement=1|LAYER_V8_0$LSM$CopperOrientation=0|LAYER_V8_0$LSM$Weight=0.5oz"
        + "|LAYER_V8_1LAYERID=17039361|LAYER_V8_1ID={00000002-0000-4000-8000-000000000002}|LAYER_V8_1TYPEID={136C62EF-1FA6-4897-AE71-7E797B632B92}|LAYER_V8_1NAME=Dielectric 1"
        + "|LAYER_V8_1DIELTYPE=1|LAYER_V8_1DIELHEIGHT=43.3071mil|LAYER_V8_1DIELCONST=4.5|LAYER_V8_1DIELMATERIAL=FR-4|LAYER_V8_1$LSM$Thickness=43.3071mil"
        + "|LAYER_V8_1$LSM$DielectricConstant=4.5|LAYER_V8_1$LSM$Material=FR-4|LAYER_V8_1$LSM$LossTangent=0.02|LAYER_V8_1$LSM$Material.Constructions=2116"
        + "|LAYER_V8_2LAYERID=16842751|LAYER_V8_2ID={00000003-0000-4000-8000-000000000003}|LAYER_V8_2TYPEID={F4ECCD87-2CFB-4F37-BE50-4F3A272B4D01}|LAYER_V8_2NAME=Bottom"
        + "|LAYER_V8_2COPTHICK=0.689mil|LAYER_V8_2$LSM$Thickness=0.689mil|LAYER_V8_2$LSM$ComponentPlacement=2|LAYER_V8_2$LSM$CopperOrientation=1|LAYER_V8_2$LSM$Weight=0.5oz|"

    @Test func addLayerDefaultsAndSymmetry() throws {
        let original = try StackupText(data: Data(Self.lsm.utf8))
        #expect(!original.stack.symmetricLock && original.stack.asymmetry() == nil)
        var on = original
        try on.apply(.stackSymmetric(true))
        #expect(on.stack.symmetricLock && on.properties["LAYERSUBSTACK_V8_0SYMMETRIC"] == "True")
        var off = on
        try off.apply(.stackSymmetric(false))
        #expect(off.data == original.data)

        var added = on
        try added.apply(.addLayer(of: Self.top, below: true, plane: false, name: nil))
        let rows = Self.split(added).rows
        #expect(rows[2].filter { !$0.hasPrefix("ID=") } == ["LAYERID=16777218", "TYPEID={F4ECCD87-2CFB-4F37-BE50-4F3A272B4D01}", "NAME=Layer 1", "COPTHICK=1.378mil",
                                                            "$LSM$Thickness=1.378mil", "$LSM$ComponentPlacement=0", "$LSM$CopperOrientation=0", "$LSM$Weight=1oz"])
        #expect(rows[3].filter { !$0.hasPrefix("ID=") } == ["LAYERID=17039362", "TYPEID={1A79611A-039D-4D40-A204-53C26C50F8B5}", "NAME=Dielectric 2", "DIELTYPE=2",
                                                            "DIELHEIGHT=2.8mil", "DIELCONST=4.1", "DIELMATERIAL=PP-006", "$LSM$Thickness=2.8mil",
                                                            "$LSM$DielectricConstant=4.1", "$LSM$Material=PP-006", "$LSM$LossTangent=0.02"])
        #expect(added.stack.layers[3].kind == .prepreg && added.stack.asymmetry() != nil)
        // The add left the stack asymmetric: the lock is cleared in the same write; on is refused, nothing changed.
        #expect(added.properties["LAYERSUBSTACK_V8_0SYMMETRIC"] == "False" && !added.stack.symmetricLock)
        let before = added
        #expect { try added.apply(.stackSymmetric(true)) } throws: { "\($0)".contains("The stack is not symmetric: Dielectric 1 and Dielectric 2 differ in type.") }
        #expect(added == before)
        #expect(try StackupText(data: added.data).stack.layers.map(\.name) == ["Top", "Dielectric 1", "Layer 1", "Dielectric 2", "Bottom"])
        // No SYMMETRIC key: on is refused, nothing is added.
        var bare = try StackupText(data: Data(Self.lsm.replacingOccurrences(of: "|LAYERSUBSTACK_V8_0SYMMETRIC=False", with: "").utf8))
        #expect { try bare.apply(.stackSymmetric(true)) } throws: { "\($0)".contains("saves no symmetry flag") }
    }

    /// Refused, nothing changed: the top and bottom layers, a name taken, a span ending on the layer or not thru, an impedance
    /// line on, referenced to or across the layer, several substacks.
    @Test func layerAddAndRemoveRefusals() throws {
        var text = try StackupText(data: Data(Self.sample.utf8))
        try text.apply(.addLayer(of: Self.top, below: true, plane: false, name: "Inner"))
        let inner = PcbConstraintEdit.LayerRef(guid: try #require(text.stack.layers[2].guid), layerID: 16777218, name: "Inner")
        let before = text
        for edit: PcbConstraintEdit in [.removeLayer(Self.top), .removeLayer(Self.bottom), .addLayer(of: Self.top, below: false, plane: false, name: nil),
                                        .addLayer(of: Self.top, below: true, plane: false, name: "core"), .removeLayer(.init(guid: inner.guid, layerID: 16777218, name: "Other"))] {
            #expect(throws: (any Error).self) { try text.apply(edit) }
            #expect(text == before)
        }
        func with(_ extra: String) throws -> StackupText { try StackupText(data: Data((String(decoding: before.data, as: UTF8.self).dropLast() + extra + "|").utf8)) }
        let blind = try with("|VIASPAN_V8_{S}_1NAME=Blind|VIASPAN_V8_{S}_1TYPE=1|VIASPAN_V8_{S}_1FIRSTLAYERID=\(Self.top.guid)|VIASPAN_V8_{S}_1LASTLAYERID=\(inner.guid)")
        let line = "|IMPEDANCEPROFILE_V8_0ID={P}|IMPEDANCEPROFILE_V8_0NAME=S50|TRACEIMPEDANCE_V8_0PROFILEID={P}"
        for (file, edit, reason) in [(blind, PcbConstraintEdit.removeLayer(inner), "ends on Inner"), (blind, .addLayer(of: Self.bottom, below: false, plane: false, name: nil), "blind span"),
                                     (try with(line + "|TRACEIMPEDANCE_V8_0LAYERID=\(inner.guid)"), .removeLayer(inner), "S50"),
                                     (try with(line + "|TRACEIMPEDANCE_V8_0LAYERID=\(Self.top.guid)|TRACEIMPEDANCE_V8_0BOTREFID=\(Self.bottom.guid)"), .removeLayer(inner), "across"),
                                     (try with("|LAYERSUBSTACK_V8_0ID={S}|LAYERSUBSTACK_V8_1ID={F}"), .removeLayer(inner), "substacks")] {
            var copy = file
            #expect { try copy.apply(edit) } throws: { "\($0)".contains(reason) }
            #expect(copy == file)
        }
    }

    /// Move Up / Move Down ('s rule): the two copper rows swap with their keys, the dielectrics stay,
    /// every other segment as saved; the solve of a line on one of them is dropped; down then up gives the bytes back. Refused,
    /// nothing changed: the outer layers, a dielectric.
    @Test func moveLayerSwapsTheCopperRows() throws {
        var text = try StackupText(data: Data(Self.sample.utf8))
        try text.apply(.addLayer(of: Self.top, below: true, plane: false, name: "IN1"))
        let in1 = try #require(text.stack.layers.first { $0.name == "IN1" }), ref1 = try #require(PcbConstraintEdit.LayerRef(in1))
        try text.apply(.addLayer(of: ref1, below: true, plane: false, name: "IN2"))
        let row2 = try #require(text.stack.layers.first { $0.name == "IN2" }), in2 = try #require(PcbConstraintEdit.LayerRef(row2))
        let t = "|TRACEIMPEDANCE_V8_0", s = String(decoding: text.data, as: UTF8.self).dropLast()
        let original = try StackupText(data: Data((s + "|IMPEDANCEPROFILE_V8_0ID={P}|IMPEDANCEPROFILE_V8_0NAME=S50\(t)PROFILEID={P}\(t)LAYERID=\(in2.guid)"
                                                  + "\(t)WIDTH=5mil\(t)IMPEDANCEERROR=0.1%|").utf8))
        let before = Self.split(original)
        #expect(original.stack.layers.map(\.name) == ["Top", "Core", "IN1", "Dielectric 1", "IN2", "Dielectric 2", "Bottom"])
        var moved = original
        try moved.apply(.moveLayer(ref1, up: false))
        let after = Self.split(moved)
        #expect(moved.stack.layers.map(\.name) == ["Top", "Core", "IN2", "Dielectric 1", "IN1", "Dielectric 2", "Bottom"])
        #expect(after.rows[2] == before.rows[4] && after.rows[4] == before.rows[2] && after.rows[3] == before.rows[3] && after.rows[5] == before.rows[5])
        #expect(after.others == before.others.filter { $0 != "TRACEIMPEDANCE_V8_0IMPEDANCEERROR=0.1%" })
        var back = moved
        try back.apply(.moveLayer(ref1, up: true))
        #expect(Self.split(back).rows == before.rows)
        // Without a solve to drop, down then up gives the bytes back.
        var plain = text
        try plain.apply(.moveLayer(in2, up: true))
        try plain.apply(.moveLayer(in2, up: false))
        #expect(plain.data == text.data)
        let core = PcbConstraintEdit.LayerRef(guid: "{00000002-0000-4000-8000-000000000002}", layerID: 17039361, name: "Core")
        for (edit, reason) in [(PcbConstraintEdit.moveLayer(Self.top, up: true), "top layer"), (.moveLayer(Self.bottom, up: false), "bottom layer"),
                               (.moveLayer(ref1, up: true), "keep their places"), (.moveLayer(in2, up: false), "keep their places"), (.moveLayer(core, up: true), "not a copper layer")] {
            var copy = text
            #expect { try copy.apply(edit) } throws: { "\($0)".contains(reason) }
            #expect(copy == text)
        }
    }

    /// DF-205: a layer added between an impedance line and its reference is allowed. The line keeps its layer and reference
    /// GUIDs and its width; its solve (`IMPEDANCEERROR`, `_ELECTRICPARAMS_*`) is dropped; the text reads back the same.
    @Test func addAcrossAnImpedanceLineKeepsItsLayers() throws {
        let t = "|TRACEIMPEDANCE_V8_0"
        let extra = "|IMPEDANCEPROFILE_V8_0ID={P}|IMPEDANCEPROFILE_V8_0NAME=S50\(t)PROFILEID={P}\(t)LAYERID=\(Self.top.guid)\(t)BOTREFID=\(Self.bottom.guid)"
            + "\(t)WIDTH=5mil\(t)IMPEDANCEERROR=0.1%\(t)_ELECTRICPARAMS_Z=49.9ohm"
        var text = try StackupText(data: Data((String(Self.sample.dropLast()) + extra + "|").utf8))
        try text.apply(.addLayer(of: Self.top, below: true, plane: false, name: nil))
        #expect(text.stack.layers.map(\.name) == ["Top", "Core", "Layer 1", "Dielectric 1", "Bottom"])
        func value(_ key: String) -> String? { text.entries.first { $0.key.uppercased() == "TRACEIMPEDANCE_V8_0" + key }?.value }
        #expect(value("LAYERID") == Self.top.guid && value("BOTREFID") == Self.bottom.guid && value("WIDTH") == "5mil")
        #expect(!text.entries.contains { $0.key.uppercased().hasPrefix("TRACEIMPEDANCE_V8_0IMPEDANCEERROR") || $0.key.uppercased().hasPrefix("TRACEIMPEDANCE_V8_0_ELECTRICPARAMS_") })
        let solution = try #require(text.stack.impedanceProfiles.first?.solutions.first)
        #expect(solution.layer?.rawValue == 16777217 && solution.bottomReference?.rawValue == 16842751 && solution.z == nil)
        #expect(try StackupText(data: text.data).data == text.data)
    }

    /// DF-169 (on -> off -> d90-off-too, line shapes typed here): a disabled profile's `TRACEIMPEDANCE_V8_` lines
    /// are removed and the rest renumbered from 0 with their keys in order; the profile blocks stay; enabling a layer without a
    /// line is refused.
    @Test func disablingAProfileRemovesItsLines() throws {
        let s50 = PcbConstraintEdit.ProfileRef(index: 0, id: "{BBBA112A-0000-4000-8000-000000000000}", name: "S50")
        let d90 = PcbConstraintEdit.ProfileRef(index: 1, id: "{EC2E5BA8-0000-4000-8000-000000000000}", name: "D90")
        let profiles = "|IMPEDANCEPROFILE_V8_0ID=\(s50.id)|IMPEDANCEPROFILE_V8_0NAME=S50|IMPEDANCEPROFILE_V8_0TYPE=0|IMPEDANCEPROFILE_V8_0IMPEDANCE=50ohm|IMPEDANCEPROFILE_V8_0TOLERANCE=10%"
            + "|IMPEDANCEPROFILE_V8_1ID=\(d90.id)|IMPEDANCEPROFILE_V8_1NAME=D90|IMPEDANCEPROFILE_V8_1TYPE=1|IMPEDANCEPROFILE_V8_1IMPEDANCE=90ohm|IMPEDANCEPROFILE_V8_1TOLERANCE=10%"
        /// One line of layout: layer, substack, profile, pair flag, reference, width, gap (pairs), etch (singles), mode,
        /// error, type, plating, mask, coating, results.
        func line(_ j: Int, _ profile: PcbConstraintEdit.ProfileRef, top: Bool) -> String {
            let t = "|TRACEIMPEDANCE_V8_\(j)", pair = profile.name == "D90"
            return "\(t)LAYERID=\((top ? Self.top : Self.bottom).guid)\(t)SUBSTACKID={S}\(t)PROFILEID=\(profile.id)\(t)DIFFERENTIAL=\(pair ? "True" : "False")"
                + "\(t)\(top ? "BOTREFID=\(Self.bottom.guid)" : "TOPREFID=\(Self.top.guid)")\(t)WIDTH=\(pair ? "0.319352290039062mm" : "0.3616969921875mm")"
                + (pair ? "\(t)GAP=7.874mil" : "\(t)ETCH=Infinity") + "\(t)CALCMODE=1\(t)IMPEDANCEERROR=0.0116%\(t)TLTYPENAME=Coated Microstrip\(t)HASPLATING=False"
                + "\(t)USESOLDERMASK=False\(t)COATEDHEIGHT1=0.3937mil\(t)COATEDHEIGHT2=0.3937mil"
                + (pair ? "\(t)_ELECTRICPARAMS_Zdif=89.9985ohm\(t)_ELECTRICPARAMS_Zo=44.9993ohm" : "\(t)_ELECTRICPARAMS_Z=49.9942ohm") + "\(t)_ELECTRICPARAMS_TP=5.97ns/m"
        }
        let head = String(Self.sample.dropLast()) + profiles
        func file(_ lines: String) throws -> StackupText { try StackupText(data: Data((head + lines + "|").utf8)) }
        var text = try file(line(0, s50, top: true) + line(1, s50, top: false) + line(2, d90, top: true) + line(3, d90, top: false))
        try text.apply(.profileEnabled(s50, layer: nil, false))
        #expect(text == (try file(line(0, d90, top: true) + line(1, d90, top: false))))
        #expect(text.stack.impedanceProfiles.map { $0.solutions.count } == [0, 2] && text.stack.impedanceProfiles.map(\.name) == ["S50", "D90"])
        try text.apply(.profileEnabled(d90, layer: nil, false))
        #expect(text == (try file("")))
        // One layer of a profile.
        var one = try file(line(0, s50, top: true) + line(1, s50, top: false) + line(2, d90, top: true) + line(3, d90, top: false))
        try one.apply(.profileEnabled(s50, layer: Self.top, false))
        #expect(one == (try file(line(0, s50, top: false) + line(1, d90, top: true) + line(2, d90, top: false))))
        // Enabling: a line the file has changes nothing; none to restore is refused, the text unchanged.
        let before = one
        try one.apply(.profileEnabled(s50, layer: Self.bottom, true))
        try one.apply(.profileEnabled(s50, layer: nil, true))
        #expect(one == before)
        #expect { try one.apply(.profileEnabled(s50, layer: Self.top, true)) } throws: { "\($0)".contains("keeps no line for a disabled layer (Top)") }
        #expect { try text.apply(.profileEnabled(d90, layer: nil, true)) } throws: { "\($0)".contains("keeps no line for a disabled profile") }
        #expect(one == before)
    }
}
