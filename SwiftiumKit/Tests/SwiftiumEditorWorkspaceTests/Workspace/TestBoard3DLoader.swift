import SwiftiumEditor
import SwiftiumSTEP

/// The app's 3D loader (`Board3DBuild.installLoader()` in `Swiftium/PCB/Board3DBuild.swift`) reads STEP models with `PCB3DLoader`
/// and uploads the stack to Metal; without any loader a build reports an error. Package tests install the same STEP loader
/// without the GPU upload (`prepare` is nil, so the scene keeps its CPU meshes and no stack buffer exists).
@MainActor func installTestBoard3DLoader() {
    Board3DBuild.loader = { input, snapshot in
        let scene = try await PCB3DLoader.build(input, progress: { progress in snapshot((progress.scene, progress.loadedModels, progress.totalModels, nil)) })
        return (scene, nil)
    }
}
