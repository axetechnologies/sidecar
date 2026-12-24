import SwiftUI

struct ContentView: View {
    @StateObject private var server = LinkServer()
    @State private var report = ProbeReport.capture()

    private func gb(_ v: UInt64) -> String { String(format: "%.1f GB", Double(v) / 1_073_741_824) }
    private func gb(_ v: Int) -> String { gb(UInt64(max(v, 0))) }

    var body: some View {
        List {
            Section("Memory (measured now)") {
                row("Physical", gb(report.physicalMemory))
                row("Available to this app", gb(report.availableToApp))
                row("Thermal", report.thermalState)
            }
            Section("GPU") {
                row("Device", report.gpuName)
                row("Family", report.gpuFamily)
                row("Max working set", gb(report.gpuMaxWorkingSet))
                row("Unified memory", report.gpuUnifiedMemory ? "yes" : "no")
                row("Max buffer", gb(UInt64(report.gpuMaxBufferLength)))
            }
            Section("Link server — port 7777, _sidecarprobe._tcp") {
                row("State", server.status)
                row("Last", server.lastEvent)
            }
            Button("Re-measure") { report = ProbeReport.capture() }
        }
        .onAppear { server.start() }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack { Text(k); Spacer(); Text(v).foregroundStyle(.secondary).monospaced() }
    }
}
