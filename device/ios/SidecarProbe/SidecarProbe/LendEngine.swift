import Foundation
import os

/// Allocates and wires real memory, in steps, so the phone genuinely holds it.
/// The record is persisted BEFORE each step: if iOS kills the app at the edge,
/// the high-water mark survives the death. That is the limit nobody has written down.
final class LendEngine: ObservableObject {
    static let shared = LendEngine()

    @Published var heldBytes: UInt64 = 0
    @Published var hunting = false
    @Published var record: UInt64 = UserDefaults.standard.object(forKey: "lend.record") as? UInt64 ?? 0

    static let step: Int = 256 << 20          // 256 MB
    private let floor: Int = 300 << 20        // stop hunting below this much headroom
    private var blocks: [UnsafeMutableRawPointer] = []
    private let queue = DispatchQueue(label: "lend", qos: .userInitiated)

    /// Lend one step. Returns the new total synchronously-ish via completion on main.
    func lend(completion: (() -> Void)? = nil) {
        queue.async { [self] in
            guard os_proc_available_memory() > Self.step + floor / 2 else {
                DispatchQueue.main.async { completion?() }
                return
            }
            let total = UInt64(blocks.count + 1) * UInt64(Self.step)
            persistRecord(total)                       // record first, then risk the step
            guard let p = malloc(Self.step) else {
                DispatchQueue.main.async { completion?() }
                return
            }
            memset(p, 0xA5, Self.step)                 // touch every page: really held
            blocks.append(p)
            DispatchQueue.main.async {
                self.heldBytes = total
                completion?()
            }
        }
    }

    func releaseAll() {
        queue.async { [self] in
            blocks.forEach { free($0) }
            blocks.removeAll()
            DispatchQueue.main.async { self.heldBytes = 0; self.hunting = false }
        }
    }

    /// Walk to the edge in steps until headroom runs out. iOS may jetsam the app
    /// at the limit; the persisted record is the result either way.
    func huntLimit() {
        guard !hunting else { return }
        hunting = true
        stepHunt()
    }

    func stopHunt() { hunting = false }

    private func stepHunt() {
        guard hunting else { return }
        if os_proc_available_memory() < floor {
            DispatchQueue.main.async { self.hunting = false }
            return
        }
        lend { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { self?.stepHunt() }
        }
    }

    private func persistRecord(_ candidate: UInt64) {
        if candidate > record {
            UserDefaults.standard.set(candidate, forKey: "lend.record")
            UserDefaults.standard.synchronize()        // survive an imminent jetsam
            DispatchQueue.main.async { self.record = candidate }
        }
    }
}
