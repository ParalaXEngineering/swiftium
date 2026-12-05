#if os(macOS)
import AppKit

extension NSObject {
    /// The NSAccessibility attribute API by name (deprecated with no replacement for arbitrary attributes such as
    /// AXEnhancedUserInterface), sent by selector so the tests read and set any attribute without deprecation warnings.
    func legacyAccessibilityValue(_ attribute: NSAccessibility.Attribute) -> Any? {
        let selector = NSSelectorFromString("accessibilityAttributeValue:")
        guard responds(to: selector) else { return nil }
        return perform(selector, with: attribute.rawValue as NSString)?.takeUnretainedValue()
    }
    func setLegacyAccessibilityValue(_ value: Any?, forAttribute attribute: NSAccessibility.Attribute) {
        let selector = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        if responds(to: selector) { _ = perform(selector, with: value, with: attribute.rawValue as NSString) }
    }
}
#endif
