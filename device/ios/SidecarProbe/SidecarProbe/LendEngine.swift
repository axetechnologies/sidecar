import Foundation
import Metal
import os

/// Tiered lender. Two vaults on screen, three honesty labels:
///   held   — malloc + nonvolatile Metal: real RAM, counted against the jetsam budget.
///   loaned — purgeable-volatile Metal: resident pages the kernel may take back any
///            instant; excluded from the metered footprint, so they ride ABOVE the
///            jetsam line. Never summed into "held".
/// Every record is persisted BEFORE the step that risks the kill, so the high-water
/// mark survives jetsam. The fill is incompressible noise: the compressor must not
/// be able to shrink what we claim to hold.
final class LendEngine: ObservableObject {
    static let shared = LendEngine()

    @Published var mallocHeldBytes: UInt64 = 0
    @Published var metalHeldBytes: UInt64 = 0
    @Published var loanedBytes: UInt64 = 0
    @Published var reclaimedByOS: UInt64 = 0
    @Published var hunting = false
    @Published var pressure: String = "normal"

    @Published var record: UInt64 = UserDefaults.standard.object(forKey: "lend.record") as? UInt64 ?? 0
    @Published var loanedRecord: UInt64 = UserDefaults.standard.object(forKey: "lend2.record.loaned") as? UInt64 ?? 0

    /// What the phone genuinely holds against its budget.
    var heldBytes: UInt64 { mallocHeldBytes + metalHeldBytes }

    static let step: Int = 256 << 20
    private let floor: Int = 300 << 20
    private let relendHeadroom: Int = (300 << 20) + 2 * (256 << 20)
    private let maxLoans = 24                  // overshoot cap: 6 GB of volatile loans

    private var mallocBlocks: [UnsafeMutableRawPointer] = []
    private var heldBuffers: [MTLBuffer] = []
    private var loanedBuffers: [MTLBuffer] = []
    private let device = MTLCreateSystemDefaultDevice()
    private let queue = DispatchQueue(label: "lend", qos: .userInitiated)
    private var pressureSource: DispatchSourceMemoryPressure?
    private var calmHeartbeats = 0
    private var loanFailures = 0

    init() { startPressureSource() }

    // MARK: lending

    func lend(completion: (() -> Void)? = nil) {
        queue.async { [self] in
            guard os_proc_available_memory() > Self.step + floor / 2 else {
                DispatchQueue.main.async { completion?() }
                return
            }
            lendMallocStep()
            DispatchQueue.main.async { completion?() }
        }
    }

    private func lendMallocStep() {
        let total = UInt64(mallocBlocks.count + 1) * UInt64(Self.step) + metalHeldBytes
        persist(total, key: "lend.record") { self.record = $0 }
        guard let p = malloc(Self.step) else { return }
        Self.fillIncompressible(p, Self.step)
        mallocBlocks.append(p)
        publishTotals()
    }

    func releaseAll() {
        queue.async { [self] in
            mallocBlocks.forEach { free($0) }
            mallocBlocks.removeAll()
            heldBuffers.removeAll()
            loanedBuffers.removeAll()
            loanFailures = 0
            DispatchQueue.main.async { self.hunting = false }
            publishTotals()
        }
    }

    // MARK: the hunt — malloc to the edge, then overshoot with volatile loans

    func huntLimit() {
        guard !hunting else { return }
        hunting = true
        loanFailures = 0
        stepHunt()
    }

    func stopHunt() { hunting = false }

    private func stepHunt() {
        guard hunting else { return }
        if os_proc_available_memory() < floor {
            overshootOneStep()
            return
        }
        lend { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { self?.stepHunt() }
        }
    }

