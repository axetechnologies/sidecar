import Foundation
import Network
import CryptoKit
import CoreImage

// linkbench — measure and drive the real host<->phone link through SidecarProbe.
// Protocol: on accept the phone sends 17 bytes (1 flag byte, bit0 = locked, +
// 16-byte nonce). While locked, the first command must be 0x06 AUTH with
// HMAC-SHA256(secret, nonce); the phone acks 1 byte 0x01 or closes. Then, per
// command, 1 byte cmd + u32be length. 0x01 RTT echo, 0x02 UP sink (+u64be ns
// reply), 0x03 DOWN blast, 0x04 LEND mb (0 releases; +u64be held, u64be
// available reply), 0x05 HELLO name (+u32be len + name reply),
// 0x07 COMPUTE u32be M,K,N + fp16 A,B (+u64be gpu ns + fp16 C reply).
// Usage: linkbench [--mb 256] [--pings 200] [--streams 4]
//                  [--endpoint '[fe80::…%anri1]:7777'] [--wired]
//                  [--json out.json] [--lend <mb>|release] [--matmul <n>]
//        linkbench --pair [--qr ansi|text|png] [--png <path>]
//                             generate/rotate the secret and show its QR code.
//                             Default mode is ansi on a real terminal and text
//                             (Unicode half-blocks, survives pipes, logs and
//                             agent conversations) everywhere else; --png writes
//                             an image and prints its path, for any screen.
// --streams N stripes UP/DOWN across N parallel TCP connections and reports the
// aggregate; RTT, HELLO, LEND and MATMUL run on stream 0 only. --endpoint skips
// Bonjour — the way onto the USB NCM link (anri1), whose link-local address mDNS
// may not carry.

var mb = 256
var pings = 200
var jsonOut: String? = nil
var lend: Int? = nil        // nil: bench; n: lend n MB; 0: release all
var matmulN: Int? = nil     // --matmul n: ship an n×n×n fp16 GEMM to the phone GPU
var storeMB: Int? = nil     // --store mb: write Mac data into the lent RAM, read it back, verify
var wired = false           // --wired: refuse everything but the USB (NCM) interface
var pairMode = false        // --pair: mint a secret, print the QR, exit
var qrMode: String? = nil   // --qr ansi|text|png; default: ansi on a tty, else text
var pngPath: String? = nil  // --png <path>: write the QR image there
var streams = 1             // parallel TCP connections for UP/DOWN
var literal: String? = nil  // --endpoint host:port, v6 as [addr%iface]:port
var args = Array(CommandLine.arguments.dropFirst())
while let a = args.first {
    args.removeFirst()
    switch a {
    case "--mb": mb = Int(args.removeFirst()) ?? 256
    case "--pings": pings = Int(args.removeFirst()) ?? 200
    case "--json": jsonOut = args.removeFirst()
    case "--lend":
        let v = args.removeFirst()
        lend = v == "release" ? 0 : Int(v) ?? 0
    case "--matmul": matmulN = Int(args.removeFirst()) ?? 0
    case "--store": storeMB = Int(args.removeFirst()) ?? 0
    case "--wired": wired = true
    case "--pair", "pair": pairMode = true
    case "--qr": qrMode = args.removeFirst()
    case "--png": pngPath = args.removeFirst()
    case "--streams": streams = max(1, Int(args.removeFirst()) ?? 1)
    case "--endpoint": literal = args.removeFirst()
    default: FileHandle.standardError.write(Data("unknown arg \(a)\n".utf8)); exit(2)
    }
}

func fail(_ m: String) -> Never { FileHandle.standardError.write(Data("linkbench: \(m)\n".utf8)); exit(1) }

// MARK: pairing — the secret lives in ~/.sidecar/link.key (0600), ssh-style.

let keyDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".sidecar")
let keyFile = keyDir.appendingPathComponent("link.key")

func loadLinkKey() -> SymmetricKey? {
    guard let line = try? String(contentsOf: keyFile, encoding: .utf8),
          let raw = Data(base64Encoded: line.trimmingCharacters(in: .whitespacesAndNewlines)),
          raw.count == 32
    else { return nil }
    return SymmetricKey(data: raw)
}

