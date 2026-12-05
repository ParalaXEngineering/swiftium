import Foundation
import SwiftiumModel
import SwiftiumSession

/// What the Constraint Manager tab reads from the board: Q7c's direct-scope view, the impedance profile names (to open one on
/// the Layer Stack) and the class and pair counts the navigator shows.
public struct ConstraintsContent: Sendable {
    public let view: PcbConstraintView
    public let index: ConstraintFacts.Index
    public init(view: PcbConstraintView, profiles: [[String]], classCount: Int, pairCount: Int) {
        self.view = view; self.profiles = profiles; self.classCount = classCount; self.pairCount = pairCount
        index = .init(view)
    }
    /// Each impedance profile's names (name, display name), in stack order.
    public var profiles: [[String]]
    public var classCount: Int, pairCount: Int
}
