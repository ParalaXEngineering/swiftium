import SwiftiumEditorPCB
import SwiftiumModel
import SwiftiumSession
import SwiftUI

/// The drawing scaled to fit, its labels, checkboxes and value pills placed over it in the board's coordinates.
struct ConstraintIllustrationView: View {
    let filled: ConstraintIllustration.Filled
    var body: some View {
        let drawing = filled.drawing
        GeometryReader { geometry in
            let k = min(geometry.size.width / drawing.size.width, geometry.size.height / drawing.size.height)
            let dx = (geometry.size.width - drawing.size.width * k) / 2, dy = (geometry.size.height - drawing.size.height * k) / 2
            let p = { (x: CGFloat, y: CGFloat) in CGPoint(x: dx + x * k, y: dy + y * k) }
            ZStack(alignment: .topLeading) {
                Image("constraint-" + drawing.slug).resizable()
                    .frame(width: drawing.size.width * k, height: drawing.size.height * k).offset(x: dx, y: dy)
                ForEach(Array(drawing.labels.enumerated()), id: \.offset) { _, label in
                    // SVG text sits on its baseline at `anchor`; a 200 pt frame aligned to the anchor holds it.
                    let alignment: Alignment = switch label.anchor { case .start: .leading; case .middle: .center; case .end: .trailing }
                    let shift: CGFloat = switch label.anchor { case .start: 100; case .middle: 0; case .end: -100 }
                    Text(label.text).font(.system(size: label.size * k, weight: label.bold ? .semibold : .regular)).foregroundStyle(Self.color(label.color))
                        .lineLimit(1).frame(width: 200 * k, alignment: alignment)
                        .position(p(label.x + shift, label.y - label.size * 0.35))
                }
                ForEach(Array(drawing.checks.enumerated()), id: \.offset) { i, check in
                    let on = filled.checks[i]
                    RoundedRectangle(cornerRadius: 2.5 * k).fill(on ? Color.white : .clear)
                        .overlay(RoundedRectangle(cornerRadius: 2.5 * k).strokeBorder(on ? Color.white : Self.color(0xAEAEB2), lineWidth: k))
                        .overlay { if on { Image(systemName: "checkmark").font(.system(size: 7 * k, weight: .heavy)).foregroundStyle(Self.color(0x0A64D8)) } }
                        .frame(width: 10 * k, height: 10 * k).position(p(check.x + 5, check.y + 5))
                    Text(check.label).font(.system(size: 10 * k, weight: .semibold)).foregroundStyle(on ? Self.color(check.color) : Self.color(0x6E6E73))
                        .lineLimit(1).frame(width: 200 * k, alignment: .leading).position(p(check.x + 15 + 100, check.y + 5))
                }
                ForEach(Array(drawing.pills.enumerated()), id: \.offset) { i, pill in
                    if let text = filled.pills[i] {
                        Text(text).font(.system(size: 9.5 * k, weight: .semibold, design: .monospaced)).foregroundStyle(.white).lineLimit(1)
                            .padding(.horizontal, 6 * k).frame(minWidth: pill.width * k, minHeight: 16 * k)
                            .background(Self.color(pill.tone), in: Capsule()).fixedSize().position(p(pill.x, pill.y))
                    }
                }
            }
        }
        .aspectRatio(drawing.size, contentMode: .fit)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(([drawing.title] + filled.pills.compactMap { $0 }).joined(separator: ", "))
    }
    static func color(_ rgb: UInt32) -> Color {
        Color(red: Double(rgb >> 16 & 0xFF) / 255, green: Double(rgb >> 8 & 0xFF) / 255, blue: Double(rgb & 0xFF) / 255)
    }
}
