import CoreGraphics
import Foundation
import SwiftUI
import Testing
import SwiftiumDerived
import AltiumFormats
import SwiftiumModel
import SwiftiumSession
import SwiftiumEditor
@testable import SwiftiumApp
import SwiftiumEditorWorkspace
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@MainActor @Suite struct EditorIconTests {
    private func exists(_ name: String) -> Bool {
        #if os(macOS)
        name.hasPrefix("sw.") ? NSImage(named: name) != nil : NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil
        #else
        name.hasPrefix("sw.") ? UIImage(named: name) != nil : UIImage(systemName: name) != nil
        #endif
    }
    @Test(.isolatedSettings, arguments: [false, true]) func everyCommandAndToolHasALoadableIcon(missingRecent: Bool) throws {
        if missingRecent {
            RecentDocuments.remember(URL(filePath: "/missing.PrjPcb"), name: "Missing", kind: .project, bookmark: Data([0]))
        }
        #expect(EditorCommand.all.contains { $0.id.hasPrefix("recent-remove:") } == missingRecent)
        for command in EditorCommand.all {
            let icon = try #require(command.icon, "\(command.id) lacks an icon")
            #expect(exists(icon), "\(command.id): \(icon)")
        }
        for tool in PlacementTool.allCases {
            let icon = try #require(CommandInfo.icon(for: tool), "\(tool) lacks an icon")
            #expect(exists(icon), "\(tool): \(icon)")
        }
    }
    @Test func navigatorLayersAndSelectionKindsHaveLoadableIcons() {
        for kind in EditorShell.DocumentKind.allCases { #expect(exists(kind.symbol), "\(kind)") }
        for kind in ["Variants", "Nets", "Named nets", "Buses", "Harnesses", "Power ports"] {
            #expect(exists(EditorShell.groupSymbol(kind)), "\(kind)")
        }
        let layers: [PcbLayer] = [PcbLayer(0x0100_0001), PcbLayer(0x0100_FFFF), PcbLayer(0x0103_000F)] + (1...4).map { PcbLayer(0x0101_0000 + UInt32($0)) }
            + (1...16).map { PcbLayer(0x0102_0000 + UInt32($0)) } + (6...15).map { PcbLayer(0x0103_0000 + UInt32($0)) }
        for layer in layers { #expect(exists(LayerRail.icon(layer)), "\(layer)") }
        let kinds = Set(SchematicPicker.kinds.values).union(["Part", "Variant part", "Off Sheet Connector", "Differential Pair", "Component", "Track", "Pad", "Via", "Fill", "Region", "Body", "Net", "Layer", "Rule", "BOM line", "Selection", "Symbol Object", "Polyline"])
        for kind in kinds {
            let icon = SelectionBar.kindSymbol(kind)
            #expect(icon != "questionmark.square.dashed", "\(kind) uses the fallback")
            #expect(exists(icon), "\(kind): \(icon)")
        }
        #expect(SelectionBar.kindSymbol("Constraint") == "sw.design-rule" && SelectionBar.kindSymbol("Impedance profile") == "sw.impedance-profile")
    }
    @Test func customSymbolsRenderAtAllScalesAndSourceWeights() throws {
        let names = ["power-port", "off-sheet", "port", "sheet-entry", "harness-connector", "no-erc", "parameter-set",
                     "differential-pair", "blanket", "bus-entry", "junction", "pad", "via"]
        for name in names {
            #if os(macOS)
            let image = try #require(NSImage(named: "sw.eda-" + name))
            #expect(image.withSymbolConfiguration(.init(pointSize: 18, weight: .regular)) != nil)
            #else
            let image = try #require(UIImage(named: "sw.eda-" + name))
            #expect(image.isSymbolImage)
            #endif
            for scale in [Image.Scale.small, .medium, .large] {
                for weight in [Font.Weight.ultraLight, .regular, .black] {
                    let renderer = ImageRenderer(content: SwiftiumIcon("sw.eda-" + name).font(.system(size: 18, weight: weight)).imageScale(scale).foregroundStyle(.black).padding(8))
                    let rendered = try #require(renderer.cgImage, "\(name), \(weight), \(scale)")
                    #expect(rendered.width > 16 && rendered.height > 16)
                    let width = rendered.width, height = rendered.height
                    var pixels = [UInt8](repeating: 0, count: width * height * 4)
                    let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
                        guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                            bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
                        context.draw(rendered, in: CGRect(x: 0, y: 0, width: width, height: height))
                        return true
                    }
                    try #require(drawn)
                    let ink = stride(from: 0, to: pixels.count, by: 4).filter { pixels[$0 + 3] > 32 }
                    #expect(ink.count > 8, "\(name), \(weight), \(scale) is blank")
                    #expect(ink.allSatisfy {
                        let x = ($0 / 4) % width, y = ($0 / 4) / width
                        return x > 1 && x < width - 2 && y > 1 && y < height - 2
                    }, "\(name), \(weight), \(scale) touches the image edge")
                }
            }
        }
    }

    @Test func placedSubtypesReachTheirSelectionBarIcons() throws {
        var sheet = try SchematicDocument.newSheet().schematic
        for (index, tool) in [PlacementTool.powerPort, .offSheet, .parameterSet, .differentialPair].enumerated() {
            let placement = try #require(try SheetPlacement.placement(.init(tool: tool, sheet: sheet),
                [.init(x: Int64(index + 1) * 10_000_000, y: 10_000_000)]))
            for edit in placement.edits { sheet = try edit.apply(to: sheet) }
        }
        let ids = sheet.drawingOrder.filter { [.powerPort, .parameterSet].contains(sheet.nodes[$0]?.record) }
        let icons = ["sw.eda-power-port", "sw.eda-off-sheet", "sw.eda-parameter-set", "sw.eda-differential-pair"]
        #expect(ids.count == icons.count)
        for (id, icon) in zip(ids, icons) {
            let info = try #require(ObjectInfo.schematicSelection([id], in: sheet, sheetName: "Placed"))
            #expect(SelectionBar.kindSymbol(info.kind) == icon)
            #expect(exists(icon))
        }
    }
}
