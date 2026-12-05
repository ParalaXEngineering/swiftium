import SwiftiumModel
import Testing

#if DEBUG
@Test func aChildTrackedAlongItsParentCountsOnItsOwnAndGoesWithIt() {
    let parent = DocumentID(), child = DocumentID(), stray = DocumentID()
    WorkCount.track(stray, along: DocumentID())
    WorkCount.record(.scene, stray)
    #expect(WorkCount.count(.scene, stray) == 0)
    WorkCount.track(parent); defer { WorkCount.untrack(parent) }
    WorkCount.track(child, along: parent)
    WorkCount.record(.scene, child); WorkCount.record(.parse, parent)
    #expect(WorkCount.count(.scene, child) == 1 && WorkCount.count(.scene, parent) == 0 && WorkCount.count(.parse, parent) == 1)
    WorkCount.untrack(parent)
    WorkCount.record(.scene, child)
    #expect(WorkCount.count(.scene, child) == 0)
}

/// Tracking a child while its parent is untracked never leaves the child tracked.
@Test func trackingAChildRacingItsParentsUntrackLeavesNothingTracked() async {
    for _ in 0..<50 {
        let parent = DocumentID(), children = (0..<20).map { _ in DocumentID() }
        WorkCount.track(parent)
        await withTaskGroup(of: Void.self) { group in
            for child in children { group.addTask { WorkCount.track(child, along: parent) } }
            group.addTask { WorkCount.untrack(parent) }
        }
        for child in children { WorkCount.record(.scene, child) }
        #expect(children.allSatisfy { WorkCount.count(.scene, $0) == 0 })
    }
}
#endif
