import Foundation
import SwiftiumModel
import SwiftiumSession

/// Settings > Editor (editor-ux G6), app preferences: the unit and snap grid a new library tab starts with (no file stores
/// them here), and the mask expansions a pad in Rule mode takes where no design rule applies (G2; a PcbLib has no rules).
public enum EditorSettings {
    public static func selectionFilterKey(_ path: String) -> String { "editorSelectionFilter." + DocumentStore.locator(path) }
    public static func selectionFilter(_ path: String, store: UserDefaults) -> SelectionFilter {
        .init(disabled: Set(store.stringArray(forKey: selectionFilterKey(path)) ?? []))
    }
    public static func bomColumnsKey(_ document: URL?) -> String { "bomColumns." + (document?.standardizedFileURL.path ?? "preview") }
    public static let unitKey = "editorUnit", solderKey = "editorSolderMask", pasteKey = "editorPasteMask"
    public enum SnapTarget: String, CaseIterable {
        case grid, pads, vias, vertices, arcs, midpoints, outline, origins, axis
        public var title: String {
            switch self {
            case .grid: "Snap to Grid"; case .pads: "Pad centres"; case .vias: "Via centres"; case .vertices: "Track and line vertices"
            case .arcs: "Arc centres and ends"; case .midpoints: "Track midpoints"; case .outline: "Board outline vertices"
            case .origins: "Component origins"; case .axis: "Object axis guides"
            }
        }
        /// DF-1330: the targets only a board's object snap offers (the footprint editor has no outline, components or guides).
        public var boardOnly: Bool { [.outline, .origins, .axis].contains(self) }
    }
    public static func snapKey(_ target: SnapTarget, schematic: Bool) -> String { "editorSnap.\(schematic ? "schematic" : "pcb").\(target.rawValue)" }
    public static func setSnap(_ target: SnapTarget, enabled: Bool, schematic: Bool, store: UserDefaults = EditorSettings.store) {
        store.set(enabled, forKey: snapKey(target, schematic: schematic))
    }
    public static func snap(_ target: SnapTarget, schematic: Bool, store: UserDefaults = EditorSettings.store) -> Bool {
        store.object(forKey: snapKey(target, schematic: schematic)) as? Bool ?? true
    }
    /// Altium's "Objects for snapping" (Shift+E cycles, or the Grid and Snap dialog): the layers a board's object snap looks at.
    /// The Grid and Snap toggles above still choose the kinds.
    public enum SnapScope: String, CaseIterable {
        case allLayers, currentLayer, off
        public var title: String { switch self { case .allLayers: "All Layers"; case .currentLayer: "Current Layer"; case .off: "Off" } }
        public var next: SnapScope { let all = Self.allCases; return all[(all.firstIndex(of: self)! + 1) % all.count] }
    }
    public static let snapScopeKey = "editorSnapScope.pcb"
    public static func snapScope(_ store: UserDefaults = EditorSettings.store) -> SnapScope { store.string(forKey: snapScopeKey).flatMap(SnapScope.init) ?? .allLayers }
    public static func setSnapScope(_ scope: SnapScope, store: UserDefaults = EditorSettings.store) { store.set(scope.rawValue, forKey: snapScopeKey) }
    public static func gridKey(_ unit: LengthUnit) -> String { "editorGrid." + unit.rawValue }
    public static let isTesting = SessionSupport.isTesting
    public static func isTestHost(environment: [String: String], bundles: [URL], hasXCTest: Bool) -> Bool {
        SessionSupport.isTestHost(environment: environment, bundles: bundles, hasXCTest: hasXCTest)
    }
    @TaskLocal public static var testStore: TestSettings?
    private static let processSettings: TestSettings? = {
        guard isTesting else { return nil }
        let settings = TestSettings(); processSuite = settings.suite
        atexit { if let suite = EditorSettings.processSuite { UserDefaults.removeSuite(suite) } }   // statics never deinit
        return settings
    }()
    nonisolated(unsafe) private static var processSuite: String?
    public static var store: UserDefaults { testStore?.defaults ?? processSettings?.defaults ?? .standard }
    public static func unit(_ store: UserDefaults = EditorSettings.store) -> LengthUnit { store.string(forKey: unitKey).flatMap(LengthUnit.init) ?? .mil }
    /// A preset value in `unit`: 100 mil, or its 2.54 mm equivalent.
    public static let standardGrid = (mil: 100.0, mm: 2.54)
    public static func grid(_ unit: LengthUnit, _ store: UserDefaults = EditorSettings.store) -> Double {
        let value = store.double(forKey: gridKey(unit)); return value > 0 ? value : unit == .mil ? standardGrid.mil : standardGrid.mm
    }
    /// Altium's defaults: solder mask 4 mil, paste 0 (1/10000 mil).
    public static let standardSolder = 40_000
    public static func solder(_ store: UserDefaults = EditorSettings.store) -> Int64 { Int64(store.object(forKey: solderKey) as? Int ?? standardSolder) }
    public static func paste(_ store: UserDefaults = EditorSettings.store) -> Int64 { Int64(store.object(forKey: pasteKey) as? Int ?? 0) }
    /// Altium's PCB Editor > General "Repour polygons after modification" (pour R2d): a board edit repours the pours it made stale.
    public static let repourKey = "pcbRepourAfterModification"
    public static func repoursAfterEdits(_ store: UserDefaults = EditorSettings.store) -> Bool { store.object(forKey: repourKey) as? Bool ?? true }
    /// Altium's PCB Editor > General "Rotation Step" (DF-1480): degrees one Space turns the selection or the moving object; 90
    /// unless the stored value is inside (0, 360).
    public static let rotationStepKey = "pcbRotationStep"
    public static func rotationStep(_ store: UserDefaults = EditorSettings.store) -> Double {
        let step = store.object(forKey: rotationStepKey) as? Double ?? 90; return step > 0 && step < 360 ? step : 90
    }
}

