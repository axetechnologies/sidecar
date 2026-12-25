import Foundation
import Network
import UIKit

/// TCP server the host bench drives. Advertised over Bonjour as _sidecarprobe._tcp
/// so the host finds it on the USB (NCM) interface without typed addresses.
///
/// Wire format, host -> phone, per command: 1 byte cmd + 4 bytes big-endian length.
///   0x01 RTT   length is the echo payload size; phone echoes the payload back as-is.
///   0x02 UP    host streams `length` bytes; phone sinks them, then replies 8 bytes
///              big-endian: elapsed nanoseconds measured phone-side.
///   0x03 DOWN  phone streams `length` bytes to the host as fast as it can.
///   0x04 LEND  length is MB to lend (0 releases all); phone allocates and wires it,
///              replies 8+8 bytes big-endian: total held, os available after.
///   0x05 HELLO length is a UTF-8 host name; phone replies 4-byte length + its name.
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
            conn.start(queue: self?.queue ?? .global())
            DispatchQueue.main.async { self?.connected = true }
            self?.note("host connected")
            conn.stateUpdateHandler = { [weak self] st in
                if case .cancelled = st { DispatchQueue.main.async { self?.connected = false } }
                if case .failed = st { DispatchQueue.main.async { self?.connected = false } }
            }
            self?.readCommand(conn)
        }
        l.start(queue: queue)
        listener = l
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
                DispatchQueue.main.async { self?.connected = false }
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
            default: conn.cancel()
            }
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
        let chunk = min(remaining, 4 << 20)
        let buf = Data(count: chunk) // zeros; USB NCM does not compress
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
}
