import CoreGraphics
import Foundation

/// The canvas pointer state machine shared by the library, sheet and board canvases (contracts C7): pointer presses, the
/// rectangle, the Escape cascade and the iPad gestures in, actions out. The view (`BoardCanvasView`) converts its events,
/// passes the `CanvasControls` answers (measurement active, `onEditBegin`, `onRectangleBegin`, the letter popup through
/// `onKey`) and performs the returned actions in order. Points are view points.
public struct CanvasPointer: Sendable {
    public enum Action: Equatable, Sendable {
        /// Pans the camera by this view offset.
        case pan(CGPoint)
        /// Draws the rubber band from the press to the pointer; `enclosing` (dragged rightwards) selects what it encloses,
        /// else what it crosses.
        case band(from: CGPoint, to: CGPoint, enclosing: Bool)
        /// Selects in the band just drawn (`CanvasControls.onRectangle`).
        case rectangle(enclosing: Bool, extending: Bool)
        case clearBand
        /// The editing drag at a view point (`onEditChange`, `onEditEnd`, `onEditCancel`).
        case editChange(CGPoint), editEnd(CGPoint), editCancel
        /// The cursor readout (the iPad pan, which has no hover).
        case hover(CGPoint)
        case pick(CGPoint, extend: Bool), probe(CGPoint), open
        case cancelMeasurement, deselect
        /// Enables or disables the iPad's pan recognizer; a disable then enable cancels the finger's pan.
        case panRecognizer(Bool)
    }
    public struct Modifiers: OptionSet, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let shift = Modifiers(rawValue: 1), command = Modifiers(rawValue: 2), option = Modifiers(rawValue: 4)
        /// Shift or Command: the click extends the selection.
        var extending: Bool { !isDisjoint(with: [.shift, .command]) }
    }
    /// A gesture recognizer's phase (failed is cancelled).
    public enum Phase: Sendable { case began, changed, ended, cancelled }

    /// Pointer presses share one slop gate for navigation and editing; touch recognizers retain their own slop.
    private(set) var downPoint: CGPoint?
    private(set) var dragged = false
    private(set) var editingDrag = false
    private(set) var rectangleStart: CGPoint?
    private(set) var rectangleExtends = false
    public private(set) var rectangleEnclosing = true
    private var closingPopup = false
    /// A rectangle or an editing drag is under way (an arrow key then does not nudge).
    public var gesturing: Bool { editingDrag || rectangleStart != nil }

    public init() {}

    /// A canvas key from the typed characters: an uppercase letter ("⇧S" with Shift), a digit, " " (Space; "⇧ " with Shift), "+",
    /// "-", "\t" (Tab), "⇧\t" (Shift-Tab, the Mac's back-tab character too), "⏎" (Return or Enter) or "\u{7F}" (Delete/Forward
    /// Delete); nil for anything else. An unused Tab, Shift-Tab or Return goes on to the responder chain.
    public static func canvasKey(_ characters: String?, delete: Bool, shift: Bool = false) -> String? {
        if delete { return shift ? nil : "\u{7F}" }
        guard let characters, characters.count == 1, let c = characters.first else { return nil }
        if c == "\u{19}" || c == "\t" && shift { return "⇧\t" }
        if c == "\r" || c == "\u{3}" { return shift ? nil : "⏎" }
        if c == "+" || c == "-" || c == "," || c == "." || c == "\t" && !shift || c.isASCII && c.isNumber && !shift { return String(c) }
        guard c.isASCII && c.isLetter || c == " " else { return nil }
        return (shift ? "⇧" : "") + c.uppercased()
    }
    /// Pointer movement (view points) a press tolerates and still counts as a click.
    public static let clickSlop = 4.0
    public static func isPan(from start: CGPoint, to end: CGPoint) -> Bool { hypot(end.x - start.x, end.y - start.y) > clickSlop }

    /// A press: an editing drag when `beginEdit` (view point, detached) takes it, else a rectangle when `beginRectangle` does
    /// (the Mac; the iPad's rectangle is the long press). Neither while measuring.
    public mutating func down(_ point: CGPoint, allowEditing: Bool = true, detached: Bool = false, extending: Bool = false, measuring: Bool = false,
                              beginEdit: (CGPoint, Bool) -> Bool, beginRectangle: (CGPoint) -> Bool) -> [Action] {
        rectangleStart = nil; dragged = false; downPoint = point
        editingDrag = !measuring && allowEditing && beginEdit(point, detached)
        if !editingDrag { _ = self.beginRectangle(point, extending: extending, measuring: measuring, begin: beginRectangle) }
        return [.clearBand]
    }
    /// Nothing until the press moves past the click slop; then the rectangle, the editing drag or a pan.
    public mutating func drag(_ point: CGPoint, delta: CGPoint) -> [Action] {
        guard let down = downPoint, dragged || Self.isPan(from: down, to: point) else { return [] }
        if rectangleStart != nil { dragged = true; return updateRectangle(point) }
        if editingDrag { dragged = true; return [.editChange(point)] }
        if dragged { return [.pan(delta)] }
        dragged = true; return [.pan(CGPoint(x: point.x - down.x, y: point.y - down.y))]
    }
    /// A release without a drag picks (measures while measuring), probes, or opens (`opening`: the second click of a
    /// double-click, which opens what the first selected).
    public mutating func up(_ point: CGPoint, extend: Bool = false, probing: Bool = false, opening: Bool = false, measuring: Bool = false) -> [Action] {
        var actions: [Action] = []
        if rectangleStart != nil {
            if dragged { return endRectangle(point) }
            actions += cancelRectangle()
        }
        if editingDrag {
            editingDrag = false
            if dragged { return actions + [.editEnd(point)] }
            actions.append(.editCancel)
        }
        guard !dragged else { return actions }
        if measuring { return actions + [.pick(point, extend: false)] }
        if probing { return actions + [.probe(point)] }
        return actions + [opening ? .open : .pick(point, extend: extend)]
    }

    /// The Mac press. A click first closes an open letter popup (`closePopup`, the key Esc) and does nothing else, its
    /// release neither. Shift or Command extends (a rectangle that adds, no editing drag); ⌥ still probes on a click
    /// (`release`), a ⌥-drag of the selection moves it detached (editor-ux G3).
    public mutating func press(_ point: CGPoint, modifiers: Modifiers, measuring: Bool = false, closePopup: () -> Bool,
                               beginEdit: (CGPoint, Bool) -> Bool, beginRectangle: (CGPoint) -> Bool) -> [Action] {
        closingPopup = closePopup()
        guard !closingPopup else { return [] }
        return down(point, allowEditing: !modifiers.extending, detached: modifiers.contains(.option), extending: modifiers.extending,
                    measuring: measuring, beginEdit: beginEdit, beginRectangle: beginRectangle)
    }
    /// The Mac release: `clicks` 2 without a modifier opens.
    public mutating func release(_ point: CGPoint, modifiers: Modifiers, clicks: Int, measuring: Bool = false) -> [Action] {
        guard !closingPopup else { closingPopup = false; return [] }
        return up(point, extend: modifiers.extending, probing: modifiers.contains(.option), opening: clicks == 2 && modifiers.isEmpty, measuring: measuring)
    }

    public mutating func beginRectangle(_ point: CGPoint, extending: Bool, measuring: Bool = false, begin: (CGPoint) -> Bool) -> Bool {
        guard !measuring, begin(point) else { return false }
        rectangleStart = point; rectangleExtends = extending
        return true
    }
    public mutating func updateRectangle(_ point: CGPoint) -> [Action] {
        guard let start = rectangleStart else { return [] }
        rectangleEnclosing = point.x >= start.x
        return [.band(from: start, to: point, enclosing: rectangleEnclosing)]
    }
    /// Selects in the band only when it spans more than the click slop.
    public mutating func endRectangle(_ point: CGPoint) -> [Action] {
        var actions = updateRectangle(point)
        if let start = rectangleStart, Self.isPan(from: start, to: point) { actions.append(.rectangle(enclosing: rectangleEnclosing, extending: rectangleExtends)) }
        return actions + cancelRectangle()
    }
    public mutating func cancelRectangle() -> [Action] { rectangleStart = nil; return [.clearBand] }
    /// A scroll or zoom cancels the rectangle; one under way ends the press (it then neither pans nor picks). `press`: a right
    /// press, which also ends the left press otherwise.
    public mutating func interrupt(press: Bool = false) -> [Action] {
        if rectangleStart != nil { dragged = true; downPoint = nil }
        if press { downPoint = nil }
        return cancelRectangle()
    }
    /// Ends the editing drag without its commit (a zoom, a right drag, the canvas stopping).
    public mutating func cancelEdit() -> [Action] { editingDrag = false; return [.editCancel] }
    /// `CanvasControls.cancelGesture`: the rectangle and the editing drag end (the caller sends `onEditCancel`), the press then
    /// neither pans nor picks, the finger does not pan on.
    public mutating func cancel() -> [Action] {
        rectangleStart = nil; editingDrag = false; downPoint = nil; dragged = true
        return [.clearBand, .panRecognizer(false), .panRecognizer(true)]
    }
    /// Escape (Mac and iPad hardware key): the measurement, else an open letter popup (`closePopup`), the rectangle, the
    /// editing drag, else cancel and deselect.
    public mutating func escape(measuring: Bool, closePopup: () -> Bool) -> [Action] {
        if measuring { return [.cancelMeasurement] }
        guard !closePopup() else { return [] }
        if rectangleStart != nil { rectangleStart = nil; downPoint = nil; dragged = true; return [.clearBand] }
        // Esc during a drag (a handle, a move) cancels only the drag; the press then neither pans nor picks (the iPad's pan
        // recognizer is cancelled, so the finger does not pan on).
        if editingDrag { editingDrag = false; downPoint = nil; dragged = true; return [.editCancel, .panRecognizer(false), .panRecognizer(true)] }
        return [.editCancel, .deselect]
    }

    /// The iPad long press: the rectangle, which takes the touch from the pan recognizer.
    public mutating func longPress(_ phase: Phase, at point: CGPoint, modifiers: Modifiers, measuring: Bool = false, begin: (CGPoint) -> Bool) -> [Action] {
        switch phase {
        case .began:
            guard beginRectangle(point, extending: modifiers.extending, measuring: measuring, begin: begin) else { return [] }
            editingDrag = false
            return [.panRecognizer(false)] + updateRectangle(point)
        case .changed: return updateRectangle(point)
        case .ended: return (rectangleStart != nil ? endRectangle(point) : []) + [.panRecognizer(true)]
        case .cancelled: return cancelRectangle() + [.panRecognizer(true)]
        }
    }
    /// The iPad pan, `translation` since the last call: one finger on what `beginEdit` takes drags it (⌥ detached), else the
    /// camera pans. The drag starts where the finger went down (the recognizer begins past its slop): a handle under it is taken.
    public mutating func pan(_ phase: Phase, at point: CGPoint, translation: CGPoint, touches: Int, modifiers: Modifiers, measuring: Bool = false,
                             beginEdit: (CGPoint, Bool) -> Bool) -> [Action] {
        switch phase {
        case .began:
            editingDrag = !measuring && touches == 1 && beginEdit(CGPoint(x: point.x - translation.x, y: point.y - translation.y), modifiers.contains(.option))
            return editingDrag ? [.hover(point), .editChange(point)] : [.pan(translation)]
        case .changed: return editingDrag ? [.hover(point), .editChange(point)] : [.pan(translation)]
        case .ended: defer { editingDrag = false }; return editingDrag ? [.editEnd(point)] : [.pan(translation)]
        case .cancelled: return cancelEdit()
        }
    }
    /// The iPad tap selects at once (a double tap then opens): it first closes an open letter popup and does nothing else;
    /// ⌥ probes, Shift or Command extends.
    public func tap(_ point: CGPoint, modifiers: Modifiers, closePopup: () -> Bool) -> [Action] {
        guard !closePopup() else { return [] }
        return [modifiers.contains(.option) ? .probe(point) : .pick(point, extend: modifiers.extending)]
    }
    /// The iPad double tap opens the selection, not while measuring nor with a modifier.
    public func doubleTap(modifiers: Modifiers, measuring: Bool = false) -> [Action] { !measuring && modifiers.isEmpty ? [.open] : [] }
}
