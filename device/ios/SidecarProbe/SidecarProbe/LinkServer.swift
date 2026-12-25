import Foundation
import Network
import UIKit
import CryptoKit

/// TCP server the host bench drives. Advertised over Bonjour as _sidecarprobe._tcp
/// so the host finds it on the USB (NCM) interface without typed addresses.
///
/// On accept the phone sends a 17-byte greeting: 1 flag byte (bit0 = locked) +
/// a 16-byte random nonce, fresh per connection. While one or more hosts are
/// paired (PairStore), the connection is locked: the first command must be AUTH
/// with a valid HMAC over that nonce, or the connection is closed. The gate runs
/// once at accept — commands after admission cost exactly what they did before.
///
/// Wire format, host -> phone, per command: 1 byte cmd + 4 bytes big-endian length.
///   0x01 RTT   length is the echo payload size; phone echoes the payload back as-is.
///   0x02 UP    host streams `length` bytes; phone sinks them, then replies 8 bytes
///              big-endian: elapsed nanoseconds measured phone-side.
///   0x03 DOWN  phone streams `length` bytes to the host as fast as it can.
///   0x04 LEND  length is MB to lend (0 releases all); phone allocates and wires it,
///              replies 8+8 bytes big-endian: total held, os available after.
///   0x05 HELLO length is a UTF-8 host name; phone replies 4-byte length + its name.
///   0x06 AUTH  length is 32; payload is HMAC-SHA256(secret, greeting nonce).
///              Valid -> phone replies 1 byte 0x01 and admits the connection.
///              Invalid on a locked connection -> closed without a reply.
final class LinkServer: ObservableObject {
    @Published var status = "stopped"
    @Published var lastEvent = "—"
    @Published var peerName: String?
    @Published var connected = false

