#if os(macOS)
import Foundation
import SwiftiumTestSupport
import Testing

@Suite(.serialized)
struct CorpusCoverageTests {
    /// The outer run's scratch path, from the loaded .xctest: <scratch>/out/Products/Debug/X.xctest
    /// (new build system) or <scratch>/<triple>/debug/X.xctest (classic); empty when unknown.
    static var scratchArguments: [String] {
        // Swift Testing runs in a helper process, so Bundle.allBundles is empty: scan the loaded images.
        guard let image = (0..<_dyld_image_count()).compactMap({ _dyld_get_image_name($0).map(String.init(cString:)) })
            .first(where: { $0.contains(".xctest/") }),
            let range = image.range(of: ".xctest/") else { return [] }
        var url = URL(filePath: String(image[..<range.lowerBound]) + ".xctest").deletingLastPathComponent()
        let parts = url.pathComponents
        if parts.suffix(3) == ["out", "Products", "Debug"] { url = url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
        else if parts.last == "debug" { url = url.deletingLastPathComponent().deletingLastPathComponent() }
        else { return [] }
        return ["--scratch-path", url.path]
    }

    @Test(arguments: ["missing", "empty", "symlink"], [false, true])
    func missingInputsCancelPublicChecksAndFailQualification(input: String, qualifying: Bool) throws {
        let folder = Corpus.package.appending(path: ".build/m3-coverage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // Named `boards` inside its own `resources` folder: the resources root (private boards, evidence, ...) is then the temp one too.
        let root = folder.appending(path: "resources/boards")
        try FileManager.default.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
        if input == "empty" { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
        if input == "symlink" {
            let target = folder.appending(path: "target")
            // Inside a manifest board folder: `Corpus.files` walks only those.
            try FileManager.default.createDirectory(at: target.appending(path: "urukul"), withIntermediateDirectories: true)
            try Data(TestCFB([("Board6/Data", [1, 0, 0, 0, 0])]).bytes).write(to: target.appending(path: "urukul/one.PcbDoc"))
            try FileManager.default.createSymbolicLink(at: root, withDestinationURL: target)
        }
        let developer = "/Applications/Xcode.app/Contents/Developer"
        let filter = "libraryAndProjectCorpusExplicitCoverage|libraryViaCorpusRecordsReencodeUnchanged|gateFilesMatchTheManifest|everyCorpusBinaryBoardReencodesExactly"
        let run = try TestProcess.run(URL(filePath: "/usr/bin/env"), [
            "-u", "SWIFTIUM_QUALIFY_GATES", "DEVELOPER_DIR=\(developer)",
            "CLANG_MODULE_CACHE_PATH=\(Corpus.package.appending(path: ".build/module-cache").path)",
            "TMPDIR=\(folder.path)", "SWIFTIUM_CORPUS=\(root.path)",
        ] + (qualifying ? ["SWIFTIUM_QUALIFY_GATES=1"] : []) + [
            "\(developer)/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift",
            "test", "--disable-sandbox", "--skip-build", "--package-path", Corpus.package.path, "--filter", filter,
        ] + Self.scratchArguments, timeout: 120)
        let output = run.out + run.err
        #expect(output.contains("Test libraryAndProjectCorpusExplicitCoverage() was cancelled"), "\(output)")
        #expect(output.contains("Test libraryViaCorpusRecordsReencodeUnchanged() was cancelled"), "\(output)")
        if qualifying || input == "symlink" {
            #expect(run.status != 0, "\(output)")
            #expect(output.contains("Test everyCorpusBinaryBoardReencodesExactly() failed"), "\(output)")
        } else {
            #expect(run.status == 0, "\(output)")
            #expect(output.contains("Test everyCorpusBinaryBoardReencodesExactly() was cancelled"), "\(output)")
        }
        if qualifying {
            for id in ["R1", "R2", "R3"] { #expect(output.contains("gate input \(id) missing:"), "\(output)") }
        }
        if input == "symlink" {
            #expect(output.contains("G1b unchanged typed re-encode: 1 binary PCB files byte-identical"), "\(output)")
        }
    }
}
#endif
