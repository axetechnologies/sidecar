# HUNT — getting SidecarProbe onto the wire, then saturating it

Measured on JL2 (M1 Max, Darwin 27.0.0) with the iPhone 18 Pro plugged in, 2026-12-24.
Everything below marked **measured** came off this machine today; everything marked
**estimate** is reasoned, not benchmarked here.

## 0. The smoking gun: the cable is running at USB 2.0

The phone is enumerated on the Mac's **high-speed (USB 2.0) port companion**, not SuperSpeed:

- `ioreg -p IOUSB`: `iPhone@02100000` sits under `usb-drd2-port-hs`, `UsbLinkSpeed = 480000000` — **measured**
- usbmuxd `ListDevices`: `ConnectionSpeed 480000000` for UDID `00008160-…` — **measured**

480 Mb/s raw → ~0.30–0.35 Gb/s of TCP goodput after NCM + IP + TCP overhead, best case.
That is barely 2× today's Wi-Fi number (0.16 Gb/s). **No software work beats a cable swap.**
The in-box iPhone cable is charge/USB2-only; the 18 Pro port is 10 Gb/s-class (USB 3.2 Gen 2
— **estimate** from the Pro line's spec). Action: use a cable that carries the SuperSpeed
pairs (any "USB 3.1/3.2 Gen 2 10Gbps" or Thunderbolt cable), replug, confirm
`ConnectionSpeed` reads `10000000000` (or at least `5000000000`) before benching again.

## 1. Every real path to TCP-over-the-cable

Ranked by (bandwidth ceiling ÷ setup friction). State of this Mac in brackets.

### #1 Direct TCP over the RemoteXPC NCM interface (`anri1`) — the kernel path
When the phone is plugged in, macOS brings up **two** NCM functions:

- `en8` — AppleUSBNCM11 tethering interface. Present but **inactive** (no Personal Hotspot) — **measured**
- `anri1` — the remoted/RemoteXPC link. **Active**, IPv6 link-local
  `fe80::e034:61ff:fe0a:db60%anri1` (Mac side), phone neighbor at
  `fe80::e034:61ff:fe0a:db9f%anri1` (from `ndp -an`) — **measured**

`remotectl list` shows the phone as `ncm-1` with `InterfaceName => anri1` — **measured**.
This is a plain kernel ethernet interface; no userspace daemon in the data path. If the
phone-side NWListener accepts connections on its side of this link (NWListener binds all
interfaces by default), the host connects straight to
`[fe80::<phone>%anri1]:7777` — that is what `linkbench --endpoint` is for.

- Setup: nothing to install. Phone must be plugged in + trusted (it is: paired per `devicectl`).
- Developer Mode: **not needed** for the TCP path itself (the probe app's install needed it already).
- Ceiling: the NCM link itself — 6–8 Gb/s on a 10 Gb/s cable (**estimate**, see §4).
- Friction/unknowns: phone's link-local changes per plug/boot — discover with
  `ndp -an | grep anri1` (the non-`permanent` entry). mDNS may not cross `anri1`, hence
  the literal-endpoint flag. **Unverified**: whether iOS lets an app socket accept on this
  interface — my connect test ran with the app closed, so it proves nothing either way.
  Verification is one command with the app open (§5). If iOS firewalls app listeners off
  `anri1`, fall to #2.
- Why `--wired` timed out before: `requiredInterfaceType = .wiredEthernet` constrained the
  *connection*, but the Bonjour-resolved endpoint only had a Wi-Fi address, so no viable
  path existed. The interface was there all along; the name resolution wasn't.

### #2 Personal Hotspot over USB (`en8`, NCM tethering)
Toggle Personal Hotspot on the phone; `en8` comes up with IPv4, phone reachable at the
gateway address, app listener reachable like any LAN host.

- Setup: Settings → Personal Hotspot on the phone; nothing on the Mac. No install.
- Developer Mode: not needed. Carrier must allow hotspot.
- Ceiling: same NCM hardware as #1, minus the phone routing hop — 5–8 Gb/s on USB3 (**estimate**).
- Friction: manual toggle, carrier dependency, phone may sleep the hotspot; the phone's
  cellular data path becomes shared state during the bench.

### #3 usbmuxd port forwarding (iproxy / pymobiledevice3)
Forward a Mac localhost port to phone port 7777 through the lockdown mux. Works today on
a USB2 cable — it rides the same USB link, just through userspace daemons.

- Present on this Mac: **none of it** — `iproxy` not found, `pymobiledevice3` not found
  (binary or module) — **measured**. usbmuxd socket `/var/run/usbmuxd` is live (Apple's own).
- Install (not run): `brew install libusbmuxd` (gives `iproxy`), or
  `pipx install pymobiledevice3` (pipx and uv are both present).
- Use: `iproxy 7777:7777 &` then `linkbench --endpoint 127.0.0.1:7777`.
- Developer Mode: **not needed** for a plain TCP forward to an app's listening port
  (pymobiledevice3's `start-tunnel`/developer services do need it; irrelevant here).
- Ceiling: two userspace copies (iproxy + usbmuxd) per direction, single mux channel.
  Community reputation puts it at roughly 0.3–1.5 Gb/s, CPU-bound — **estimate**; it was
  designed for syncing, not line rate. Fine as a fallback that works everywhere; wrong
  tool for saturating 10 Gb/s.

### #4 Wi-Fi (today's baseline)
0.16 Gb/s both directions, RTT p50 8.2 ms — **measured** earlier today. The phone's Wi-Fi 7
radio is multi-Gb/s capable (**estimate**); the number says the AP/network is the limiter,
not the phone. Not worth tuning while a wire exists.

### Non-paths
- `devicectl`: no generic TCP port-forward subcommand (Xcode 651.32 checked).
- Thunderbolt networking: the iPhone does not expose a TB bridge.
- `en4/en5/en6`: unrelated inactive ethernet adapters on this Mac.

## 2. Multi-stream linkbench (deliverable)

Single TCP rarely fills a 10 Gb/s-class link: one connection = one phone-side receive
chain, one congestion window, one copy path. `--streams N` opens N connections and
stripes the transfer.

Files (full, repo-mirrored paths under this directory):

- `host/linkbench/Sources/linkbench/main.swift` — adds `--streams N` and
  `--endpoint '[fe80::…%anri1]:7777'`. N connections, each on its own dispatch queue;
  UP/DOWN striped (stream 0 takes the remainder), aggregate Gb/s from wall time over all
  streams; RTT/HELLO/LEND stay on stream 0; DOWN sinks bytes without accumulating a Data;
  JSON row gains `streams` and `endpoint`.
- `device/ios/SidecarProbe/SidecarProbe/LinkServer.swift` — the listener already accepted
  concurrent connections (per-connection `readCommand` loop — verified by reading it), but
  **every connection shared one serial queue**, so parallel streams would have serialized
  on the phone. Changes: per-connection dispatch queue, connection *count* driving
  `connected` (was a boolean that flickered off when any one stream closed), and the DOWN
  zero-chunk allocated once instead of 4 MB per send.

Protocol unchanged — old host binaries still work against the new server and vice versa.
Expected useful range: `--streams 2..8`; beyond the point where phone CPU saturates,
more streams only add contention.

## 3. Tuning table (NWParameters / socket options on this path)

| Knob | Setting | Why (one line) |
|---|---|---|
| `tcp.noDelay` | `true` (host, set) | RTT frames are 21 bytes; Nagle + delayed ACK can park them for ~100 ms and poison p50. Bulk phases don't care (4 MB sends). |
| `params.multipathServiceType` | `.disabled` (host, set) | Never let the bench wander onto Wi-Fi mid-run; one interface, one number. |
| `params.requiredInterfaceType` | `.wiredEthernet` only with a wire-capable endpoint | The constraint kills the connect when the resolved address is Wi-Fi-only — pair it with `--endpoint` on `anri1`, or leave it off. |
| `params.serviceClass` | leave `.bestEffort` | Service class maps to Wi-Fi WMM / network QoS; on a point-to-point NCM link it does nothing and `.background` would get traffic *throttled* by the Duet scheduler. |
| TCP window / `net.inet.tcp.autorcvbufmax` | leave autotuned (4 MB default) | BDP at 10 Gb/s × ~1 ms wire RTT ≈ 1.25 MB — inside autotune; revisit only if wire RTT measures > 3 ms. |
| `tcp.maximumSegmentSize` | leave 0 (path default) | MTU on `anri1`/`en8` is 1500; NCM aggregates many frames per USB transfer, so per-packet cost is already amortized. |
| `tcp.disableAckStretching` | leave off | ACK stretching helps bulk throughput; disabling it is a latency tool. |
| Transfer chunk size | 4 MB (kept) | Big enough that send-completion round-trips don't gate throughput at 10 Gb/s; small enough to keep memory flat. |
| Phone listener queue | one queue **per connection** (set) | A single serial queue is a hidden global lock across streams — the multi-stream win evaporates without this. |
| DOWN source buffer | static zero chunk (set) | `Data(count: 4<<20)` per send was a 4 MB zero-fill allocation per chunk on the phone's hot path. |

## 4. Theoretical vs real

| Link | Theoretical | Realistic goodput | Basis |
|---|---|---|---|
| USB 2.0 Hi-Speed (today's cable) | 480 Mb/s | ~0.30–0.35 Gb/s | **measured enumeration**; goodput is estimate (protocol + NCM + TCP overhead) |
| USB 3.2 Gen 1 (5 Gb/s cable) | 5 Gb/s | ~3.2–3.8 Gb/s | estimate: 128b/132b + USB framing ≈ 20–25% off raw, then TCP |
| USB 3.2 Gen 2 NCM (right cable, path #1/#2) | 10 Gb/s | ~6–8 Gb/s | estimate: same overheads + one 1500-MTU IP stack each side; multi-stream + phone CPU is the real limiter |
| usbmuxd/iproxy forward (path #3) | same wire | ~0.3–1.5 Gb/s | estimate from the tool's reputation: userspace mux, single channel, CPU-bound |
| Wi-Fi 7, this phone, this network | multi-Gb/s radio | 0.16 Gb/s | **measured today**; network-limited, not radio-limited |

Honest framing: until the USB3 cable is in, every path tops out ≈ 0.35 Gb/s and the
multi-stream work can only prove ~2× over Wi-Fi. The order of operations is
**cable → path #1 → streams**.

## 5. Verification run sheet (after cable swap, app open on the phone)

```sh
# 1. Confirm the wire came up at SuperSpeed (want 10000000000):
ioreg -p IOUSB -l -w0 | grep -A2 'iPhone@' | grep UsbLinkSpeed

# 2. Find the phone's link-local on the NCM link:
ndp -an | grep anri1        # the entry that is NOT 'permanent' is the phone

# 3. Reachability (app foregrounded on the phone):
nc -z -G 3 fe80::<phone>%anri1 7777

# 4. Bench the wire, single then striped:
linkbench --endpoint '[fe80::<phone>%anri1]:7777' --streams 1 --mb 1024
linkbench --endpoint '[fe80::<phone>%anri1]:7777' --streams 4 --mb 2048
linkbench --endpoint '[fe80::<phone>%anri1]:7777' --streams 8 --mb 2048

# If step 3 refuses with the app open: Personal Hotspot on, then the same
# --endpoint runs against en8's gateway address. If that's also closed off,
# `brew install libusbmuxd && iproxy 7777:7777` and --endpoint 127.0.0.1:7777.
```

Nothing was installed and nothing in `~/work/sidecar` was touched; all files live under
this directory.
