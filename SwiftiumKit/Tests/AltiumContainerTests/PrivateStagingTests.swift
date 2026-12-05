import Foundation
import Testing
import AltiumContainer

@Test func libraryEditingStageIsCreatedPrivateAndCanPreserveFinalMode() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:directory) }
    let destination = directory.appending(path:"Private.bin")
    try await saveStaged(Data([1,2,3]),to:destination) { _ in
        let stage = try #require(FileManager.default.contentsOfDirectory(at:directory,includingPropertiesForKeys:nil).first { $0.pathExtension == "tmp" })
        #expect((try FileManager.default.attributesOfItem(atPath:stage.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }
    try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: destination.path)
    try await saveStaged(Data([4,5,6]),to:destination,posixMode:0o640)
    #expect((try FileManager.default.attributesOfItem(atPath:destination.path)[.posixPermissions] as? NSNumber)?.intValue == 0o640)
    #expect(try Data(contentsOf:destination) == Data([4,5,6]))
}
