import Foundation
import Metal
import MetalPerformanceShaders

/// Runs host-shipped fp16 matmuls on the phone GPU. One device and one queue,
/// created once; per-command cost is just buffers and an MPS encode.
///
/// Buffers are storageModeShared: on unified memory the wire bytes land where
/// the GPU reads them — no blit, no staging copy. Matrices are tightly packed
/// row-major fp16, exactly the wire layout, so the receive buffer is the
/// operand.
final class ComputeEngine {
    static let shared = ComputeEngine()

    private let device: MTLDevice?
    private let queue: MTLCommandQueue?

    private init() {
        device = MTLCreateSystemDefaultDevice()
        queue = device?.makeCommandQueue()
    }

    struct Result {
        let c: Data          // M*N fp16 row-major, little-endian
        let gpuNs: UInt64    // GPU-timestamped kernel time, phone-side truth
    }

    /// C = A·B. A is M*K fp16, B is K*N fp16, both row-major tightly packed.
    /// Returns nil when Metal is unavailable or the data does not match the dims.
    func matmul(m: Int, k: Int, n: Int, a: Data, b: Data) -> Result? {
        guard let device, let queue,
              m > 0, k > 0, n > 0,
              a.count == m * k * 2, b.count == k * n * 2,
              m * n * 2 <= device.maxBufferLength
        else { return nil }

        guard let bufA = device.makeBuffer(length: a.count, options: .storageModeShared),
              let bufB = device.makeBuffer(length: b.count, options: .storageModeShared),
              let bufC = device.makeBuffer(length: m * n * 2, options: .storageModeShared)
        else { return nil }
        a.withUnsafeBytes { bufA.contents().copyMemory(from: $0.baseAddress!, byteCount: a.count) }
        b.withUnsafeBytes { bufB.contents().copyMemory(from: $0.baseAddress!, byteCount: b.count) }

        // Tight rowBytes (columns * 2) rather than the MPS-preferred aligned
        // stride: it keeps the wire layout usable in place, and GEMM at these
        // sizes is compute-bound, not stride-bound.
        let matA = MPSMatrix(buffer: bufA,
                             descriptor: MPSMatrixDescriptor(rows: m, columns: k,
                                                             rowBytes: k * 2, dataType: .float16))
        let matB = MPSMatrix(buffer: bufB,
                             descriptor: MPSMatrixDescriptor(rows: k, columns: n,
                                                             rowBytes: n * 2, dataType: .float16))
        let matC = MPSMatrix(buffer: bufC,
                             descriptor: MPSMatrixDescriptor(rows: m, columns: n,
                                                             rowBytes: n * 2, dataType: .float16))

        let mul = MPSMatrixMultiplication(device: device,
                                          transposeLeft: false, transposeRight: false,
                                          resultRows: m, resultColumns: n, interiorColumns: k,
                                          alpha: 1.0, beta: 0.0)

        guard let cmd = queue.makeCommandBuffer() else { return nil }
        mul.encode(commandBuffer: cmd, leftMatrix: matA, rightMatrix: matB, resultMatrix: matC)
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed else { return nil }

        // Device timestamps, not wall clock: the host subtracts this from its
        // round trip to price the link separately from the kernel.
        let gpuNs = UInt64(max(0, (cmd.gpuEndTime - cmd.gpuStartTime) * 1e9))
        return Result(c: Data(bytes: bufC.contents(), count: m * n * 2), gpuNs: gpuNs)
    }
}