func base64URL(_ d: Data) -> String {
    d.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

/// The QR as a module matrix (true = dark), via CoreImage.
func qrMatrix(_ payload: String) -> (w: Int, h: Int, dark: [Bool]) {
    let filter = CIFilter(name: "CIQRCodeGenerator")!
    filter.setValue(payload.data(using: .utf8)!, forKey: "inputMessage")
    filter.setValue("M", forKey: "inputCorrectionLevel")
    guard let img = filter.outputImage else { fail("QR generation failed") }
    let w = Int(img.extent.width), h = Int(img.extent.height)
    let ci = CIContext(options: [.useSoftwareRenderer: true])
    guard let cg = ci.createCGImage(img, from: img.extent) else { fail("QR render failed") }
    var px = [UInt8](repeating: 0, count: w * h)
    guard let gray = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8,
                               bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                               bitmapInfo: CGImageAlphaInfo.none.rawValue)
    else { fail("QR raster failed") }
    gray.interpolationQuality = .none
    gray.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    return (w, h, px.map { $0 < 128 })
}

// Render the QR straight into a real terminal: 2 cells per module, dark-on-light
// with an explicit quiet zone, so it scans regardless of the terminal theme.
func printQRAnsi(_ payload: String) {
    let (w, h, dark) = qrMatrix(payload)
    let quiet = 2
    let lightC = "\u{1B}[47m  ", darkC = "\u{1B}[40m  ", reset = "\u{1B}[0m"
    let blank = String(repeating: lightC, count: w + 2 * quiet) + reset
    for _ in 0..<quiet { print(blank) }
    for y in 0..<h {
        var line = String(repeating: lightC, count: quiet)
        for x in 0..<w { line += dark[y * w + x] ? darkC : lightC }
        print(line + String(repeating: lightC, count: quiet) + reset)
    }
    for _ in 0..<quiet { print(blank) }
}

// Plain-text rendering: Unicode half-blocks, two QR rows per text line, no escape
// codes — survives pipes, logs, CI output and agent conversations. Light modules
// are drawn filled (bright on a dark surface); phone cameras read inverted codes.
func printQRText(_ payload: String) {
    let (w, h, dark) = qrMatrix(payload)
    let quiet = 2
    let W = w + 2 * quiet
    func isDark(_ x: Int, _ y: Int) -> Bool {
        let qx = x - quiet, qy = y - quiet
        guard qx >= 0, qx < w, qy >= 0, qy < h else { return false }  // quiet zone is light
        return dark[qy * w + qx]
    }
    var y = -2  // one extra light half-row of margin top and bottom
    while y < h + 2 * quiet {
        var line = ""
        for x in 0..<W {
            let top = !isDark(x, y), bottom = !isDark(x, y + 1)   // light = filled
            switch (top, bottom) {
            case (true, true): line += "█"
            case (true, false): line += "▀"
            case (false, true): line += "▄"
            case (false, false): line += " "
            }
        }
        print(line)
        y += 2
    }
}

/// Write the QR as a PNG (16 px per module) — for any screen, no terminal needed.
func writeQRPng(_ payload: String, to path: String) {
    let filter = CIFilter(name: "CIQRCodeGenerator")!
    filter.setValue(payload.data(using: .utf8)!, forKey: "inputMessage")
    filter.setValue("M", forKey: "inputCorrectionLevel")
    guard let img = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 16, y: 16))
    else { fail("QR generation failed") }
    do {
        try CIContext().writePNGRepresentation(of: img, to: URL(fileURLWithPath: path),
                                               format: .RGBA8,
                                               colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
    } catch { fail("could not write \(path): \(error)") }
}

if pairMode {
    let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    try? FileManager.default.createDirectory(at: keyDir, withIntermediateDirectories: true,
                                             attributes: [.posixPermissions: 0o700])
    do {
        try secret.base64EncodedString().write(to: keyFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyFile.path)
    } catch { fail("could not write \(keyFile.path): \(error)") }
    let name = Host.current().localizedName ?? "computer"
    let payload = "sidecar1:\(base64URL(secret)):\(name)"
    print("new link key -> \(keyFile.path)")
    let mode = qrMode ?? (isatty(1) == 1 ? "ansi" : "text")
    if let png = pngPath ?? (mode == "png" ? FileManager.default.temporaryDirectory
            .appendingPathComponent("sidecar-pair.png").path : nil) {
        writeQRPng(payload, to: png)
        print("QR image -> \(png)")
    }
    if mode == "ansi" || mode == "text" {
        print("on the phone: Sidecar Probe -> Scan to pair, point at this code as \"\(name)\":\n")
        mode == "ansi" ? printQRAnsi(payload) : printQRText(payload)
    }
    print("\nanyone who sees this code can command the phone; run --pair again to rotate.")
    exit(0)
}

