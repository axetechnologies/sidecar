import Foundation
import Network

/// TCP server the host bench drives. Advertised over Bonjour as _sidecarprobe._tcp
/// so the host finds it on the USB (NCM) interface without typed addresses.
///
/// Wire format, host -> phone, per command: 1 byte cmd + 4 bytes big-endian length.
///   0x01 RTT   length is the echo payload size; phone echoes the payload back as-is.
///   0x02 UP    host streams `length` bytes; phone sinks them, then replies 8 bytes
///              big-endian: elapsed nanoseconds measured phone-side.
///   0x03 DOWN  phone streams `length` bytes to the host as fast as it can.
final class LinkServer: ObservableObject {
    @Published var status = "stopped"
    @Published var lastEvent = "—"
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
            self?.note("host connected")
            self?.readCommand(conn)
        }
        l.start(queue: queue)
        listener = l
    }

    private func note(_ s: String) {
        DispatchQueue.main.async { self.lastEvent = s }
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
            default: conn.cancel()
            }
        }
    }

    private func echo(_ conn: NWConnection, len: Int) {
        conn.receive(minimumIncompleteLength: len, maximumLength: len) { [weak self] data, _, _, err in
            guard let self, let d = data, err == nil else { conn.cancel(); return }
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
            self.sink(conn, remaining: remaining - d.count, started: started)
        }
    }

    private func blast(_ conn: NWConnection, remaining: Int) {
        if remaining == 0 { note("DOWN done"); readCommand(conn); return }
        let chunk = min(remaining, 4 << 20)
        let buf = Data(count: chunk) // zeros; USB NCM does not compress
        conn.send(content: buf, completion: .contentProcessed { [weak self] err in
            guard err == nil else { conn.cancel(); return }
            self?.blast(conn, remaining: remaining - chunk)
        })
    }
}
