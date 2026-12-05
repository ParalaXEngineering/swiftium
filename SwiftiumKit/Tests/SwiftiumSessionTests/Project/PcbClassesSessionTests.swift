import Foundation
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing

@Suite struct PcbClassesSessionTests {
    @Test func boardQueryExposesClassesAndPairsAsModelValues() async throws {
        let folder = Corpus.package.appending(path: ".build/q7b-session/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func props(_ text: String) -> [UInt8] {
            (0..<4).map { UInt8(truncatingIfNeeded: (text.utf8.count + 1) >> ($0 * 8)) } + Array(text.utf8) + [0]
        }
        let file = folder.appending(path: "B.PcbDoc")
        let bytes = Data(TestCFB([("Board6/Data", props("|LAYER1NAME=Top")),
            ("Classes6/Data", props("|NAME=Fast|KIND=0|M0=P|M1=N")),
            ("DifferentialPairs6/Data", props("|NAME=CLK|POSITIVENETNAME=P|NEGATIVENETNAME=N"))]).bytes)
        try bytes.write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let classes: PcbClasses = try await project.board(at: file.path).classes
        #expect(classes.netClasses == [.init(name: "Fast", members: ["P", "N"])])
        #expect(classes.differentialPairs == [.init(name: "CLK", positiveNet: "P", negativeNet: "N")])
        #expect(try Data(contentsOf: file) == bytes)
        await project.close()
    }
}
