import Foundation
import Synchronization
import Testing
import SwiftiumModel
import SwiftiumSession
import SwiftiumEditorLibrary

/// DF-45: the library-root access `templateFiles` starts is stopped again, once per start.
@MainActor @Test func templateRootAccessStopsWhenTheLibraryIsDisabledRelinkedOrTheModelGoes() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "TemplateRoots-" + UUID().uuidString, directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    let other = root.appending(path: "Other", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root.appending(path: "Templates"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
    // The enabled catalog (sqlite, DbLib, IntLib) also leases its files and root for the ECO footprint lookup (EC1), so the counts here
    // are all leases: `live` (starts - stops) is the number of grants held, and the template root adds one while it is listed.
    let library = root.appending(path: "Parts.sqlite")
    try Data().write(to: library); try Data().write(to: root.appending(path: "Templates/BOM.xlsx"))
    let stops = Mutex(0)
    var settings: LibrarySettingsModel? = LibrarySettingsModel(url: root.appending(path: "libraries.json"), stopLocationAccess: { _ in stops.withLock { $0 += 1 } })
    var starts = 0
    settings!.startLocationAccess = { _ in starts += 1; return true }
    await settings!.add([library]); let entry = try #require(settings!.libraries.first?.library)
    await settings!.setLocation(entry.id, role: .libraryRoot, url: root)
    #expect(await settings!.templateFiles().map(\.lastPathComponent) == ["BOM.xlsx"])
    let held = starts - stops.withLock { $0 }
    #expect(held > 0)  // the catalog's grants; the template root shares the root's scope with them (a second start is stopped at once)
    _ = await settings!.templateFiles()
    #expect(starts - stops.withLock { $0 } == held)
    await settings!.setEnabled(entry, false)
    #expect(stops.withLock { $0 } == starts)
    let startsDisabled = starts
    #expect(await settings!.templateFiles().isEmpty && starts == startsDisabled)
    await settings!.setEnabled(entry, true)
    _ = await settings!.templateFiles()
    #expect(starts - stops.withLock { $0 } == held)
    await settings!.setLocation(entry.id, role: .libraryRoot, url: other)
    _ = await settings!.templateFiles()
    #expect(starts - stops.withLock { $0 } == held)
    // Relinking the library root to the same folder drops the old template lease; the next listing leases it again.
    await settings!.setLocation(entry.id, role: .libraryRoot, url: other)
    #expect(starts - stops.withLock { $0 } == held)
    _ = await settings!.templateFiles()
    #expect(starts - stops.withLock { $0 } == held)
    // A listing overtaken by a disable leaves no lease behind (interleaving is scheduler-dependent, the outcome is not).
    await settings!.setEnabled(entry, true)
    do {  // the extra strong reference lives only here, so the deinit check below can run
    let model = settings!
    let listing = Task { @MainActor in await model.templateFiles() }
    await settings!.setEnabled(entry, false)
    _ = await listing.value
    #expect(await settings!.templateFiles().isEmpty)
    #expect(stops.withLock { $0 } == starts)
    // Same for a listing racing a removal and a reload: no lease for the old root remains.
    await settings!.setEnabled(entry, true)
    let racing = Task { @MainActor in await model.templateFiles() }
    await settings!.remove(entry)
    _ = await racing.value
    #expect(stops.withLock { $0 } == starts)
    #expect(await settings!.templateFiles().isEmpty)
    let reloading = Task { @MainActor in await model.templateFiles() }
    await settings!.reload()
    _ = await reloading.value
    #expect(await settings!.templateFiles().isEmpty && stops.withLock { $0 } == starts)
    // A listing racing clearLocation leaves no lease for the cleared root.
    await settings!.add([library]); let again = try #require(settings!.libraries.first?.library)
    await settings!.setLocation(again.id, role: .libraryRoot, url: root)
    _ = await settings!.templateFiles()
    let clearing = Task { @MainActor in await model.templateFiles() }
    await settings!.clearLocation(again.id, role: .libraryRoot)
    _ = await clearing.value
    // The enabled catalog keeps its file grant (the root was cleared): one grant, not a template lease.
    #expect(starts - stops.withLock { $0 } == 1)
    _ = await settings!.templateFiles()
    #expect(starts - stops.withLock { $0 } == 1)
    let cancelled = Task { @MainActor in await model.templateFiles() }
    cancelled.cancel()
    #expect(await cancelled.value.isEmpty)
    // A disable queued behind a listing: the result holds no template under the released root, and no lease remains.
    await settings!.add([library]); let last = try #require(settings!.libraries.first?.library)
    await settings!.setLocation(last.id, role: .libraryRoot, url: root)
    await settings!.setEnabled(last, true)
    let startsBefore = starts
    let queued = Task { @MainActor in await model.templateFiles() }
    await settings!.setEnabled(last, false)
    #expect(await queued.value.filter { $0.path.hasPrefix(root.standardizedFileURL.path + "/Templates") }.isEmpty)
    #expect(stops.withLock { $0 } == starts)
    // A caller cancelled while its work waits in the queue starts no lease.
    await settings!.setEnabled(last, true)
    let beforeCancel = starts
    let late = Task { @MainActor in await model.templateFiles() }
    await Task.yield()
    late.cancel()
    #expect(await late.value.isEmpty)
    #expect(starts == beforeCancel || starts == beforeCancel + 1)  // a start before the cancel is released again below
    await settings!.setEnabled(last, false)
    #expect(stops.withLock { $0 } == starts && startsBefore <= starts)
    }
    settings = nil
    #expect(stops.withLock { $0 } == starts)
}

/// Two libraries sharing one root folder: disabling one keeps the templates the other still leases.
@MainActor @Test func templatesUnderASharedRootStayWhileAnotherLibraryStillLeasesIt() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "SharedTemplateRoot-" + UUID().uuidString, directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root.appending(path: "Templates"), withIntermediateDirectories: true)
    try Data().write(to: root.appending(path: "Templates/BOM.xlsx"))
    let first = root.appending(path: "First.sqlite"), second = root.appending(path: "Second.sqlite")
    try Data().write(to: first); try Data().write(to: second)
    let settings = LibrarySettingsModel(url: root.appending(path: "libraries.json"))
    await settings.add([first, second])
    let entries = settings.libraries.map(\.library)
    #expect(entries.count == 2)
    for entry in entries { await settings.setLocation(entry.id, role: .libraryRoot, url: root) }
    await settings.setEnabled(entries[0], false)
    #expect(await settings.templateFiles().map(\.lastPathComponent) == ["BOM.xlsx"])
}

