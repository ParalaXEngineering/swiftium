import Foundation
import Metal
import SwiftiumDerived
import SwiftiumModel
import SwiftiumRender
import SwiftiumSTEP
import SwiftiumEditor
import Synchronization

extension Board3DRendererHost: Board3DHost {}

/// The app part of `Board3DBuild`: its Metal renderer host and GPU stack, and the STEP loader it builds with.
extension Board3DBuild {
    /// The 3D renderer of `scene`, created on first use and kept so showing 3D again does not rebuild it; dropped with the scene.
    var host: Board3DRendererHost {
        if let host = hostSlot as? Board3DRendererHost { return host }
        let host = Board3DRendererHost(); hostSlot = host; return host
    }
    /// The stack rows on the GPU; `scene` then carries empty row meshes.
    var stack: PCB3DStackBuffers? { stackSlot as? PCB3DStackBuffers }

    /// At launch: builds read STEP models (`PCB3DLoader`) and upload the stack to the GPU on the loader's task as soon as it
    /// exists, releasing its CPU meshes before any snapshot.
    static func installLoader() {
        loader = { input, snapshot in
            let stack = Mutex<PCB3DStackBuffers?>(nil), device = MTLCreateSystemDefaultDevice()
            let scene = try await PCB3DLoader.build(input, prepare: { scene, cancelled in
                if let device { let buffers = try PCB3DStackBuffers(releasing: &scene, device: device, cancelled: cancelled); stack.withLock { $0 = buffers } }
            }) { progress in snapshot((progress.scene, progress.loadedModels, progress.totalModels, stack.withLock { $0 })) }
            return (scene, stack.withLock { $0 })
        }
    }
}
