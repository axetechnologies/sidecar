import Foundation
import os

/// The storage tier, measured honestly. The phone does not HOLD these bytes — it
/// SERVES them: clean file-backed pages are page cache, evictable, uncharged to the
/// jetsam footprint. The number that matters is real touch bandwidth off NAND, so
/// this bench writes a file once with F_NOCACHE (never cached on the way down),
/// maps it read-only, and times three truths:
///   coldSeqGBps    — sequential page touches, first contact (NAND stream speed)
///   coldRandUsecPP — random page touches, first contact (fault + NAND latency)
///   warmSeqGBps    — re-touch while resident (this is RAM speed, for contrast)
/// Results persist to UserDefaults so a mid-bench death still reports.
final class MmapBench: ObservableObject {
    static let shared = MmapBench()

    @Published var running = false
    @Published var phase = "idle"
    @Published var fileGB: Double = 0
    @Published var coldSeqGBps: Double = UserDefaults.standard.double(forKey: "mmapbench.coldSeqGBps")
    @Published var coldRandUsecPP: Double = UserDefaults.standard.double(forKey: "mmapbench.coldRandUsecPP")
    @Published var warmSeqGBps: Double = UserDefaults.standard.double(forKey: "mmapbench.warmSeqGBps")
    @Published var error: String?

    static let defaultSize: Int = 8 << 30      // 8 GB: larger than any plausible page-cache
    private let pageSize = 16 << 10            // keep for the file, so cold means cold
    private let chunk = 64 << 20               // write/read unit
    private let randTouches = 4096             // random-page sample size
    private let queue = DispatchQueue(label: "mmapbench", qos: .userInitiated)

    private var url: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("mmapbench.bin")
    }

    /// Run the full bench. Size is clamped to free disk minus a 4 GB safety margin.
    func run(size: Int = MmapBench.defaultSize) {
        guard !running else { return }
        running = true
        error = nil
        queue.async { [self] in
            defer { DispatchQueue.main.async { self.running = false; self.phase = "idle" } }
            do {
                let bytes = clampToDisk(size)
                DispatchQueue.main.async { self.fileGB = Double(bytes) / Double(1 << 30) }

                setPhase("writing \(bytes >> 30) GB (F_NOCACHE)")
                try writeFileUncached(bytes: bytes)

                setPhase("cold sequential")
                let seq = try mapAndTouchSequential(bytes: bytes)
                persist(seq, key: "mmapbench.coldSeqGBps") { self.coldSeqGBps = $0 }

                // A fresh mapping after a full unmap: the sequential pass warmed part of
                // the cache, so random touches are aimed at pages beyond what plausibly
                // stayed resident — the back half of the file, in shuffled order.
                setPhase("cold random pages")
                let rand = try mapAndTouchRandom(bytes: bytes)
                persist(rand, key: "mmapbench.coldRandUsecPP") { self.coldRandUsecPP = $0 }

                setPhase("warm re-touch")
                let warm = try mapAndTouchWarm(bytes: min(bytes, 1 << 30))
                persist(warm, key: "mmapbench.warmSeqGBps") { self.warmSeqGBps = $0 }

                try? FileManager.default.removeItem(at: url)
            } catch {
                try? FileManager.default.removeItem(at: self.url)
                DispatchQueue.main.async { self.error = "\(error)" }
            }
        }
    }

    // MARK: - File creation

    private func clampToDisk(_ wanted: Int) -> Int {
        let free = (try? url.deletingLastPathComponent()
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage).flatMap { Int($0) } ?? wanted
        let margin = 4 << 30
        return max(min(wanted, free - margin), 1 << 30)
    }

    /// Stream pseudo-random data to disk with F_NOCACHE: the write path must not
    /// leave the file in page cache, or "cold" reads would be a lie.
    private func writeFileUncached(bytes: Int) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let fd = open(url.path, O_WRONLY)
        guard fd >= 0 else { throw Err.open }
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)

        let buf = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: pageSize)
        defer { buf.deallocate() }
        Self.fillNoise(buf, chunk)

        var written = 0
        while written < bytes {
            let n = min(chunk, bytes - written)
            guard write(fd, buf, n) == n else { throw Err.write }
            written += n
        }
        fsync(fd)
    }

    // MARK: - Passes

    private func withMap<T>(bytes: Int, _ body: (UnsafeRawPointer) throws -> T) throws -> T {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw Err.open }
        defer { close(fd) }
        guard let p = mmap(nil, bytes, PROT_READ, MAP_FILE | MAP_SHARED, fd, 0),
              p != MAP_FAILED else { throw Err.mmap }
        defer { munmap(p, bytes) }
        return try body(UnsafeRawPointer(p))
    }

    /// One 8-byte load per page: counts faults + NAND, not memcpy. Returns GB/s of
    /// file traversed (readahead makes this the honest streaming figure).
    private func mapAndTouchSequential(bytes: Int) throws -> Double {
        try withMap(bytes: bytes) { base in
            var sink: UInt64 = 0
            let t0 = DispatchTime.now().uptimeNanoseconds
            var off = 0
            while off < bytes {
                sink &+= base.load(fromByteOffset: off, as: UInt64.self)
                off += pageSize
            }
            let dt = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9
            withExtendedLifetime(sink) {}
            return Double(bytes) / dt / Double(1 << 30)
        }
    }

    /// Shuffled single-page touches in the file's back half. Returns µs per page —
    /// the cost of asking NAND for a page it has not prefetched.
    private func mapAndTouchRandom(bytes: Int) throws -> Double {
        try withMap(bytes: bytes) { base in
            let half = bytes / 2
            let pages = half / pageSize
            var order = (0..<randTouches).map { _ in half + Int.random(in: 0..<pages) * pageSize }
            order.shuffle()
            var sink: UInt64 = 0
            let t0 = DispatchTime.now().uptimeNanoseconds
            for off in order {
                sink &+= base.load(fromByteOffset: off, as: UInt64.self)
            }
            let dt = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e3
            withExtendedLifetime(sink) {}
            return dt / Double(randTouches)
        }
    }

    /// Touch the first GB twice inside one mapping; time the second pass. This is
    /// the resident speed — the ceiling the cold numbers are honestly compared to.
    private func mapAndTouchWarm(bytes: Int) throws -> Double {
        try withMap(bytes: bytes) { base in
            var sink: UInt64 = 0
            for pass in 0..<2 {
                let t0 = DispatchTime.now().uptimeNanoseconds
                var off = 0
                while off < bytes {
                    sink &+= base.load(fromByteOffset: off, as: UInt64.self)
                    off += pageSize
                }
                if pass == 1 {
                    let dt = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9
                    withExtendedLifetime(sink) {}
                    return Double(bytes) / dt / Double(1 << 30)
                }
            }
            return 0
        }
    }

    // MARK: - Plumbing

    private func setPhase(_ s: String) {
        DispatchQueue.main.async { self.phase = s }
    }

    private func persist(_ value: Double, key: String, publish: @escaping (Double) -> Void) {
        UserDefaults.standard.set(value, forKey: key)
        UserDefaults.standard.synchronize()        // a mid-bench death still reports
        DispatchQueue.main.async { publish(value) }
    }

    private static func fillNoise(_ p: UnsafeMutableRawPointer, _ len: Int) {
        let words = p.bindMemory(to: UInt64.self, capacity: len / 8)
        var x: UInt64 = 0x243F6A8885A308D3
        for i in 0..<(len / 8) {
            x ^= x << 13; x ^= x >> 7; x ^= x << 17
            words[i] = x
        }
    }

    private enum Err: Error { case open, write, mmap }
}
