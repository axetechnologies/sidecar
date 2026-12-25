import Foundation
import Network

// linkbench — measure the real host<->phone link through SidecarProbe.
// Protocol: 1 byte cmd + u32be length. 0x01 RTT echo, 0x02 UP sink (+u64be ns reply),
// 0x03 DOWN blast, 0x04 LEND mb (0 releases; +u64be held, u64be available reply),
// 0x05 HELLO name (+u32be len + name reply).
// Usage: linkbench [--mb 256] [--pings 200] [--json out.json] [--lend <mb>|release]

var mb = 256
var pings = 200
var jsonOut: String? = nil
var lend: Int? = nil        // nil: bench; n: lend n MB; 0: release all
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
    default: FileHandle.standardError.write(Data("unknown arg \(a)\n".utf8)); exit(2)
    }
}

func fail(_ m: String) -> Never { FileHandle.standardError.write(Data("linkbench: \(m)\n".utf8)); exit(1) }

// 1. Find the probe over Bonjour.
print("browsing for _sidecarprobe._tcp …")
let browser = NWBrowser(for: .bonjour(type: "_sidecarprobe._tcp", domain: nil), using: .tcp)
let found = DispatchSemaphore(value: 0)
var endpoint: NWEndpoint?
browser.browseResultsChangedHandler = { results, _ in
    if let r = results.first { endpoint = r.endpoint; found.signal() }
}
browser.start(queue: .global())
if found.wait(timeout: .now() + 15) == .timedOut { fail("probe not found in 15s — is the app open on the phone?") }
browser.cancel()
guard let ep = endpoint else { fail("no endpoint") }
print("found \(ep)")

// 2. Connect.
let conn = NWConnection(to: ep, using: .tcp)
let ready = DispatchSemaphore(value: 0)
conn.stateUpdateHandler = { st in
    if case .ready = st { ready.signal() }
    if case .failed(let e) = st { fail("connect failed: \(e)") }
}
conn.start(queue: .global())
if ready.wait(timeout: .now() + 10) == .timedOut { fail("connect timeout") }
if let path = conn.currentPath, let iface = path.availableInterfaces.first {
    print("connected over interface \(iface.name) (\(iface.type))")
}

func send(_ d: Data) {
    let done = DispatchSemaphore(value: 0)
    conn.send(content: d, completion: .contentProcessed { e in
        if let e { fail("send: \(e)") }
        done.signal()
    })
    done.wait()
}
func recv(exactly n: Int) -> Data {
    var out = Data()
    while out.count < n {
        let done = DispatchSemaphore(value: 0)
        conn.receive(minimumIncompleteLength: 1, maximumLength: n - out.count) { d, _, eof, e in
            if let e { fail("recv: \(e)") }
            if let d { out.append(d) }
            if eof == true && out.count < n { fail("eof") }
            done.signal()
        }
        done.wait()
    }
    return out
}
func header(_ cmd: UInt8, _ len: Int) -> Data {
    var h = Data([cmd])
    var be = UInt32(len).bigEndian
    h.append(Data(bytes: &be, count: 4))
    return h
}

// 2.5 HELLO: pair by name — the phone shows who it is lending to.
let hostName = (Host.current().localizedName ?? "computer").data(using: .utf8)!
send(header(0x05, hostName.count) + hostName)
let nameLen = recv(exactly: 4).reduce(0) { ($0 << 8) | Int($1) }
let phoneName = String(data: recv(exactly: nameLen), encoding: .utf8) ?? "phone"
print("paired with \(phoneName)")

// 2.6 LEND mode: command the phone to hold (or release) memory, then exit.
if let lendMB = lend {
    send(header(0x04, lendMB))
    let held = recv(exactly: 8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    let avail = recv(exactly: 8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    print(String(format: "LEND held %.2f GB, %.2f GB still free on the phone",
                 Double(held) / 1_073_741_824, Double(avail) / 1_073_741_824))
    conn.cancel()
    exit(0)
}

// 3. RTT: cmd 0x01, 16-byte echo.
var rtts: [Double] = []
let payload = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
for _ in 0..<pings {
    let t0 = DispatchTime.now()
    send(header(0x01, 16) + payload)
    _ = recv(exactly: 16)
    rtts.append(Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6)
}
rtts.sort()
let p50 = rtts[rtts.count / 2], p95 = rtts[Int(Double(rtts.count) * 0.95)]
print(String(format: "RTT  p50 %.3f ms  p95 %.3f ms  (n=%d)", p50, p95, pings))

// 4. UP: Mac -> phone.
let bytes = mb << 20
let chunk = Data(count: 4 << 20)
var t0 = DispatchTime.now()
send(header(0x02, bytes))
var left = bytes
while left > 0 { let n = min(left, chunk.count); send(chunk.prefix(n)); left -= n }
let phoneNs = recv(exactly: 8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
let upS = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e9
let upGbps = Double(bytes) * 8 / upS / 1e9
print(String(format: "UP   %d MB in %.2f s = %.2f Gb/s (phone-side %.2f s)", mb, upS, upGbps, Double(phoneNs) / 1e9))

// 5. DOWN: phone -> Mac.
t0 = DispatchTime.now()
send(header(0x03, bytes))
_ = recv(exactly: bytes)
let downS = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e9
let downGbps = Double(bytes) * 8 / downS / 1e9
print(String(format: "DOWN %d MB in %.2f s = %.2f Gb/s", mb, downS, downGbps))

// 6. Row.
if let out = jsonOut {
    let row: [String: Any] = [
        "ts": ISO8601DateFormatter().string(from: Date()),
        "mb": mb, "pings": pings,
        "rtt_p50_ms": p50, "rtt_p95_ms": p95,
        "up_gbps": upGbps, "down_gbps": downGbps,
        "up_s": upS, "down_s": downS,
    ]
    let d = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
    try d.write(to: URL(fileURLWithPath: out))
    print("row -> \(out)")
}
conn.cancel()
