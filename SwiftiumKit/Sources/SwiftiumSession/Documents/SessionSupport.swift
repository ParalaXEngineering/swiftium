import Foundation
import SwiftiumFileIO

/// Editor targets may not import SwiftiumFileIO: they reach `SupportFolder` through here.
public enum SessionSupport {
    public static var isTesting: Bool { SupportFolder.isTesting }
    public static func isTestHost(environment: [String: String], bundles: [URL], hasXCTest: Bool) -> Bool {
        SupportFolder.isTestHost(environment: environment, bundles: bundles, hasXCTest: hasXCTest)
    }
    public static var isolated: Bool { SupportFolder.isolated }
    public static var url: URL { SupportFolder.url }
}
