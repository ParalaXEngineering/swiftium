import CoreGraphics
import Foundation
import SwiftiumEditor
import SwiftiumSession
import Testing

@Test func narrowBarsStartBelow720() {
    #expect(SelectionBarLayout.isNarrow(500) && !SelectionBarLayout.isNarrow(860))
}