// 1. Pick the endpoint: --endpoint literal, else browse Bonjour.
var endpoint: NWEndpoint?
if let lit = literal {
    // [v6addr%iface]:port or host:port
    var host = lit, port = "7777"
    if lit.hasPrefix("["), let close = lit.firstIndex(of: "]") {
        host = String(lit[lit.index(after: lit.startIndex)..<close])
        let rest = lit[lit.index(after: close)...]
        if rest.hasPrefix(":") { port = String(rest.dropFirst()) }
    } else if let colon = lit.lastIndex(of: ":"), !lit[lit.index(after: colon)...].contains(":") {
        host = String(lit[..<colon]); port = String(lit[lit.index(after: colon)...])
    }
    guard let p = NWEndpoint.Port(port) else { fail("bad port in --endpoint") }
    endpoint = .hostPort(host: NWEndpoint.Host(host), port: p)
    print("endpoint \(host):\(port)")
} else {
    print("browsing for _sidecarprobe._tcp …")
    let browser = NWBrowser(for: .bonjour(type: "_sidecarprobe._tcp", domain: nil), using: .tcp)
    let found = DispatchSemaphore(value: 0)
    browser.browseResultsChangedHandler = { results, _ in
        if let r = results.first { endpoint = r.endpoint; found.signal() }
    }
    browser.start(queue: .global())
    if found.wait(timeout: .now() + 15) == .timedOut { fail("probe not found in 15s — is the app open on the phone?") }
    browser.cancel()
    print("found \(endpoint!)")
}
guard let ep = endpoint else { fail("no endpoint") }

// 2. Connection parameters. With --wired, require the USB (NCM) interface, which
// Network frames as wired ethernet; the connect fails rather than falling back to
// wifi. Never let multipath wander onto another interface mid-bench.
func makeParams() -> NWParameters {
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true                    // RTT frames are 21 bytes; Nagle would sit on them
    tcp.connectionTimeout = 10
    let params = NWParameters(tls: nil, tcp: tcp)
    params.multipathServiceType = .disabled
    if wired { params.requiredInterfaceType = .wiredEthernet }
    return params
}

/// One benched TCP connection with blocking send/recv, on its own queue so
/// streams never serialize behind each other's callbacks.
final class BenchStream {
    let conn: NWConnection
    let id: Int
    init(id: Int, to ep: NWEndpoint) {
        self.id = id
        conn = NWConnection(to: ep, using: makeParams())
    }
    func start() {
        let ready = DispatchSemaphore(value: 0)
        conn.stateUpdateHandler = { st in
            if case .ready = st { ready.signal() }
            if case .failed(let e) = st { fail("stream \(self.id) connect failed: \(e)") }
        }
        conn.start(queue: DispatchQueue(label: "linkbench.stream.\(id)"))
        if ready.wait(timeout: .now() + 10) == .timedOut { fail("stream \(id) connect timeout") }
        authenticate()
    }
    /// Greeting + AUTH, once per connection. The phone opens with [flags][nonce x16];
    /// while locked we prove possession of the paired secret with one HMAC over its
    /// nonce. Zero cost per command after admission.
    private func authenticate() {
        let greeting = recv(exactly: 17, orFail: "no greeting — phone app predates pairing; update SidecarProbe")
        guard greeting[greeting.startIndex] & 1 == 1 else { return }
        guard let key = loadLinkKey() else {
            fail("the phone is paired and this computer has no key — run `linkbench --pair` and scan the code on the phone")
        }
        let mac = HMAC<SHA256>.authenticationCode(for: greeting.dropFirst(), using: key)
        send(header(0x06, 32) + Data(mac))
        let stale = "the phone no longer trusts this computer's key — run `linkbench --pair` and scan again"
        let ack = recv(exactly: 1, orFail: stale)
        guard ack[ack.startIndex] == 0x01 else { fail(stale) }
        if id == 0 { print("verified by the phone") }
    }
    func send(_ d: Data) {
        let done = DispatchSemaphore(value: 0)
        conn.send(content: d, completion: .contentProcessed { e in
            if let e { fail("stream \(self.id) send: \(e)") }
            done.signal()
        })
        done.wait()
    }
    func recv(exactly n: Int, orFail why: String = "eof") -> Data {
        var out = Data()
        out.reserveCapacity(n)
        while out.count < n {
            let done = DispatchSemaphore(value: 0)
            conn.receive(minimumIncompleteLength: 1, maximumLength: n - out.count) { d, _, eof, e in
                if let e { fail("stream \(self.id) recv: \(e)") }
                if let d { out.append(d) }
                if eof == true && out.count < n { fail(why) }
                done.signal()
            }
            done.wait()
        }
        return out
    }
    /// Sink `n` bytes without keeping them — DOWN at 10 Gb/s must not grow a Data.
    func sink(exactly n: Int) {
        var left = n
        while left > 0 {
            let done = DispatchSemaphore(value: 0)
            conn.receive(minimumIncompleteLength: 1, maximumLength: min(left, 4 << 20)) { d, _, eof, e in
                if let e { fail("stream \(self.id) recv: \(e)") }
                if let d { left -= d.count }
                if eof == true && left > 0 { fail("stream \(self.id) eof") }
                done.signal()
            }
            done.wait()
        }
    }
}

