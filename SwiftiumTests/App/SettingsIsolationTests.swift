import Foundation
import SwiftiumEditorLibrary
import SwiftUI
import Testing
import SwiftiumSession
import SwiftiumEditor
@testable import SwiftiumApp

struct IsolatedSettings: TestTrait, TestScoping {
    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        try await EditorSettings.$testStore.withValue(TestSettings()) { try await function() }
    }
}

extension Trait where Self == IsolatedSettings {
    static var isolatedSettings: Self { Self() }
}

@Test func settingsDetectHostedTestsWithoutTheConfigurationEnvironmentVariable() {
    #expect(EditorSettings.isTesting)
    #expect(EditorSettings.store !== UserDefaults.standard)
    #expect(EditorSettings.unit() == .mil && EditorSettings.grid(.mil) == 100)
    #expect(EditorSettings.isTestHost(environment: [:], bundles: [], hasXCTest: true))
    #expect(EditorSettings.isTestHost(environment: [:], bundles: [URL(filePath: "/tmp/SwiftiumTests.xctest")], hasXCTest: false))
    for key in ["XCTestConfigurationFilePath", "XCTestBundlePath", "XCTestBundleInjectPath", "XCTestSessionIdentifier"] {
        #expect(EditorSettings.isTestHost(environment: [key: "test"], bundles: [], hasXCTest: false))
    }
    #expect(!EditorSettings.isTestHost(environment: [:], bundles: [], hasXCTest: false))
}

@MainActor @Test(.isolatedSettings) func settingsSuitesAreSeparateAndAppStorageUsesTheScopedStore() {
    let defaults = EditorSettings.store, other = TestSettings()
    defer { withExtendedLifetime(other) {} }
    other.defaults.set("owner-like-value", forKey: EditorSettings.unitKey)
    #expect(defaults.object(forKey: EditorSettings.unitKey) == nil)
    #expect(EditorSettings.unit() == .mil)
    let storage = AppStorage(wrappedValue: "mil", EditorSettings.unitKey, store: defaults)
    storage.wrappedValue = "mm"
    #expect(EditorSettings.unit() == .mm && defaults.string(forKey: EditorSettings.unitKey) == "mm")
    defaults.set(0.5, forKey: EditorSettings.gridKey(.mm))
    #expect(EditorSettings.grid(.mm) == 0.5)
    #expect(other.defaults.string(forKey: EditorSettings.unitKey) == "owner-like-value")
}

// The fresh-grid and parallel-scope checks moved to SwiftiumEditorTests/Workspace/EditorSettingsTests.swift.

@MainActor @Test func defaultLibrarySettingsStartEmptyInTheTestHost() async {
    let settings = LibrarySettingsModel()
    await settings.load()
    #expect(settings.error == nil && settings.libraries.isEmpty)
}
