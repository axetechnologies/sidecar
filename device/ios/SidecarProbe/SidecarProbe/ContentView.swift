import SwiftUI

/// One idea on stage: the mark is the instrument — memory crosses the hitch.
/// Until a computer connects there is no computer: the pod waits alone,
/// and pairing is the body docking in.
struct ContentView: View {
    @StateObject private var server = LinkServer()
    @StateObject private var engine = LendEngine.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var report = ProbeReport.capture()
    @State private var pulse = false
    @State private var sample: (at: Date, up: UInt64, down: UInt64) = (.now, 0, 0)
    @State private var rate: (up: Double, down: Double) = (0, 0)

    private var lentFraction: CGFloat {
        guard report.physicalMemory > 0 else { return 0 }
        return min(1, CGFloat(Double(engine.heldBytes) / Double(report.physicalMemory)))
    }
    private var linkActive: Bool {
        Date().timeIntervalSince(server.lastActivity) < 1.5 || engine.hunting
    }

    var body: some View {
        ZStack {
            Theme.ink.ignoresSafeArea()
            VStack(spacing: Theme.gap) {
                header
                Spacer(minLength: 0)
                hero
                numerals
                Spacer(minLength: 0)
                whispers
                verbs
            }
            .padding(24)
        }
        .onAppear {
            server.start()
            if !reduceMotion {
                withAnimation(.easeInOut(duration: 1.3).repeatForever(autoreverses: true)) { pulse = true }
            }
        }
        .onReceive(Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()) { now in
            let dt = now.timeIntervalSince(sample.at)
            if dt > 0 {
                rate.up = Double(server.bytesUp &- sample.up) * 8 / dt / 1e9
                rate.down = Double(server.bytesDown &- sample.down) * 8 / dt / 1e9
            }
            sample = (now, server.bytesUp, server.bytesDown)
            report = ProbeReport.capture()
        }
    }

    // MARK: header

    private var header: some View {
        HStack {
            Theme.label("Sidecar Probe").foregroundStyle(Theme.paper.opacity(0.7))
            Spacer()
            Circle()
                .fill(report.thermalState == "nominal" ? Theme.paper.opacity(0.4) : Theme.signal)
                .frame(width: 8, height: 8)
                .accessibilityLabel("thermal \(report.thermalState)")
        }
    }

    // MARK: hero — the mark, alive

    private var hero: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let bodyW = w * 0.42, bodyH = bodyW * 1.4
            let podW = w * 0.22, podH = podW * 1.2
            let hitchY = geo.size.height / 2 + bodyH * 0.18

            ZStack {
                // the computer: absent until it connects, then it docks in
                RoundedRectangle(cornerRadius: 26)
                    .fill(Theme.surface)
                    .overlay(alignment: .bottom) {
                        RoundedRectangle(cornerRadius: 26)
                            .fill(Theme.paper)
                            .frame(height: bodyH * lentFraction)
                            .animation(.spring(duration: 0.6), value: lentFraction)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 26))
                    .frame(width: bodyW, height: bodyH)
                    .position(x: w * 0.26, y: geo.size.height / 2)
                    .offset(x: server.connected ? 0 : -w)
                    .animation(.spring(duration: 0.7, bounce: 0.25), value: server.connected)

                // the hitch: snaps orange on pairing
                RoundedRectangle(cornerRadius: 12)
                    .fill(server.connected ? Theme.signal : Theme.surface)
                    .frame(width: w * 0.30, height: 22)
                    .position(x: w * 0.56, y: hitchY)
                    .animation(.easeOut(duration: 0.3), value: server.connected)

                // pages crossing the hitch, pod -> body, speed by eye
                if server.connected && linkActive && !reduceMotion {
                    TimelineView(.animation) { tl in
                        let t = tl.date.timeIntervalSinceReferenceDate
                        ForEach(0..<3, id: \.self) { i in
                            let phase = (t * 0.55 + Double(i) / 3).truncatingRemainder(dividingBy: 1)
                            RoundedRectangle(cornerRadius: 3)
                                .fill(Theme.paper)
                                .frame(width: 12, height: 12)
                                .position(x: w * (0.70 - 0.28 * phase), y: hitchY)
                                .opacity(phase < 0.08 || phase > 0.92 ? 0 : 1)
                        }
                    }
                }

                // the phone: the pod, seated low; waits alone until paired
                RoundedRectangle(cornerRadius: 20)
                    .fill(Theme.paper)
                    .frame(width: podW, height: podH)
                    .position(x: w * 0.80, y: geo.size.height / 2 + (bodyH - podH) / 2)
                    .opacity(server.connected ? 1 : (reduceMotion ? 0.7 : (pulse ? 1 : 0.45)))
            }
        }
        .frame(height: 260)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(server.connected
            ? "Paired. \(gb(engine.heldBytes)) lent to \(server.peerName ?? "the computer")."
            : "Waiting for the computer.")
    }

    // MARK: the number

    private var numerals: some View {
        VStack(spacing: 6) {
            Theme.heroNumeral(gb(engine.heldBytes))
                .foregroundStyle(Theme.paper)
                .contentTransition(.numericText())
                .animation(.spring(duration: 0.5), value: engine.heldBytes)
            Group {
                if server.connected {
                    Text("lent to \(server.peerName ?? "the computer")")
                } else {
                    Text("waiting for the computer")
                }
            }
            .font(.system(size: 15))
            .foregroundStyle(Theme.paper.opacity(0.6))

            if server.connected && (rate.up > 0.01 || rate.down > 0.01) {
                Text(String(format: "▲ %.2f Gb/s   ▼ %.2f Gb/s", rate.up, rate.down))
                    .font(.system(size: 13).monospacedDigit())
                    .foregroundStyle(Theme.signal)
            }
        }
    }

    // MARK: whispers

    private var whispers: some View {
        HStack {
            whisper("Free on phone", gb(UInt64(max(report.availableToApp, 0))))
            whisper("Record lend", gb(engine.record))
            whisper("Physical", gb(report.physicalMemory))
        }
    }

    private func whisper(_ k: String, _ v: String) -> some View {
        VStack(spacing: 3) {
            Theme.label(k).foregroundStyle(Theme.paper.opacity(0.45))
            Text(v).font(.system(size: 15, weight: .medium).monospacedDigit())
                .foregroundStyle(Theme.paper.opacity(0.85))
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: verbs

    private var verbs: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                verb("Lend 256 MB") { engine.lend() }
                if engine.heldBytes > 0 {
                    verb("Release all") { engine.releaseAll() }
                }
            }
            verb(engine.hunting ? "Stop the hunt" : "Hunt the limit", tint: Theme.signal) {
                engine.hunting ? engine.stopHunt() : engine.huntLimit()
            }
            Text("The hunt walks to the edge. iOS may close the app there — the record survives.")
                .font(.system(size: 11))
                .foregroundStyle(Theme.paper.opacity(0.4))
                .multilineTextAlignment(.center)
        }
    }

    private func verb(_ title: String, tint: Color = Theme.paper, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(tint == Theme.paper ? Theme.ink : Theme.paper)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(tint == Theme.paper ? Theme.paper : Theme.signal,
                            in: RoundedRectangle(cornerRadius: Theme.radius))
        }
    }

    private func gb(_ v: UInt64) -> String {
        v >= 1 << 30 ? String(format: "%.2f GB", Double(v) / 1_073_741_824)
                     : String(format: "%d MB", v >> 20)
    }
}