func header(_ cmd: UInt8, _ len: Int) -> Data {
    var h = Data([cmd])
    var be = UInt32(len).bigEndian
    h.append(Data(bytes: &be, count: 4))
    return h
}

// 3. Connect all streams; stream 0 carries HELLO, RTT, LEND and MATMUL.
let pool = (0..<streams).map { BenchStream(id: $0, to: ep) }
for s in pool { s.start() }
let s0 = pool[0]
if let path = s0.conn.currentPath, let iface = path.availableInterfaces.first {
    print("connected over interface \(iface.name) (\(iface.type)), \(streams) stream(s)")
}

// 3.5 HELLO: exchange names — the phone shows who it is lending to.
let hostName = (Host.current().localizedName ?? "computer").data(using: .utf8)!
s0.send(header(0x05, hostName.count) + hostName)
let nameLen = s0.recv(exactly: 4).reduce(0) { ($0 << 8) | Int($1) }
let phoneName = String(data: s0.recv(exactly: nameLen), encoding: .utf8) ?? "phone"
print("paired with \(phoneName)")

// 3.6 LEND mode: command the phone to hold (or release) memory, then exit.
if let lendMB = lend {
    s0.send(header(0x04, lendMB))
    let held = s0.recv(exactly: 8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    let avail = s0.recv(exactly: 8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    print(String(format: "LEND held %.2f GB, %.2f GB still free on the phone",
                 Double(held) / 1_073_741_824, Double(avail) / 1_073_741_824))
    pool.forEach { $0.conn.cancel() }
    exit(0)
}

// 3.65 STORE mode: the proof the lent memory is USED. The Mac generates its own
// data, writes it into the phone's held tier, reads every byte back, and compares
// SHA-256 digests. A matching digest is not a claim — it is arithmetic.
if let smb = storeMB {
    guard smb > 0 else { fail("--store wants MB > 0") }
    // Make sure the phone holds enough: top up the held tier to cover the write.
    s0.send(header(0x04, smb))
    let held = s0.recv(exactly: 8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    _ = s0.recv(exactly: 8)
    let need = UInt64(smb) << 20
    guard held >= need else {
        fail(String(format: "phone holds %.2f GB, need %.2f — hunt or lend first", Double(held) / 1_073_741_824, Double(need) / 1_073_741_824))
    }
    print(String(format: "phone holds %.2f GB — writing %d MB of this Mac's data into it", Double(held) / 1_073_741_824, smb))

    func u64be(_ v: UInt64) -> Data { var b = v.bigEndian; return Data(bytes: &b, count: 8) }
    let chunkBytes = 4 << 20
    var writeHash = SHA256()
    var rng = SystemRandomNumberGenerator()

    let t0 = DispatchTime.now()
    var off: UInt64 = 0
    while off < need {
        let n = Int(min(UInt64(chunkBytes), need - off))
        var chunk = Data(count: n)
        chunk.withUnsafeMutableBytes { (p: UnsafeMutableRawBufferPointer) in
            let words = p.bindMemory(to: UInt64.self)
            for i in 0..<words.count { words[i] = rng.next() }
        }
        writeHash.update(data: chunk)
        s0.send(header(0x08, 8 + n) + u64be(off) + chunk)
        let wrote = s0.recv(exactly: 8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard wrote == UInt64(n) else { fail("phone refused the write at offset \(off)") }
        off += UInt64(n)
    }
    let writeS = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e9
    let sentDigest = writeHash.finalize().map { String(format: "%02x", $0) }.joined()

    var readHash = SHA256()
    let t1 = DispatchTime.now()
    off = 0
    while off < need {
        let n = Int(min(UInt64(chunkBytes), need - off))
        s0.send(header(0x09, 12) + u64be(off) + {
            var be = UInt32(n).bigEndian; return Data(bytes: &be, count: 4)
        }())
        let served = s0.recv(exactly: 8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard served == UInt64(n) else { fail("phone could not serve offset \(off)") }
        readHash.update(data: s0.recv(exactly: n))
        off += UInt64(n)
    }
    let readS = Double(DispatchTime.now().uptimeNanoseconds - t1.uptimeNanoseconds) / 1e9
    let gotDigest = readHash.finalize().map { String(format: "%02x", $0) }.joined()

    print(String(format: "wrote %d MB in %.2f s (%.2f Gb/s), read back in %.2f s (%.2f Gb/s)",
                 smb, writeS, Double(need) * 8 / writeS / 1e9, readS, Double(need) * 8 / readS / 1e9))
    print("sha256 sent  \(sentDigest)")
    print("sha256 got   \(gotDigest)")
    if sentDigest == gotDigest {
        print("PROOF: every byte this Mac stored in the phone's lent RAM came back identical.")
    } else {
        print("MISMATCH — the lent memory did not hold the data. Not proven.")
    }
    if let out = jsonOut {
        let row: [String: Any] = [
            "ts": ISO8601DateFormatter().string(from: Date()),
            "store_mb": smb, "write_s": writeS, "read_s": readS,
            "write_gbps": Double(need) * 8 / writeS / 1e9,
            "read_gbps": Double(need) * 8 / readS / 1e9,
            "verified": sentDigest == gotDigest,
            "sha256": sentDigest,
        ]
        let d = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
        try d.write(to: URL(fileURLWithPath: out))
        print("row -> \(out)")
    }
    pool.forEach { $0.conn.cancel() }
    exit(sentDigest == gotDigest ? 0 : 1)
}

// 3.7 MATMUL mode: ship an n×n×n fp16 GEMM, time the round trip against the
// phone's own GPU clock, spot-check the answer, then exit. This measures the
// three constants the compute-lending economics run on: phone GEMM FLOPS,
// framed goodput, and per-command overhead — on the same wire, in one trip.
if let n = matmulN {
    guard n > 0, n <= 8192 else { fail("--matmul wants 1...8192") }
    let count = n * n
    var a = [Float16](repeating: 0, count: count)
    var b = [Float16](repeating: 0, count: count)
    for i in 0..<count { a[i] = Float16.random(in: -1...1); b[i] = Float16.random(in: -1...1) }

    // Control fields big-endian per the protocol; matrix payloads are raw
    // little-endian fp16 — both ends are little-endian ARM, no swap.
    var body = Data(capacity: 12 + 4 * count)
    for dim in [n, n, n] { var be = UInt32(dim).bigEndian; body.append(Data(bytes: &be, count: 4)) }
    a.withUnsafeBytes { body.append(contentsOf: $0) }
    b.withUnsafeBytes { body.append(contentsOf: $0) }

    let t0 = DispatchTime.now()
    s0.send(header(0x07, body.count))
    var off = 0
    while off < body.count {                       // 4 MB chunks, same as UP
        let end = min(off + (4 << 20), body.count)
        s0.send(body.subdata(in: off..<end))
        off = end
    }
    let gpuNs = s0.recv(exactly: 8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    let cData = s0.recv(exactly: count * 2)
    let wallS = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e9

    let flops = 2.0 * Double(n) * Double(n) * Double(n)
    let gpuS = Double(gpuNs) / 1e9
    let moved = Double(body.count + 8 + cData.count)
    let linkS = wallS - gpuS                       // transfer + framing + queueing
    print(String(format: "MATMUL %d³  wall %.3f s  phone GPU %.4f s (%.0f GFLOPS)",
                 n, wallS, gpuS, flops / gpuS / 1e9))
    print(String(format: "       moved %.1f MB, link-attributed %.3f s = %.2f Gb/s effective",
                 moved / 1e6, linkS, moved * 8 / linkS / 1e9))

    // Spot check 8 entries against an fp32 CPU reference. fp16 accumulation
    // makes exact equality the wrong test; report the worst absolute error.
    let c = cData.withUnsafeBytes { Array($0.bindMemory(to: Float16.self)) }
    var worst = 0.0
    for _ in 0..<8 {
        let i = Int.random(in: 0..<n), j = Int.random(in: 0..<n)
        var ref: Float = 0
        for t in 0..<n { ref += Float(a[i * n + t]) * Float(b[t * n + j]) }
        worst = max(worst, Double(abs(Float(c[i * n + j]) - ref)))
    }
    print(String(format: "       spot check worst |err| %.4f over 8 entries%@",
                 worst, worst > 1.0 ? "  ** SUSPECT **" : ""))

    if let out = jsonOut {
        let row: [String: Any] = [
            "ts": ISO8601DateFormatter().string(from: Date()),
            "matmul_n": n, "wall_s": wallS, "gpu_s": gpuS,
            "gflops": flops / gpuS / 1e9, "moved_bytes": Int(moved),
            "link_s": linkS, "spot_worst_abs_err": worst,
        ]
        let d = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
        try d.write(to: URL(fileURLWithPath: out))
        print("row -> \(out)")
    }
    pool.forEach { $0.conn.cancel() }
    exit(0)
}

// 4. RTT: cmd 0x01, 16-byte echo, stream 0 only.
var rtts: [Double] = []
let payload = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
for _ in 0..<pings {
    let t0 = DispatchTime.now()
    s0.send(header(0x01, 16) + payload)
    _ = s0.recv(exactly: 16)
    rtts.append(Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6)
}
rtts.sort()
let p50 = rtts[rtts.count / 2], p95 = rtts[Int(Double(rtts.count) * 0.95)]
print(String(format: "RTT  p50 %.3f ms  p95 %.3f ms  (n=%d)", p50, p95, pings))

// Stripe: stream 0 takes the remainder so shares sum exactly to the total.
let totalBytes = mb << 20
let base = totalBytes / streams
func share(_ i: Int) -> Int { i == 0 ? base + totalBytes % streams : base }

/// Run one closure per stream in parallel, return wall seconds for all to finish.
func parallel(_ body: @escaping (BenchStream) -> Void) -> Double {
    let t0 = DispatchTime.now()
    if streams == 1 {
        body(pool[0])
    } else {
        let group = DispatchGroup()
        for s in pool {
            group.enter()
            Thread.detachNewThread { body(s); group.leave() }
        }
        group.wait()
    }
    return Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e9
}

// 5. UP: Mac -> phone, striped.
let chunk = Data(count: 4 << 20)
var phoneNsMax: UInt64 = 0
let phoneNsLock = NSLock()
let upS = parallel { s in
    let bytes = share(s.id)
    s.send(header(0x02, bytes))
    var left = bytes
    while left > 0 { let n = min(left, chunk.count); s.send(chunk.prefix(n)); left -= n }
    let ns = s.recv(exactly: 8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    phoneNsLock.lock(); phoneNsMax = max(phoneNsMax, ns); phoneNsLock.unlock()
}
let upGbps = Double(totalBytes) * 8 / upS / 1e9
print(String(format: "UP   %d MB x%d streams in %.2f s = %.2f Gb/s (phone-side max %.2f s)",
             mb, streams, upS, upGbps, Double(phoneNsMax) / 1e9))

// 6. DOWN: phone -> Mac, striped.
let downS = parallel { s in
    let bytes = share(s.id)
    s.send(header(0x03, bytes))
    s.sink(exactly: bytes)
}
let downGbps = Double(totalBytes) * 8 / downS / 1e9
print(String(format: "DOWN %d MB x%d streams in %.2f s = %.2f Gb/s", mb, streams, downS, downGbps))

// 7. Row.
if let out = jsonOut {
    let row: [String: Any] = [
        "ts": ISO8601DateFormatter().string(from: Date()),
        "mb": mb, "pings": pings, "streams": streams,
        "endpoint": literal ?? "bonjour",
        "rtt_p50_ms": p50, "rtt_p95_ms": p95,
        "up_gbps": upGbps, "down_gbps": downGbps,
        "up_s": upS, "down_s": downS,
    ]
    let d = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
    try d.write(to: URL(fileURLWithPath: out))
    print("row -> \(out)")
}
pool.forEach { $0.conn.cancel() }
