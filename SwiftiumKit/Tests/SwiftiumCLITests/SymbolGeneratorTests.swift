#if os(macOS)
import Foundation
import SwiftiumTestSupport
import Testing

@Suite struct SymbolGeneratorTests {
    @Test func checkedInSymbolsMatchOfflineGeneratorByteForByte() throws {
        let process = try TestProcess.run(URL(filePath: "/usr/bin/python3"),
            [Corpus.repo.appending(path: "tools/symbols/generate.py").path, "--check"], mergeStandardError: true)
        let output = process.out
        #expect(process.status == 0, "\(output)")
        #expect(output.contains("13 symbols match byte for byte"))
    }
}
#endif