extension EditorSettings {
    public static let templateKey = "schematicDefaultTemplate"
    public static let sheetSizeKey = "schematicDefaultSize"
    public static func setTemplate(_ url: URL?, store: UserDefaults = EditorSettings.store) throws {
        guard let url else { store.removeObject(forKey: templateKey); return }
        guard url.pathExtension.lowercased() == "schdot" else { throw CocoaError(.fileReadUnknown) }
        let access = SecurityScopedAccess.platform
        let held = access.start(url); defer { if held { access.stop(url) } }
        store.set(try access.bookmark(url, writable: false), forKey: templateKey)
    }
    public static func template(store: UserDefaults = EditorSettings.store) throws -> URL? {
        guard let data = store.data(forKey: templateKey) else { return nil }
        let (url, stale) = try SecurityScopedAccess.platform.resolve(data)
        if stale { try setTemplate(url, store: store) }
        return url
    }
}

extension EditorSettings {
    /// Folder bookmarks (template-workflow plan 3.2): the templates folder (unset until the first template is saved or it is
    /// chosen in Settings > Projects) and the Create Project dialog's last parent folder. Writable: both receive new folders.
    public static let templatesFolderKey = "projectTemplatesFolder", lastProjectParentKey = "lastProjectParent"
    public static func setFolder(_ url: URL?, forKey key: String, store: UserDefaults = EditorSettings.store) throws {
        guard let url else { store.removeObject(forKey: key); return }
        let access = SecurityScopedAccess.platform
        let held = access.start(url); defer { if held { access.stop(url) } }
        store.set(try access.bookmark(url, writable: true), forKey: key)
    }
    /// The bookmarked folder, nil when unset; throws when it cannot be found (never asks to mount a volume).
    public static func folder(forKey key: String, store: UserDefaults = EditorSettings.store) throws -> URL? {
        guard let data = store.data(forKey: key) else { return nil }
        let access = SecurityScopedAccess.platform
        let (url, stale) = try access.resolve(data, quiet: true)
        // The scope is held around the check: a sandboxed iPad sees nothing outside its container without it.
        let held = access.start(url); defer { if held { access.stop(url) } }
        guard FileManager.default.fileExists(atPath: url.path) else { throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: url.path]) }
        if stale { try? setFolder(url, forKey: key, store: store) }
        return url
    }
    /// The path a folder bookmark was made for, also when the folder is gone (shown as missing).
    public static func folderPath(forKey key: String, store: UserDefaults = EditorSettings.store) -> String? {
        store.data(forKey: key).flatMap { URL.resourceValues(forKeys: [.pathKey], fromBookmarkData: $0)?.path }
    }
}

extension EditorSettings {
    /// Settings > Editor > GPU: features that run on Metal when the device has one (the app applies them); none = CPU.
    public enum GpuFeature: String, CaseIterable, Sendable {
        case drc
        public var title: String { switch self { case .drc: "DRC on GPU" } }
    }
    public static let gpuFeaturesKey = "gpuFeatures"
    /// Stored strings this build does not know (later features) are ignored, and kept by `setGpuFeature`.
    public static func gpuFeatures(_ store: UserDefaults = EditorSettings.store) -> Set<GpuFeature> {
        Set((store.stringArray(forKey: gpuFeaturesKey) ?? []).compactMap(GpuFeature.init))
    }
    public static func setGpuFeature(_ feature: GpuFeature, enabled: Bool, store: UserDefaults = EditorSettings.store) {
        var stored = (store.stringArray(forKey: gpuFeaturesKey) ?? []).filter { $0 != feature.rawValue }
        if enabled { stored.append(feature.rawValue) }
        store.set(stored, forKey: gpuFeaturesKey)
    }
}

extension EditorSettings {
    public static let projectParametersKey = "projectDefaultParameters"
    public static func projectParameters(_ store: UserDefaults = EditorSettings.store) -> [ProjectParameter] {
        guard let data = store.data(forKey: projectParametersKey), let rows = try? JSONDecoder().decode([ProjectParameter].self, from: data) else { return ProjectParameter.defaults }
        return rows
    }
    public static func setProjectParameters(_ rows: [ProjectParameter], store: UserDefaults = EditorSettings.store) throws {
        let rows = rows.map { ProjectParameter(name: $0.name, value: $0.value) }
        try ProjectFile.checkParameters(rows)
        store.set(try JSONEncoder().encode(rows), forKey: projectParametersKey)
    }
}