/// G4 (d): Settings removes one saved supplier key or resets them all through the merge the mapping step uses.
@MainActor @Test func settingsRemovesOneSupplierKeyAndResetsTheMapping() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "SupplierMapping-" + UUID().uuidString, directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let library = root.appending(path: "Parts.sqlite")
    try Data().write(to: library)
    let settings = LibrarySettingsModel(url: root.appending(path: "libraries.json"))
    await settings.add([library])
    _ = try await settings.mergeSupplierFields(["manufacturer": "Maker", "description": "", "min:parameter:Temp": "Temp Min"], for: library)
    #expect(await settings.supplierFields(for: library).count == 3)
    _ = try await settings.mergeSupplierFields(["description": nil], for: library)
    #expect(await settings.supplierFields(for: library) == ["manufacturer": "Maker", "min:parameter:Temp": "Temp Min"])
    // Reset drops the whole mapping in one registry turn, a key saved since the list was shown included; every save bumps the version the list follows.
    _ = try await settings.mergeSupplierFields(["datasheet": "Doc"], for: library)
    #expect(try await settings.resetSupplierFields(for: library) == [:])
    #expect(await settings.supplierFields(for: library).isEmpty && settings.supplierFieldsVersion == 4)
    #expect(try await settings.resetSupplierFields(for: root.appending(path: "Other.sqlite")) == nil && settings.supplierFieldsVersion == 4)
}

/// The naming setting (naming plan 4.1): saved per library, read back, and a save bumps the version open catalog tabs follow.
@MainActor @Test func settingsSavesTheNamingSetting() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "NamingSetting-" + UUID().uuidString, directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let library = root.appending(path: "Parts.sqlite")
    try Data().write(to: library)
    let settings = LibrarySettingsModel(url: root.appending(path: "libraries.json"))
    await settings.add([library])
    #expect(await settings.naming(for: library) == NamingSetting() && settings.supplierFieldsVersion == 0)
    try await settings.setNaming(NamingSetting(convention: .swiftium, kilo: .lower), for: library)
    #expect(await settings.naming(for: library) == NamingSetting(convention: .swiftium, kilo: .lower) && settings.supplierFieldsVersion == 1)
    try await settings.setNaming(NamingSetting(), for: root.appending(path: "Other.sqlite"))
    #expect(settings.supplierFieldsVersion == 1)
}
