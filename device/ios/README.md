# device/ios

**SidecarProbe** — the first measured piece: a one-screen app that reports what iOS will
actually give a Sidecar process (no spec sheets), and serves the link bench.

- Memory: `os_proc_available_memory()`, physical memory, thermal state.
- GPU: Metal device name, highest supported family, recommended max working set,
  unified memory, max buffer length.
- Link server: TCP :7777, advertised as `_sidecarprobe._tcp` over Bonjour so the host
  finds it on the USB (NCM) interface. Keeps the screen awake while open.

Wire format (host → phone): 1 byte command + u32 big-endian length.

| cmd | name | behavior |
|---|---|---|
| 0x01 | RTT | phone echoes the `length`-byte payload |
| 0x02 | UP | phone sinks `length` bytes, replies u64be phone-side elapsed ns |
| 0x03 | DOWN | phone streams `length` zero bytes to the host |
| 0x04 | LEND | `length` is MB to lend (0 releases all); phone allocates and wires it, replies u64be total held + u64be os available |
| 0x05 | HELLO | `length` is a UTF-8 host name; phone shows "lent to ⟨name⟩" and replies u32be length + its own name |

Build: `xcodegen generate && xcodebuild -project SidecarProbe.xcodeproj -scheme SidecarProbe
-destination 'generic/platform=iOS' -allowProvisioningUpdates build` (team 237Q6KHJY6,
automatic signing). Requires Developer Mode on the device to install and launch.
