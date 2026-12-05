import Foundation

/// A project folder holding one PcbDoc with these bytes.
public func pcbProject(_ bytes: [UInt8]) throws -> (folder: URL, board: URL) {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data(bytes).write(to: folder.appending(path: "B.PcbDoc"))
    try Data("[Design]\n[Document1]\nDocumentPath=B.PcbDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    return (folder, folder.appending(path: "B.PcbDoc"))
}

/// One top-layer track, with no net, polygon or component.
public func oneTrackBoard() -> [UInt8] {
    func le(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
    func props(_ text: String) -> [UInt8] { le(text.utf8.count + 1) + Array(text.utf8) + [0] }
    let header: [UInt8] = [1, 0x0C, 0] + [UInt8](repeating: 0xFF, count: 10)
    let track = header + [100, 200, 300, 400, 50].flatMap(le)
    return TestCFB([("Board6/Data", props("|LAYER1NAME=Top")), ("Tracks6/Data", [4] + le(track.count) + track)]).bytes
}