    /// Cumulative link traffic, published for the live gauge.
    @Published var bytesUp: UInt64 = 0      // host -> phone
    @Published var bytesDown: UInt64 = 0    // phone -> host
    @Published var lastActivity = Date.distantPast

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "linkserver")
    private var connCount = 0               // guarded by `queue`
    private static let zeroChunk = Data(count: 4 << 20)

    func start() {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params, on: 7777) else {
            DispatchQueue.main.async { self.status = "listen failed" }
            return
        }
        l.service = NWListener.Service(name: "SidecarProbe", type: "_sidecarprobe._tcp")
        l.stateUpdateHandler = { [weak self] st in
            DispatchQueue.main.async { self?.status = "\(st)" }
        }
        l.newConnectionHandler = { [weak self] conn in
            guard let self else { return }
            // Own queue per connection: a shared queue would serialize parallel streams.
            conn.start(queue: DispatchQueue(label: "linkserver.conn"))
            self.queue.async { self.connCount += 1; self.publishConnected() }
            conn.stateUpdateHandler = { [weak self] st in
                switch st {
                case .cancelled, .failed:
                    self?.queue.async { self?.connCount -= 1; self?.publishConnected() }
                default: break
                }
            }
            self.greet(conn)
        }
        l.start(queue: queue)
        listener = l
    }

    // MARK: admission — once per connection, zero cost after

    /// Greeting: [flags][nonce x16]. Pairings are snapshotted here, so a scan
    /// arms (or a forget disarms) the gate for the very next connection.
    private func greet(_ conn: NWConnection) {
        let keys = PairStore.shared.snapshot()
        let nonce = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
        var greeting = Data([keys.isEmpty ? 0 : 1])
        greeting.append(nonce)
        conn.send(content: greeting, completion: .contentProcessed { [weak self] err in
            guard let self, err == nil else { conn.cancel(); return }
            if keys.isEmpty {
                DispatchQueue.main.async { self.connected = true }
                self.note("host connected")
                self.readCommand(conn)
            } else {
                self.gate(conn, nonce: nonce, keys: keys)
            }
        })
    }

    /// Locked: exactly one AUTH frame (1 + 4 + 32 bytes) proves possession of a
    /// paired secret. isValidAuthenticationCode compares in constant time; the
    /// nonce is this connection's, so a replayed MAC from a sniffed handshake
    /// fails. Anything else closes the connection without a reply.
    private func gate(_ conn: NWConnection, nonce: Data, keys: [PairedHost]) {
        conn.receive(minimumIncompleteLength: 37, maximumLength: 37) { [weak self] data, _, _, err in
            guard let self, let d = data, d.count == 37, err == nil else { conn.cancel(); return }
            let cmd = d[d.startIndex]
            let len = d.dropFirst().prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            let mac = d.suffix(32)
            guard cmd == 0x06, len == 32,
                  let host = keys.first(where: {
                      HMAC<SHA256>.isValidAuthenticationCode(
                          mac, authenticating: nonce, using: SymmetricKey(data: $0.key))
                  })
            else {
                self.note("refused an unpaired host")
                conn.cancel()
                return
            }
            DispatchQueue.main.async { self.connected = true; self.peerName = host.name }
            self.note("verified \(host.name)")
            conn.send(content: Data([0x01]), completion: .contentProcessed { _ in
                self.readCommand(conn)
            })
        }
    }

    private func publishConnected() {
        let up = connCount > 0
        DispatchQueue.main.async { self.connected = up }
    }

    private func note(_ s: String) {
        DispatchQueue.main.async { self.lastEvent = s; self.lastActivity = Date() }
    }

    private func addUp(_ n: Int) {
        DispatchQueue.main.async { self.bytesUp += UInt64(n); self.lastActivity = Date() }
    }
    private func addDown(_ n: Int) {
        DispatchQueue.main.async { self.bytesDown += UInt64(n); self.lastActivity = Date() }
    }

    private func readCommand(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 5, maximumLength: 5) { [weak self] data, _, eof, err in
            guard let self, let d = data, d.count == 5, err == nil else {
                if eof != true { conn.cancel() }
                return
            }
            let cmd = d[d.startIndex]
            let len = d.dropFirst().reduce(0) { ($0 << 8) | Int($1) }
            switch cmd {
            case 0x01: self.echo(conn, len: len)
            case 0x02: self.sink(conn, remaining: len, started: DispatchTime.now())
            case 0x03: self.blast(conn, remaining: len)
            case 0x04: self.lend(conn, mb: len)
            case 0x05: self.hello(conn, len: len)
            case 0x06: self.absorbAuth(conn, len: len)
            case 0x07: self.compute(conn, len: len)
            case 0x08: self.put(conn, len: len)
            case 0x09: self.get(conn, len: len)
            default: conn.cancel()
            }
        }
    }

    /// AUTH after admission (or on an unlocked phone): absorb and ack, so a host
    /// that always authenticates keeps working against an unpaired phone.
    private func absorbAuth(_ conn: NWConnection, len: Int) {
        guard len > 0, len <= 64 else { conn.cancel(); return }
        conn.receive(minimumIncompleteLength: len, maximumLength: len) { [weak self] _, _, _, err in
            guard let self, err == nil else { conn.cancel(); return }
            conn.send(content: Data([0x01]), completion: .contentProcessed { _ in
                self.readCommand(conn)
            })
        }
    }

    private func echo(_ conn: NWConnection, len: Int) {
        conn.receive(minimumIncompleteLength: len, maximumLength: len) { [weak self] data, _, _, err in
            guard let self, let d = data, err == nil else { conn.cancel(); return }
            DispatchQueue.main.async { self.lastActivity = Date() }
            conn.send(content: d, completion: .contentProcessed { _ in self.readCommand(conn) })
        }
    }

    private func sink(_ conn: NWConnection, remaining: Int, started: DispatchTime) {
        if remaining == 0 {
            var ns = UInt64(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds).bigEndian
            let reply = Data(bytes: &ns, count: 8)
            note("UP done")
            conn.send(content: reply, completion: .contentProcessed { [weak self] _ in self?.readCommand(conn) })
            return
        }
        let want = min(remaining, 4 << 20)
        conn.receive(minimumIncompleteLength: 1, maximumLength: want) { [weak self] data, _, _, err in
            guard let self, let d = data, err == nil else { conn.cancel(); return }
            self.addUp(d.count)
            self.sink(conn, remaining: remaining - d.count, started: started)
        }
    }

    private func blast(_ conn: NWConnection, remaining: Int) {
        if remaining == 0 { note("DOWN done"); readCommand(conn); return }
        let chunk = min(remaining, Self.zeroChunk.count)
        let buf = Self.zeroChunk.prefix(chunk) // zeros; USB NCM does not compress
        conn.send(content: buf, completion: .contentProcessed { [weak self] err in
            guard err == nil else { conn.cancel(); return }
            self?.addDown(chunk)
            self?.blast(conn, remaining: remaining - chunk)
        })
    }

    private func lend(_ conn: NWConnection, mb: Int) {
        let engine = LendEngine.shared
        let finish = { [weak self] in
            DispatchQueue.main.async {
                var held = engine.heldBytes.bigEndian
                var avail = UInt64(max(os_proc_available_memory(), 0)).bigEndian
                var reply = Data(bytes: &held, count: 8)
                reply.append(Data(bytes: &avail, count: 8))
                self?.note(mb == 0 ? "released" : "lent \(mb) MB")
                conn.send(content: reply, completion: .contentProcessed { _ in self?.readCommand(conn) })
            }
        }
        if mb == 0 { engine.releaseAll(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { finish() }; return }
        let steps = max(1, mb / 256)
        func go(_ n: Int) {
            if n == 0 { finish(); return }
            engine.lend { go(n - 1) }
        }
        DispatchQueue.main.async { go(steps) }
    }

    private func hello(_ conn: NWConnection, len: Int) {
        conn.receive(minimumIncompleteLength: len, maximumLength: max(len, 1)) { [weak self] data, _, _, err in
            guard let self, err == nil else { conn.cancel(); return }
            let name = String(data: data ?? Data(), encoding: .utf8) ?? "computer"
            DispatchQueue.main.async { self.peerName = name }
            self.note("paired with \(name)")
            let mine = UIDevice.current.name.data(using: .utf8) ?? Data()
            var n = UInt32(mine.count).bigEndian
            var reply = Data(bytes: &n, count: 4)
            reply.append(mine)
            conn.send(content: reply, completion: .contentProcessed { _ in self.readCommand(conn) })
        }
    }

    // MARK: storage — the host's data lives in the lent memory

    /// 0x08 PUT: body is u64be offset + payload; the payload is copied into the
    /// held tier at that offset. Reply u64be bytes written (0 = out of range).
    private func put(_ conn: NWConnection, len: Int) {
        guard len > 8 else { conn.cancel(); return }
        receiveExactly(conn, len, into: Data()) { [weak self] body in
            guard let self, let body else { conn.cancel(); return }
            let s = body.startIndex
            let offset = body[s ..< s + 8].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            let written = LendEngine.shared.write(at: offset, body.dropFirst(8))
            var n = UInt64(written).bigEndian
            conn.send(content: Data(bytes: &n, count: 8), completion: .contentProcessed { _ in
                self.readCommand(conn)
            })
        }
    }

    /// 0x09 GET: body is u64be offset + u32be count; phone streams the bytes back,
    /// preceded by u64be count actually served (0 = out of range, nothing follows).
    private func get(_ conn: NWConnection, len: Int) {
        guard len == 12 else { conn.cancel(); return }
        receiveExactly(conn, 12, into: Data()) { [weak self] body in
            guard let self, let body else { conn.cancel(); return }
            let s = body.startIndex
            let offset = body[s ..< s + 8].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            let count = body[s + 8 ..< s + 12].reduce(0) { ($0 << 8) | Int($1) }
            let data = LendEngine.shared.read(at: offset, count: count)
            var n = UInt64(data?.count ?? 0).bigEndian
            var reply = Data(bytes: &n, count: 8)
            if let data { reply.append(data) }
            self.addDown(reply.count)
            conn.send(content: reply, completion: .contentProcessed { _ in
                self.readCommand(conn)
            })
        }
    }

    // MARK: compute — the phone GPU works for the host

    /// COMPUTE bodies run to tens of MB — far past what one receive call
    /// returns — so accumulate in transport-sized chunks to the exact length.
    private func receiveExactly(_ conn: NWConnection, _ total: Int, into acc: Data,
                                then: @escaping (Data?) -> Void) {
        if acc.count == total { then(acc); return }
        let want = min(total - acc.count, 4 << 20)
        conn.receive(minimumIncompleteLength: 1, maximumLength: want) { [weak self] data, _, _, err in
            guard let self, let d = data, err == nil else { then(nil); return }
            self.addUp(d.count)
            self.receiveExactly(conn, total, into: acc + d, then: then)
        }
    }

    private func compute(_ conn: NWConnection, len: Int) {
        guard len >= 12 else { conn.cancel(); return }
        receiveExactly(conn, len, into: Data()) { [weak self] body in
            guard let self, let body else { conn.cancel(); return }
            func u32(_ off: Int) -> Int {
                let s = body.startIndex + off
                return body[s ..< s + 4].reduce(0) { ($0 << 8) | Int($1) }
            }
            let m = u32(0), k = u32(4), n = u32(8)
            let aBytes = m * k * 2, bBytes = k * n * 2
            guard m > 0, k > 0, n > 0, len == 12 + aBytes + bBytes else { conn.cancel(); return }
            let s = body.startIndex
            let a = body.subdata(in: s + 12 ..< s + 12 + aBytes)
            let b = body.subdata(in: s + 12 + aBytes ..< s + 12 + aBytes + bBytes)
            guard let r = ComputeEngine.shared.matmul(m: m, k: k, n: n, a: a, b: b) else {
                self.note("COMPUTE failed \(m)x\(k)x\(n)")
                conn.cancel()
                return
            }
            var ns = r.gpuNs.bigEndian
            var reply = Data(bytes: &ns, count: 8)
            reply.append(r.c)
            self.note(String(format: "COMPUTE %dx%dx%d in %.1f ms GPU", m, k, n, Double(r.gpuNs) / 1e6))
            self.addDown(reply.count)
            conn.send(content: reply, completion: .contentProcessed { [weak self] err in
                guard err == nil else { conn.cancel(); return }
                self?.readCommand(conn)
            })
        }
    }
}
