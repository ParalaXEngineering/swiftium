import Foundation
#if os(iOS)
import UIKit
#else
import AppKit
#endif
import SwiftUI
import Testing
@testable import SwiftiumApp

@MainActor @Observable private final class PopupChoice { var value = "Left" }

/// Owner bug 2026-10-24 (N1): the whole drawn pop-up box opens the platform menu, not only a small invisible picker inside it.
/// The menu itself needs UI automation; this checks the hit target spans the box and follows the binding.
@MainActor @Test(.hostedWindow) func inspectorPopupWholeBoxIsTheMenuButton() async throws {
    let choice = PopupChoice()
    let view = InspectorPopup(title: "Style", options: ["None", "Left", "Right"], selection: Binding(get: { choice.value }, set: { choice.value = $0 }))
        .accessibilityIdentifier("inspector-popup-test").frame(width: 240).padding(10)
    #if os(macOS)
    let host = NSHostingView(rootView: view)
    host.frame = .init(x: 0, y: 0, width: 260, height: 60)
    let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.contentView = host; window.orderFrontRegardless()
    let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
    let previous = NSApp.legacyAccessibilityValue(enhanced) ?? false
    NSApp.setLegacyAccessibilityValue(true, forAttribute: enhanced)
    defer { window.contentView = nil; window.close(); NSApp.setLegacyAccessibilityValue(previous, forAttribute: enhanced) }
    func attribute(_ element: NSObject, _ name: String, _ legacy: NSAccessibility.Attribute) -> Any? {
        let getter = NSSelectorFromString(name)
        if element.responds(to: getter), let value = element.perform(getter)?.takeUnretainedValue() { return value }
        return element.legacyAccessibilityValue(legacy)
    }
    func elements(_ root: NSObject) -> [NSObject] {
        var visited = Set<ObjectIdentifier>()
        func visit(_ element: NSObject) -> [NSObject] {
            guard visited.insert(ObjectIdentifier(element)).inserted else { return [] }
            let children = (attribute(element, "accessibilityChildren", .children) as? [NSObject] ?? [])
                + ((element as? NSView)?.subviews.map { $0 as NSObject } ?? [])
            return [element] + children.flatMap(visit)
        }
        return visit(root)
    }
    func popup() -> NSObject? {
        let roles = [NSAccessibility.Role.popUpButton.rawValue, NSAccessibility.Role.menuButton.rawValue]
        return elements(host).first { attribute($0, "accessibilityIdentifier", .identifier) as? String == "inspector-popup-test"
            && roles.contains(attribute($0, "accessibilityRole", .role) as? String ?? "") }
    }
    func value() -> String? { popup().flatMap { attribute($0, "accessibilityValue", .value) as? String } }
    let deadline = ContinuousClock.now + .seconds(5)
    while popup() == nil, ContinuousClock.now < deadline { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
    let element = try #require(popup())
    #expect(element.responds(to: NSSelectorFromString("accessibilityPerformPress")))
    #expect(value() == "Left")
    // The Mac menu button reports its label as an attributed title.
    #expect([("accessibilityLabel", NSAccessibility.Attribute.description), ("accessibilityTitle", .title)].contains {
        let text = attribute(element, $0.0, $0.1); return (text as? NSAttributedString)?.string ?? text as? String == "Style"
    })
    // The pressable element covers the drawn 240 pt box, not the 80 pt intrinsic-size pop-up button centred in it.
    // KVC boxes the struct-returning getter, which `perform` cannot call.
    let frame = try #require(element.responds(to: NSSelectorFromString("accessibilityFrame")) ? (element.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue
        : (element.legacyAccessibilityValue(.size) as? NSValue).map { CGRect(origin: .zero, size: $0.sizeValue) })
    #expect(frame.width >= 236 && frame.height >= 18, "Pop-up hit frame: \(frame)")
    choice.value = "Right"
    let updated = ContinuousClock.now + .seconds(5)
    while value() != "Right", ContinuousClock.now < updated { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
    #expect(value() == "Right")
    #else
    // Hosted iPad accessibility is deferred; check the drawn box fills its row.
    let host = UIHostingController(rootView: view)
    let size = host.sizeThatFits(in: CGSize(width: 400, height: 200))
    #expect(abs(size.width - 260) < 1 && size.height >= Inspector.control + 20 - 1, "Pop-up size: \(size)")
    #endif
}

