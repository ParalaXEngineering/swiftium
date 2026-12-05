import Foundation
import Testing
@testable import SwiftiumSession

/// `addFabProfile`: three items written once, tagged, the rules first and the via the default.
@Suite struct ProjectTemplateFabTests {
    @Test func addWritesThreeItemsThenNothing() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), url = root.appending(path: "S.PrjTpl")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try ProjectTemplate.writeStarter(to: url)
        let profile = try FabProfile.named("eurocircuits-6C", layers: 4)
        let before = try ProjectTemplate.load(from: url), start = try Data(contentsOf: url.appending(path: ProjectTemplate.manifestName))
        let plan = try ProjectTemplate.fabProfilePlan(profile, layers: 4, in: url)
        #expect(plan.map(\.path) == ["Stackups/eurocircuits-4L-1.55.stackup", "Rules/eurocircuits-6C.RUL", "v60h25m0mx0"] && plan.allSatisfy { $0.state == .new })
        #expect(try Data(contentsOf: url.appending(path: ProjectTemplate.manifestName)) == start)  // a plan writes nothing

        #expect(try await ProjectTemplate.addFabProfile(profile, layers: 4, thickness: 1.55, to: url) == plan)
        let template = try ProjectTemplate.load(from: url)
        let stackup = try #require(template.stackups.first { $0.path == plan[0].path })
        #expect(stackup.fab == "eurocircuits" && stackup.profile == "4L-1.55" && stackup.include)
        #expect(stackup.isDefault == (before.stackups.contains { $0.isDefault == true } ? nil : true))
        #expect(template.rules.first == .init(path: plan[1].path, fab: "eurocircuits", profile: "6C"))
        let vias = ProjectTemplate.readVias(template, issues: [], in: url).vias.map(\.via)
        let via = try #require(vias.first { $0.name == "v60h25m0mx0" })
        #expect(via.drill == 0.25 && via.pad == 0.6 && via.tenting == .both && !via.removeUnusedPads && via.group == .through)
        #expect(via.isDefault == !vias.contains { $0.name != via.name && $0.isDefault })
        #expect(await ProjectTemplate.check(folder: url).filter { $0.severity == .error }.isEmpty)

        // Idempotent: the same profile again reports every item as existing and changes nothing.
        let manifest = try Data(contentsOf: url.appending(path: ProjectTemplate.manifestName))
        #expect(try await ProjectTemplate.addFabProfile(profile, layers: 4, to: url).allSatisfy { $0.state == .exists })
        #expect(try Data(contentsOf: url.appending(path: ProjectTemplate.manifestName)) == manifest)
        // Another class of the same fab shares the build-up and the via size only when they match.
        let other = try await ProjectTemplate.addFabProfile(FabProfile.named("eurocircuits-8D", layers: 4), layers: 4, to: url)
        #expect(other.map(\.state) == [.exists, .new, .new])
        #expect(try ProjectTemplate.load(from: url).rules.prefix(2).map(\.path) == ["Rules/eurocircuits-8D.RUL", "Rules/eurocircuits-6C.RUL"])
        // Adding the first profile again moves its existing rule file back to first priority.
        let again = try await ProjectTemplate.addFabProfile(profile, layers: 4, to: url)
        #expect(again.map(\.state) == [.exists, .moved, .exists])
        #expect(try ProjectTemplate.load(from: url).rules.prefix(2).map(\.path) == ["Rules/eurocircuits-6C.RUL", "Rules/eurocircuits-8D.RUL"])
    }

    /// A non-default build-up gets its own file name and tag; the default keeps today's name; the exists check uses the new name.
    @Test func aNonDefaultBuildUpHasItsOwnFile() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), url = root.appending(path: "S.PrjTpl")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try ProjectTemplate.writeStarter(to: url)
        let profile = try FabProfile.named("jlcpcb-standard", layers: 4)
        #expect(try ProjectTemplate.fabProfilePlan(profile, layers: 4, in: url).first?.path == "Stackups/jlcpcb-4L-1.6.stackup")
        let plan = try ProjectTemplate.fabProfilePlan(profile, layers: 4, buildUp: "JLC04161H-3313", in: url)
        #expect(plan.first == .init(kind: .stackup, path: "Stackups/jlcpcb-4L-1.6-1h-3313.stackup", state: .new))
        try await ProjectTemplate.addFabProfile(profile, layers: 4, buildUp: "JLC04161H-3313", to: url)
        #expect(try ProjectTemplate.load(from: url).stackups.first { $0.path == plan[0].path }?.profile == "4L-1.6-1h-3313")
        #expect(try ProjectTemplate.fabProfilePlan(profile, layers: 4, buildUp: "JLC04161H-3313", in: url).first?.state == .exists)
        // The default build-up is still new: its own file name.
        #expect(try ProjectTemplate.fabProfilePlan(profile, layers: 4, in: url).first == .init(kind: .stackup, path: "Stackups/jlcpcb-4L-1.6.stackup", state: .new))
    }

    /// A via of the profile's size counts as existing whatever its name (legacy "Via 0.25/0.60", described, renamed).
    @Test(arguments: ["Via 0.25/0.60", "0.25/0.6 mm (BGA)"]) func aViaOfTheSameSizeUnderAnotherNameExists(name: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), url = root.appending(path: "S.PrjTpl")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try ProjectTemplate.writeStarter(to: url)
        let profile = try FabProfile.named("eurocircuits-6C", layers: 4)
        try ProjectTemplate.addVia(ViaTemplate(name: name, drill: 0.25, pad: 0.6), to: url)
        let count = { try ProjectTemplate.readVias(ProjectTemplate.load(from: url), issues: [], in: url).vias.count }
        let before = try count()
        let plan = try await ProjectTemplate.addFabProfile(profile, layers: 4, to: url)
        #expect(plan.last?.state == .exists)
        #expect(try count() == before)
    }
}
