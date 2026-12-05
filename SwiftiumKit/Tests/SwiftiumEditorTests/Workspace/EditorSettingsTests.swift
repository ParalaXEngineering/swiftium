import Foundation
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession
import Testing

// Moved from the hosted SettingsIsolationTests; the host detection and AppStorage checks stay hosted.

@Test func freshSettingsUse100MilAndKeepExistingGridAndSnapChoices() {
    EditorSettings.$testStore.withValue(TestSettings()) {
        let defaults = EditorSettings.store
        #expect(EditorSettings.grid(.mil) == 100 && EditorSettings.grid(.mm) == 2.54)
        #expect(EditorSettings.snap(.grid, schematic: true))
        #expect(defaults.object(forKey: EditorSettings.gridKey(.mil)) == nil)
        defaults.set(10.0, forKey: EditorSettings.gridKey(.mil))
        defaults.set(0.254, forKey: EditorSettings.gridKey(.mm))
        EditorSettings.setSnap(.grid, enabled: false, schematic: true)
        #expect(EditorSettings.grid(.mil) == 10 && EditorSettings.grid(.mm) == 0.254)
        #expect(!EditorSettings.snap(.grid, schematic: true))
    }
}

@Test func parallelSettingsScopesDoNotShareWrites() async {
    await withTaskGroup(of: Void.self) { group in
        for value in ["mil", "mm"] {
            group.addTask {
                await EditorSettings.$testStore.withValue(TestSettings()) {
                    EditorSettings.store.set(value, forKey: EditorSettings.unitKey)
                    await Task.yield()
                    #expect(EditorSettings.store.string(forKey: EditorSettings.unitKey) == value)
                }
            }
        }
    }
    #expect(EditorSettings.store.object(forKey: EditorSettings.unitKey) == nil)
}

/// Default project parameters round-trip through the store; invalid rows are refused and leave the stored rows.
@Test func projectParameterDefaultsRoundTripAndRefuseInvalidRows() throws {
    let settings = TestSettings(), store = settings.defaults
    #expect(EditorSettings.projectParameters(store) == ProjectParameter.defaults)
    try EditorSettings.setProjectParameters([ProjectParameter(name: "Owner", value: "QA")], store: store)
    #expect(EditorSettings.projectParameters(store) == [ProjectParameter(name: "Owner", value: "QA")])
    #expect(throws: (any Error).self) { try EditorSettings.setProjectParameters([ProjectParameter(name: ""), ProjectParameter(name: "")], store: store) }
    #expect(EditorSettings.projectParameters(store) == [ProjectParameter(name: "Owner", value: "QA")])
}

/// GPU features: none by default (CPU), a toggle round-trips, stored strings of later features are ignored and kept.
@Test func gpuFeaturesDefaultEmptyRoundTripAndIgnoreUnknown() {
    let settings = TestSettings(), store = settings.defaults
    #expect(EditorSettings.gpuFeatures(store).isEmpty)
    EditorSettings.setGpuFeature(.drc, enabled: true, store: store)
    #expect(EditorSettings.gpuFeatures(store) == [.drc])
    store.set(["routing", "drc"], forKey: EditorSettings.gpuFeaturesKey)
    #expect(EditorSettings.gpuFeatures(store) == [.drc])
    EditorSettings.setGpuFeature(.drc, enabled: false, store: store)
    #expect(EditorSettings.gpuFeatures(store).isEmpty)
    #expect(store.stringArray(forKey: EditorSettings.gpuFeaturesKey) == ["routing"])
}