    /// The conversion cycle that makes overshoot possible at the edge:
    /// free one malloc step -> allocate a Metal buffer in the freed headroom ->
    /// fill -> flip volatile (leaves the metered footprint) -> re-malloc the step.
    /// Net per cycle: held unchanged, loaned +256 MB of resident pages above the line.
    private func overshootOneStep() {
        queue.async { [self] in
            guard hunting, loanedBuffers.count < maxLoans, loanFailures < 3,
                  let dev = device, let block = mallocBlocks.popLast() else {
                DispatchQueue.main.async { self.hunting = false }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.holdTheEdge() }
                return
            }
            free(block)
            publishTotals()
            guard let buf = dev.makeBuffer(length: Self.step, options: .storageModeShared) else {
                loanFailures += 1
                lendMallocStep()   // put the step back; try again next pass
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.overshootOneStep() }
                return
            }
            Self.fillIncompressible(buf.contents(), Self.step)
            buf.setPurgeableState(.volatile)
            loanedBuffers.append(buf)
            persist(UInt64(loanedBuffers.count) * UInt64(Self.step), key: "lend2.record.loaned") { self.loanedRecord = $0 }
            lendMallocStep()       // reclaim the counted step: held returns to the edge
            publishTotals()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.overshootOneStep() }
        }
    }

    /// Sit AT the edge: re-lend only after sustained headroom, never on noise.
    private func holdTheEdge() {
        let avail = os_proc_available_memory()
        if avail > relendHeadroom {
            calmHeartbeats += 1
            if calmHeartbeats >= 3 { calmHeartbeats = 0; lend() }
        } else {
            calmHeartbeats = 0
        }
        if heldBytes > 0 || loanedBytes > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.holdTheEdge() }
        }
    }

    /// Audit the loans: .empty on recall means the OS took the pages. Count honestly.
    func recallLoans() {
        queue.async { [self] in
            var taken: UInt64 = 0
            for buf in loanedBuffers {
                if buf.setPurgeableState(.nonVolatile) == .empty {
                    taken += UInt64(Self.step)
                    Self.fillIncompressible(buf.contents(), Self.step)
                }
                buf.setPurgeableState(.volatile)
            }
            DispatchQueue.main.async { self.reclaimedByOS += taken }
        }
    }

    // MARK: the pressure dance — shed before being shot

    private func startPressureSource() {
        let src = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: queue)
        src.setEventHandler { [weak self] in
            guard let self else { return }
            if src.data.contains(.critical) {
                DispatchQueue.main.async { self.pressure = "critical" }
                while os_proc_available_memory() < 2 * self.floor, let p = self.mallocBlocks.popLast() { free(p) }
                for buf in self.heldBuffers { buf.setPurgeableState(.volatile) }
                self.loanedBuffers.append(contentsOf: self.heldBuffers)
                self.heldBuffers.removeAll()
            } else if src.data.contains(.warning) {
                DispatchQueue.main.async { self.pressure = "warning" }
                if let p = self.mallocBlocks.popLast() { free(p) }
            }
            self.publishTotals()
        }
        src.activate()
        pressureSource = src
    }

    // MARK: the vault in use — the paired computer's data lives in the held tier

    /// Copy host data into held malloc memory at a byte offset. Returns bytes
    /// written (0 when out of range). Held tier only: loans are reclaimable and
    /// must never hold the only copy of anything.
    func write(at offset: UInt64, _ data: Data) -> Int {
        queue.sync {
            let capacity = UInt64(mallocBlocks.count) * UInt64(Self.step)
            guard offset + UInt64(data.count) <= capacity else { return 0 }
            var written = 0
            data.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                var pos = offset
                while written < data.count {
                    let block = Int(pos) / Self.step
                    let inBlock = Int(pos) % Self.step
                    let n = min(data.count - written, Self.step - inBlock)
                    memcpy(mallocBlocks[block] + inBlock, src.baseAddress! + written, n)
                    written += n
                    pos += UInt64(n)
                }
            }
            return written
        }
    }

    /// Read back what the host stored. nil when out of range.
    func read(at offset: UInt64, count: Int) -> Data? {
        queue.sync {
            let capacity = UInt64(mallocBlocks.count) * UInt64(Self.step)
            guard count > 0, offset + UInt64(count) <= capacity else { return nil }
            var out = Data(capacity: count)
            var pos = offset
            var left = count
            while left > 0 {
                let block = Int(pos) / Self.step
                let inBlock = Int(pos) % Self.step
                let n = min(left, Self.step - inBlock)
                out.append(Data(bytes: mallocBlocks[block] + inBlock, count: n))
                left -= n
                pos += UInt64(n)
            }
            return out
        }
    }

    // MARK: plumbing

    private func publishTotals() {
        let m = UInt64(mallocBlocks.count) * UInt64(Self.step)
        let h = UInt64(heldBuffers.count) * UInt64(Self.step)
        let l = UInt64(loanedBuffers.count) * UInt64(Self.step)
        DispatchQueue.main.async {
            self.mallocHeldBytes = m
            self.metalHeldBytes = h
            self.loanedBytes = l
            if self.pressure != "normal" && os_proc_available_memory() > self.relendHeadroom {
                self.pressure = "normal"
            }
        }
    }

    private func persist(_ candidate: UInt64, key: String, publish: @escaping (UInt64) -> Void) {
        let current = UserDefaults.standard.object(forKey: key) as? UInt64 ?? 0
        if candidate > current {
            UserDefaults.standard.set(candidate, forKey: key)
            UserDefaults.standard.synchronize()
            DispatchQueue.main.async { publish(candidate) }
        }
    }

    /// xorshift fill: incompressible, so compressed-memory accounting cannot
    /// quietly shrink what we claim to hold.
    private static func fillIncompressible(_ p: UnsafeMutableRawPointer, _ len: Int) {
        let words = p.bindMemory(to: UInt64.self, capacity: len / 8)
        var x: UInt64 = 0x9E3779B97F4A7C15 &+ UInt64(UInt(bitPattern: Int(bitPattern: p)))
        for i in 0..<(len / 8) {
            x ^= x << 13; x ^= x >> 7; x ^= x << 17
            words[i] = x
        }
    }
}
