// Compile with SwiftiumKit/Sources/SwiftiumTestSupport/TestCFB.swift; writes only generated fixtures.
import Foundation

@main enum SchematicFixtures {
    static func main() throws {
        guard CommandLine.arguments.count == 2 else {
            throw NSError(domain:"Usage: schematic-fixtures <new-directory>",code:1)
        }
        let directory = URL(fileURLWithPath:CommandLine.arguments[1])
        guard !FileManager.default.fileExists(atPath:directory.path) else {
            throw NSError(domain:"Output directory already exists",code:1)
        }
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        func block(_ text: String) -> [UInt8] {
            let bytes = Array(text.utf8)+[0], n = UInt32(bytes.count)
            return (0..<4).map { UInt8(truncatingIfNeeded:n >> ($0*8)) } + bytes
        }
        for style in 0...1 {
            let records = [
                "|HEADER=Protel for Windows - Schematic Capture Binary File Version 5.0|WEIGHT=5",
                "|RECORD=31|SHEETSTYLE=0|BORDERON=T|TITLEBLOCKON=T|DOCUMENTBORDERSTYLE=\(style)|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Arial|SYSTEMFONT=1|AREACOLOR=16777215",
                "|RECORD=41|NAME=Title|TEXT=Fixture board|ISHIDDEN=T",
                "|RECORD=41|NAME=Revision|TEXT=B|ISHIDDEN=T",
                "|RECORD=41|NAME=DocumentNumber|TEXT=DOC123|ISHIDDEN=T",
                "|RECORD=41|NAME=CompanyName|TEXT=Example|ISHIDDEN=T"
            ]
            let file = directory.appendingPathComponent("titleblock-\(style).SchDoc")
            try Data(TestCFB([("FileHeader",records.flatMap(block))]).bytes).write(to:file,options:.withoutOverwriting)
        }
    }
}
