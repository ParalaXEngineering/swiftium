import CoreGraphics
import Testing
@testable import SwiftiumEditor

/// Contracts C7 `CanvasPointer`: the press, rectangle, modifier, Escape and iPad gesture decisions of the canvas view.
@Suite struct CanvasPointerTests {
    typealias P = CanvasPointer
    let a = CGPoint(x: 10, y: 10), jitter = CGPoint(x: 12, y: 13), far = CGPoint(x: 60, y: 40)
    static func no(_: CGPoint, _: Bool) -> Bool { false }
    static func yes(_: CGPoint, _: Bool) -> Bool { true }
    static func noRectangle(_: CGPoint) -> Bool { false }
    static func rectangle(_: CGPoint) -> Bool { true }

    /// The canvas keys of B5: + and − (Shift allowed), Shift-S as "⇧S", Shift-Space as "⇧ " (the route head's corner mode, 3d);
    /// Shift-Delete stays with the system.
    @Test func canvasKeysCarryShift() {
        #expect(P.canvasKey("s", delete: false) == "S" && P.canvasKey("S", delete: false, shift: true) == "⇧S")
        #expect(P.canvasKey("+", delete: false, shift: true) == "+" && P.canvasKey("-", delete: false) == "-" && P.canvasKey(",", delete: false) == "," && P.canvasKey(".", delete: false) == ".")
        #expect(P.canvasKey(" ", delete: false, shift: true) == "⇧ " && P.canvasKey(nil, delete: true, shift: true) == nil)
        #expect(P.canvasKey("=", delete: false) == nil && P.canvasKey(nil, delete: true) == "\u{7F}")
    }

    /// A click that jitters by a point or two still picks (and so clears an off-net highlight); only a real drag pans.
    @Test func clickJitterIsNotAPan() {
        #expect(!P.isPan(from: a, to: jitter) && P.isPan(from: a, to: .init(x: 15, y: 10)))
        var pointer = P()
        _ = pointer.down(a, beginEdit: Self.no, beginRectangle: Self.noRectangle)
        #expect(pointer.drag(jitter, delta: .init(x: 2, y: 3)).isEmpty)
        #expect(pointer.up(jitter, extend: true) == [.pick(jitter, extend: true)])
    }

    /// Past the slop the first step pans from the press, later steps by their delta, and the release picks nothing.
    @Test func dragPastSlopPans() {
        var pointer = P()
        #expect(pointer.down(a, beginEdit: Self.no, beginRectangle: Self.noRectangle) == [.clearBand])
        #expect(pointer.drag(far, delta: .init(x: 1, y: 1)) == [.pan(.init(x: 50, y: 30))])
        #expect(pointer.drag(a, delta: .init(x: -3, y: 2)) == [.pan(.init(x: -3, y: 2))])
        #expect(pointer.up(a).isEmpty)
    }

    /// The editing drag: taken at the press (with its detached flag), changed past the slop, ended on release; a release
    /// within the slop cancels it and still picks; measuring or an extending press never begins it.
    @Test func editingDragBeginsChangesAndEnds() {
        var pointer = P(), asked: [Bool] = []
        _ = pointer.down(a, detached: true, beginEdit: { asked.append($1); return true }, beginRectangle: { _ in Issue.record("no rectangle under an edit"); return false })
        #expect(asked == [true] && pointer.drag(jitter, delta: .zero).isEmpty)
        #expect(pointer.drag(far, delta: .zero) == [.editChange(far)])
        #expect(pointer.up(far) == [.editEnd(far)])
        _ = pointer.down(a, beginEdit: Self.yes, beginRectangle: Self.noRectangle)
        #expect(pointer.up(a) == [.editCancel, .pick(a, extend: false)])
        _ = pointer.down(a, allowEditing: false, beginEdit: { _, _ in Issue.record("not asked"); return true }, beginRectangle: Self.noRectangle)
        _ = pointer.down(a, measuring: true, beginEdit: { _, _ in Issue.record("not asked"); return true }, beginRectangle: { _ in Issue.record("not asked"); return true })
        #expect(pointer.up(a, opening: true, measuring: true) == [.pick(a, extend: false)])
    }

    /// Esc during an editing drag cancels only the drag; the press then neither pans nor picks.
    @Test func escapeDuringEditingDragCancelsOnlyTheDrag() {
        var pointer = P()
        _ = pointer.down(a, beginEdit: Self.yes, beginRectangle: Self.noRectangle)
        _ = pointer.drag(far, delta: .zero)
        #expect(pointer.escape(measuring: false) { false } == [.editCancel, .panRecognizer(false), .panRecognizer(true)])
        #expect(pointer.drag(.init(x: 90, y: 90), delta: .init(x: 5, y: 5)).isEmpty)
        #expect(pointer.up(.init(x: 90, y: 90)).isEmpty)
    }

