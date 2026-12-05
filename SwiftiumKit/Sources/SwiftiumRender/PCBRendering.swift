import Metal
import Foundation
import SwiftiumDerived

public enum PCBRendering {
    @MainActor public static func png(scene: PCBScene, view: PCBViewState, width: Int, height: Int,
                                      backend: PCBRenderBackend, style: PCBRenderStyle = .init()) throws -> Data {
        switch backend {
        case .coreGraphics: return try CoreGraphicsPCBRenderer.png(scene:scene,view:view,width:width,height:height,style:style)
        case .metal: return try MetalPCBRenderer(scene:scene).png(view:view,width:width,height:height,style:style)
        }
    }
    /// Offscreen throughput measurement; does not measure presentation deadlines or establish G2a.
    @MainActor public static func benchmark(scene: PCBScene, view: PCBViewState, width: Int, height: Int,
                                             frames: Int = 120, backend: PCBRenderBackend = .metal,
                                             style: PCBRenderStyle = .init()) throws -> PCBRenderBenchmark {
        try validateRenderSize(width,height,view)
        guard frames > 0, frames <= 100_000 else { throw PCBRenderError("Benchmark frame count must be 1...100000.") }
        var cpu: [Double] = [], gpu: [Double] = []; var device = "Core Graphics CPU", build: Double?
        if backend == .metal {
            // Timed a second time: the first build in a process also compiles the shared pipelines.
            _ = try MetalPCBRenderer(scene:scene)
            let start = ContinuousClock.now
            let renderer = try MetalPCBRenderer(scene:scene)
            build = (ContinuousClock.now-start) / .milliseconds(1)
            device = renderer.device.name
            let target = try renderer.makeTarget(width:width,height:height)
            for frame in 0..<(frames+3) {
                let result = try renderer.draw(to:target,view:view,style:style)
                result.commandBuffer.commit()
                result.commandBuffer.waitUntilCompleted()
                guard result.commandBuffer.status == .completed else { throw PCBRenderError("GPU benchmark frame failed.") }
                if frame >= 3 {
                    cpu.append(result.cpuEncodeMilliseconds)
                    let duration = result.commandBuffer.gpuEndTime-result.commandBuffer.gpuStartTime
                    if duration > 0 { gpu.append(duration*1000) }
                }
            }
        } else {
            for frame in 0..<(frames+3) {
                let start = ContinuousClock.now
                _ = try CoreGraphicsPCBRenderer.image(scene:scene,view:view,width:width,height:height,style:style)
                if frame >= 3 { cpu.append((ContinuousClock.now-start) / .milliseconds(1)) }
            }
        }
        var result = PCBRenderBenchmark(backend:backend,device:device,width:width,height:height,frames:frames,
            cpuMedianMilliseconds:PCBRenderBenchmark.quantile(cpu,0.5),cpuP99Milliseconds:PCBRenderBenchmark.quantile(cpu,0.99),
            gpuMedianMilliseconds:gpu.isEmpty ? nil : PCBRenderBenchmark.quantile(gpu,0.5),gpuP99Milliseconds:gpu.isEmpty ? nil : PCBRenderBenchmark.quantile(gpu,0.99),
            limitations:["Offscreen serial frames; presentation misses, granted refresh rate, sustained thermals and safe memory budget are unmeasured.","PCB stroke text uses third-party stroke-font glyph tables; Sans Serif/Serif advances are unverified against native output."])
        result.rendererMilliseconds = build
        return result
    }
}
