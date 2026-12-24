import Foundation
import Metal
import os

/// What iOS will actually give a Sidecar process: measured, never spec-sheet.
struct ProbeReport {
    var physicalMemory: UInt64 = 0
    var availableToApp: Int = 0
    var thermalState: String = ""
    var gpuName: String = ""
    var gpuFamily: String = ""
    var gpuMaxWorkingSet: UInt64 = 0
    var gpuUnifiedMemory: Bool = false
    var gpuMaxBufferLength: Int = 0

    static func capture() -> ProbeReport {
        var r = ProbeReport()
        r.physicalMemory = ProcessInfo.processInfo.physicalMemory
        r.availableToApp = os_proc_available_memory()
        r.thermalState = Self.thermal(ProcessInfo.processInfo.thermalState)
        if let dev = MTLCreateSystemDefaultDevice() {
            r.gpuName = dev.name
            r.gpuFamily = Self.highestFamily(dev)
            r.gpuMaxWorkingSet = dev.recommendedMaxWorkingSetSize
            r.gpuUnifiedMemory = dev.hasUnifiedMemory
            r.gpuMaxBufferLength = dev.maxBufferLength
        }
        return r
    }

    private static func thermal(_ s: ProcessInfo.ThermalState) -> String {
        switch s {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    private static func highestFamily(_ dev: MTLDevice) -> String {
        // Walk down from the newest family this SDK knows.
        let families: [(MTLGPUFamily, String)] = [
            (.apple9, "apple9"), (.apple8, "apple8"), (.apple7, "apple7"),
            (.apple6, "apple6"), (.apple5, "apple5"),
        ]
        for (f, name) in families where dev.supportsFamily(f) { return name }
        return "unknown"
    }
}