/// N1: the whole drawn swatch, small (44 pt) or a stretched Colors-row one, opens the platform colour picker. The old invisible
/// ColorPicker kept its 48 × 24 well (scaled 1.4 × 1.2) and the drawn swatch above it took the hits: only the well's fringe outside
/// the small swatch and none of the wide one reached it.
@MainActor @Test(.hostedWindow) func inspectorSwatchWholeBoxIsTheColorWell() async throws {
    let choice = PopupChoice(); choice.value = "#800000"
    let binding = Binding(get: { choice.value }, set: { choice.value = $0 })
    // Drawn boxes, c = Inspector.control: small x 108…152, y 10…10 + c; wide x 10…250 from y 18 + c.
    let c = Inspector.control, height = 28 + 2 * c
    let view = VStack(spacing: 8) { InspectorSwatch(title: "Fill", hex: binding); InspectorSwatch(title: "Border", hex: binding, width: .infinity) }
        .frame(width: 240).padding(10).frame(width: 260, height: height, alignment: .top)
    let points = [110.0, 120, 130, 140, 150].map { CGPoint(x: $0, y: 10 + c / 2) } + [12.0, 40, 100, 130, 160, 220, 248].map { CGPoint(x: $0, y: 18 + 1.5 * c) }
    #if os(macOS)
    let host = NSHostingView(rootView: view)
    host.frame = .init(x: 0, y: 0, width: 260, height: height)
    let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.contentView = host; window.orderFrontRegardless()
    defer { window.contentView = nil; window.close() }
    func well(_ p: CGPoint) -> Bool {
        var view = host.superview.flatMap { host.hitTest(host.convert(p, to: $0)) }
        while let v = view, v !== host { if v is NSColorWell { return true }; view = v.superview }
        return false
    }
    #else
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive })
    let previous = scene.windows.first { $0.isKeyWindow }
    let window = UIWindow(windowScene: scene), host = UIHostingController(rootView: view)
    host.safeAreaRegions = []
    window.frame = CGRect(x: 0, y: 0, width: 260, height: height)
    window.rootViewController = host; window.makeKeyAndVisible()
    defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
    func well(_ p: CGPoint) -> Bool {
        var view = host.view.hitTest(p, with: nil)
        while let v = view { if v is UIColorWell { return true }; view = v.superview }
        return false
    }
    #endif
    let deadline = ContinuousClock.now + .seconds(5)
    while !points.allSatisfy(well), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    for p in points { #expect(well(p), "No colour well at \(p)") }
}

/// N1 review: a hex-field or palette edit reaches the well (and, on Mac, the open colour panel) even while the well is active;
/// the well's own pick still writes the binding once.
@MainActor @Test(.hostedWindow) func inspectorSwatchFollowsExternalEditsWhileActive() async throws {
    let choice = PopupChoice(); choice.value = "#800000"
    let view = InspectorSwatch(title: "Fill", hex: Binding(get: { choice.value }, set: { choice.value = $0 })).padding(10)
    func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    }
    #if os(macOS)
    let host = NSHostingView(rootView: view)
    host.frame = .init(x: 0, y: 0, width: 80, height: 60)
    let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.contentView = host; window.orderFrontRegardless()
    func wells(_ v: NSView) -> [NSColorWell] { (v as? NSColorWell).map { [$0] } ?? v.subviews.flatMap(wells) }
    try await until { !wells(host).isEmpty }
    let well = try #require(wells(host).first)
    well.activate(true)
    defer { well.deactivate(); NSColorPanel.shared.close(); window.contentView = nil; window.close() }
    #expect(well.isActive)
    choice.value = "#00FF00"
    try await until { InspectorSwatch.hex(well.color.cgColor) == "#00FF00" && InspectorSwatch.hex(NSColorPanel.shared.color.cgColor) == "#00FF00" }
    #expect(InspectorSwatch.hex(well.color.cgColor) == "#00FF00")
    #expect(InspectorSwatch.hex(NSColorPanel.shared.color.cgColor) == "#00FF00")
    well.color = .blue; well.sendAction(well.action, to: well.target)
    #else
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive })
    let previous = scene.windows.first { $0.isKeyWindow }
    let window = UIWindow(windowScene: scene), host = UIHostingController(rootView: view)
    window.frame = CGRect(x: 0, y: 0, width: 80, height: 80)
    window.rootViewController = host; window.makeKeyAndVisible()
    defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
    func wells(_ v: UIView) -> [UIColorWell] { (v as? UIColorWell).map { [$0] } ?? v.subviews.flatMap(wells) }
    try await until { !wells(host.view).isEmpty }
    let well = try #require(wells(host.view).first)
    choice.value = "#00FF00"
    try await until { well.selectedColor.map { InspectorSwatch.hex($0.cgColor) } == "#00FF00" }
    #expect(well.selectedColor.map { InspectorSwatch.hex($0.cgColor) } == "#00FF00")
    well.selectedColor = .blue; well.sendActions(for: .valueChanged)
    #endif
    #expect(choice.value == "#0000FF")
}
