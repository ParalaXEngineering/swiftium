import ParalaXSwiftUI
import SwiftUI

/// Generated `sw.eda-` symbols follow the font's weight and scale. Legacy `sw.` template images
/// use an SF Symbol's frame; other names refer to system symbols.
struct SwiftiumIcon: View {
    let name: String
    nonisolated init(_ name: String) { self.name = name }

    var body: some View {
        if name.hasPrefix("sw.eda-") {
            Image(name)
        } else if name.hasPrefix("sw.") {
            Image(systemName: "square").hidden().overlay { Image(decorative: name).resizable().scaledToFit() }
        } else {
            Image(systemName: name)
        }
    }
}

extension Label where Title == Text, Icon == SwiftiumIcon {
    /// `Label(_:systemImage:)` that also takes the app's `sw.` icons.
    init(_ title: some StringProtocol, icon: String) { self.init { Text(title) } icon: { SwiftiumIcon(icon) } }
}

extension Button where Label == SwiftUI.Label<Text, SwiftiumIcon> {
    /// `Button(_:systemImage:action:)` that also takes the app's `sw.` icons.
    init(_ title: some StringProtocol, icon: String, action: @escaping () -> Void) {
        self.init(action: action) { SwiftUI.Label(title, icon: icon) }
    }
}

extension ModalShell where Icon == SwiftiumIcon {
    /// The package shell with an app icon name (`sw.` or SF Symbol).
    init(icon: String, subtitle: String, @ViewBuilder title: () -> Title, @ViewBuilder trailing: () -> Trailing,
         @ViewBuilder content: () -> Content, @ViewBuilder footer: () -> Footer) {
        self.init(subtitle: subtitle, icon: { SwiftiumIcon(icon) }, title: title, trailing: trailing, content: content, footer: footer)
    }
}
