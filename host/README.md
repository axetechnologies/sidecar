# host

**linkbench** — measures the real host↔phone link through SidecarProbe (see
`../device/ios/README.md` for the wire format). Finds the probe over Bonjour, then
reports RTT p50/p95 (16-byte echo), uplink and downlink goodput.

```
cd host/linkbench
swift build -c release
.build/release/linkbench --mb 256 --pings 200 --json ../../bench/rows/link-$(date +%Y%m%d-%H%M).json
```

These two numbers (RTT, goodput) gate everything in `../docs/DESIGN.md`: the prefill
split and the KV-page offload are only worth building if the measured link says so.
