import SwiftiumModel
import Synchronization
import Testing

@Suite struct PcbClassesModelTests {
    @Test func classesDecodeOnceAndCopiesKeepTheirOwnChanges() {
        let runs = Mutex(0)
        var board = Board()
        board.decodeLater(layerStack: { Board().layerStack }, rules: { Board().rules }, classes: {
            runs.withLock { $0 += 1 }
            var result = PcbClasses()
            result.netClasses = [.init(name: "Fast", members: ["P", "N"])]
            return result
        })
        let copy = board
        #expect(runs.withLock { $0 } == 0)
        #expect(board.classes == copy.classes && board.classes.netClasses.count == 1)
        #expect(runs.withLock { $0 } == 1)
        board.classes.netClasses[0].members = ["changed"]
        #expect(copy.classes.netClasses[0].members == ["P", "N"])
        #expect(board.classes.netClasses[0].members == ["changed"])
    }

    @Test func userClassViewSkipsBuiltInsAndKeepsLastDuplicate() {
        var classes = PcbClasses()
        classes.netClasses = [.init(name: "All Nets", members: ["all"], builtIn: true),
                              .init(name: "Fast", members: ["old"]), .init(name: "Fast", members: ["new"])]
        #expect(classes.userNetClasses == ["Fast": ["new"]])
    }
}