    /// The rectangle follows the screen direction (rightwards encloses, leftwards crosses), keeps its extend flag, and a
    /// release within the slop selects nothing.
    @Test func rectangleDirectionExtendAndSlop() {
        var pointer = P()
        _ = pointer.down(a, extending: true, beginEdit: Self.no, beginRectangle: Self.rectangle)
        #expect(pointer.drag(far, delta: .zero) == [.band(from: a, to: far, enclosing: true)])
        #expect(pointer.up(far) == [.band(from: a, to: far, enclosing: true), .rectangle(enclosing: true, extending: true), .clearBand])
        _ = pointer.down(far, beginEdit: Self.no, beginRectangle: Self.rectangle)
        _ = pointer.drag(a, delta: .zero)
        #expect(!pointer.rectangleEnclosing)
        #expect(pointer.up(a) == [.band(from: far, to: a, enclosing: false), .rectangle(enclosing: false, extending: false), .clearBand])
        // Within the slop: no rectangle, a plain click.
        _ = pointer.down(a, beginEdit: Self.no, beginRectangle: Self.rectangle)
        #expect(pointer.up(jitter) == [.clearBand, .pick(jitter, extend: false)])
        #expect(pointer.beginRectangle(a, extending: false) { _ in true })
        #expect(pointer.endRectangle(jitter) == [.band(from: a, to: jitter, enclosing: true), .clearBand])
        #expect(!pointer.beginRectangle(a, extending: false, measuring: true) { _ in true })
        // A zoom during the rectangle cancels it; the press then neither pans nor picks.
        _ = pointer.down(a, beginEdit: Self.no, beginRectangle: Self.rectangle)
        #expect(pointer.interrupt() == [.clearBand] && pointer.up(far).isEmpty)
    }

    /// Mac: Shift or Command extends (no editing drag), ⌥ drags detached and probes a click, a double click opens; a press
    /// that closes the letter popup does nothing, its release neither.
    @Test func macModifierMapping() {
        var pointer = P(), detached: [Bool] = []
        let edit: (CGPoint, Bool) -> Bool = { detached.append($1); return false }
        _ = pointer.press(a, modifiers: .shift, closePopup: { false }, beginEdit: edit, beginRectangle: Self.noRectangle)
        #expect(detached.isEmpty && pointer.release(a, modifiers: .command, clicks: 1) == [.pick(a, extend: true)])
        _ = pointer.press(a, modifiers: .option, closePopup: { false }, beginEdit: edit, beginRectangle: Self.noRectangle)
        #expect(detached == [true] && pointer.release(a, modifiers: .option, clicks: 1) == [.probe(a)])
        _ = pointer.press(a, modifiers: [], closePopup: { false }, beginEdit: edit, beginRectangle: Self.noRectangle)
        #expect(pointer.release(a, modifiers: [], clicks: 2) == [.open])
        _ = pointer.press(a, modifiers: [], closePopup: { false }, beginEdit: edit, beginRectangle: Self.noRectangle)
        #expect(pointer.release(a, modifiers: .shift, clicks: 2) == [.pick(a, extend: true)])
        #expect(pointer.press(a, modifiers: [], closePopup: { true }, beginEdit: edit, beginRectangle: Self.rectangle).isEmpty)
        #expect(pointer.release(a, modifiers: [], clicks: 1).isEmpty)
        #expect(pointer.release(a, modifiers: [], clicks: 1) == [.pick(a, extend: false)])
    }

    /// Escape: the measurement, else the letter popup, the rectangle, the editing drag, else cancel and deselect.
    @Test func escapeCascadeOrder() {
        var pointer = P(), asked = 0
        #expect(pointer.escape(measuring: true) { asked += 1; return true } == [.cancelMeasurement] && asked == 0)
        #expect(pointer.escape(measuring: false) { asked += 1; return true }.isEmpty && asked == 1)
        _ = pointer.down(a, beginEdit: Self.no, beginRectangle: Self.rectangle)
        #expect(pointer.escape(measuring: false) { false } == [.clearBand] && pointer.up(far).isEmpty)
        #expect(pointer.escape(measuring: false) { false } == [.editCancel, .deselect])
    }

    /// iPad: the long press draws the rectangle with the pan recognizer off; the pan drags what it takes where the finger
    /// went down, else pans; a tap picks or probes, a double tap opens without a modifier.
    @Test func iPadGestures() {
        var pointer = P()
        #expect(pointer.longPress(.began, at: a, modifiers: .shift) { _ in false }.isEmpty)
        #expect(pointer.longPress(.began, at: a, modifiers: .shift) { _ in true } == [.panRecognizer(false), .band(from: a, to: a, enclosing: true)])
        #expect(pointer.longPress(.ended, at: far, modifiers: []) { _ in true } == [.band(from: a, to: far, enclosing: true), .rectangle(enclosing: true, extending: true), .clearBand, .panRecognizer(true)])
        #expect(pointer.longPress(.ended, at: far, modifiers: []) { _ in true } == [.panRecognizer(true)])
        var downAt: CGPoint?
        #expect(pointer.pan(.began, at: far, translation: .init(x: 50, y: 30), touches: 1, modifiers: .option) { downAt = $0; return $1 } == [.hover(far), .editChange(far)])
        #expect(downAt == a)
        #expect(pointer.pan(.ended, at: far, translation: .zero, touches: 1, modifiers: []) { _, _ in true } == [.editEnd(far)])
        #expect(pointer.pan(.began, at: far, translation: .init(x: 5, y: 0), touches: 2, modifiers: []) { _, _ in true } == [.pan(.init(x: 5, y: 0))])
        #expect(pointer.pan(.cancelled, at: far, translation: .zero, touches: 1, modifiers: []) { _, _ in true } == [.editCancel])
        #expect(pointer.tap(a, modifiers: .option) { false } == [.probe(a)] && pointer.tap(a, modifiers: .command) { false } == [.pick(a, extend: true)])
        #expect(pointer.tap(a, modifiers: []) { true }.isEmpty)
        #expect(pointer.doubleTap(modifiers: []) == [.open] && pointer.doubleTap(modifiers: .shift).isEmpty && pointer.doubleTap(modifiers: [], measuring: true).isEmpty)
    }
}
