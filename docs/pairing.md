# QR pairing for Sidecar — design

## Problem

The probe's TCP server obeys any connection on the LAN. LEND can wire a phone's
entire spare memory; a stranger on the same network can do it. Fix: the Mac owns a
secret, shows it once as a QR code, the phone scans it, and from then on the phone
admits only connections that prove possession of that secret.

## Decisions

1. **Gate at connection accept, never per command.** One verification when the TCP
   connection opens; after that the command loop is byte-for-byte identical to today.
   Added cost on every RTT/UP/DOWN/LEND command: zero.
2. **Challenge–response, not a bearer token.** The secret never crosses the wire.
   The phone sends a fresh 16-byte random nonce in a greeting; the host answers with
   `HMAC-SHA256(secret, nonce)` (CryptoKit both sides). A sniffed handshake is
   useless against the next connection — the nonce changed.
3. **One round trip.** The greeting rides the accept (phone → host, unprompted).
   The host sends one AUTH command and reads one ack byte. That is the whole
   handshake: one RTT on top of TCP setup, once per connection.
4. **No timestamps anywhere.** Freshness comes from the nonce, so clock skew is a
   non-problem by construction, not by tolerance windows.
5. **Unpaired phone behaves exactly as today** (open). Pairing is what arms the
   gate. The greeting's flag byte tells the host whether AUTH is required, so a
   host never guesses.
6. **Phone stores secrets in the Keychain** (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`
   — the app only runs foreground with the screen awake, so the strictest class is
   free). One generic-password item holding a small JSON list.
7. **Multiple hosts = multiple secrets.** Each Mac generates its own; the phone
   stores one entry per host name and tries the received MAC against each stored
   key at connection time (N is small; N HMACs once per connection is nothing).
   Scanning a QR whose host name matches an existing entry replaces it — that is
   re-pairing, and it also means `--pair` on the Mac rotates the key cleanly.
8. **Mac stores its secret in a 0600 file** (`~/.sidecar/link.key`), ssh-style.
   The requirement puts the Keychain on the phone; for a CLI bench a mode-0600
   file in the user's home is the matching idiom and keeps linkbench dependency-free.
9. **QR out via CoreImage `CIQRCodeGenerator`,** rendered as ANSI cells straight in
   the terminal (dark-on-light with its own quiet zone, so it scans regardless of
   terminal theme). QR in via AVFoundation `AVCaptureMetadataOutput` — the simplest
   Apple-native scanner, no VisionKit minimums beyond iOS 17 which the project
   already targets.
10. **Protocol version is bumped in place, no negotiation.** The greeting breaks
    old linkbench binaries. Both ends live in this repo and ship together; a
    version dance for a two-program lab protocol is pure weight.

## Wire format (v2)

Unchanged base: host → phone, per command, `1 byte cmd + u32be length`.

**New: greeting, phone → host, sent immediately on accept (17 bytes):**

| offset | size | meaning |
|---|---|---|
| 0 | 1 | flags: bit0 = locked (AUTH required before any command); other bits 0 |
| 1 | 16 | nonce — fresh cryptographically random bytes, this connection only |

**New command:**

| cmd | name | behavior |
|---|---|---|
| 0x06 | AUTH | `length` must be 32; payload is `HMAC-SHA256(key: secret, data: nonce)`. Phone verifies against every stored pairing (constant-time compare via `HMAC.isValidAuthenticationCode`). Match → phone replies 1 byte `0x01` and the normal command loop begins. No match, wrong length, or any other cmd first on a locked phone → connection closed, nothing sent. |

On an **unlocked** phone (flag bit0 = 0) the host skips AUTH and proceeds exactly
as the v1 protocol; a stray AUTH is absorbed and acked so hosts may always-auth
if they ever want to.

**Host flow:** connect → read 17 → if locked: load key, send `06 00000020 <mac32>`,
read 1 ack → HELLO → commands. If locked and no local key: fail fast with the
`--pair` instruction.

## QR payload

```
sidecar1:<base64url, no padding, of 32 secret bytes>:<host name, UTF-8>
```

Parsed with `maxSplits: 2`, so host names containing `:` survive. `sidecar1` is
the format tag; an unknown tag is rejected on the phone with a "not a Sidecar
code" whisper, scanner keeps running.

## Failure modes

| failure | disposition |
|---|---|
| **Replay** of a captured handshake | Handled: nonce is random per connection; the MAC binds to it. |
| **Secret in logs/output** | Handled: secret is never printed, logged, or sent raw; linkbench prints the key file path, not contents; phone UI shows host names only. |
| **Re-pairing / rotation** | Handled: `--pair` makes a new secret; scanning replaces the phone's entry with the same host name. Old QR photos die at that moment. |
| **Multiple hosts** | Handled: one secret per host, phone checks all stored keys at connect; paired-hosts row with per-host Forget. |
| **Camera permission denied / not determined** | Handled: sheet runs the request itself, and on denial shows an explanation plus an Open Settings button — never a dead black screen. `NSCameraUsageDescription` added to project.yml. |
| **Stale host key** (phone re-paired or host forgotten) | Handled: AUTH fails → phone closes → linkbench reports "the phone no longer trusts this computer — re-pair", not a bare EOF. |
| **Clock skew** | Written off: the protocol carries no time; nothing to skew. |
| **Live relay / active MITM** (attacker proxies host↔phone during the handshake) | Written off: defeating a relay needs channel binding (TLS) which would cost cycles inside the very throughput path we exist to measure; the threat model is "don't obey strangers," not "survive an in-path adversary on your own bench LAN." |
| **Passive sniffing of command traffic** | Written off: bench payloads are zeros and random fill; there is nothing confidential to encrypt. |
| **QR shoulder-surfing / terminal scrollback** | Written off: anyone who can photograph your screen or read your scrollback already sits inside the host's trust boundary; rotation (`--pair`) is the remedy, noted in the pair output. |
| **Old linkbench vs new phone** | Written off: unsolicited greeting desyncs it and it fails fast (or hangs until its 10 s connect-era timeouts); both programs version together in one repo. |
| **Unauthenticated socket DoS** (connect, never AUTH) | Written off: the listener keeps accepting; one idle socket per rude peer on a lab link is not worth a reaper timer. |
| **Pairing while a connection is live** | Written off: the gate runs at accept; an already-admitted connection finishes its session. Scanning is a deliberate act by the person holding both machines. |

## Files

| path | change |
|---|---|
| `device/ios/SidecarProbe/SidecarProbe/LinkServer.swift` | greeting + AUTH gate; command loop untouched after admission |
| `device/ios/SidecarProbe/SidecarProbe/PairStore.swift` | **new** — Keychain-backed pairings + QR payload parser |
| `device/ios/SidecarProbe/SidecarProbe/PairScanner.swift` | **new** — camera sheet (AVFoundation), permission dance, Theme-styled |
| `device/ios/SidecarProbe/SidecarProbe/ContentView.swift` | "Scan to pair" quiet verb, paired-hosts whisper row, unpaired caution caption |
| `device/ios/SidecarProbe/project.yml` | `NSCameraUsageDescription` (regenerate with xcodegen) |
| `host/linkbench/Sources/linkbench/main.swift` | `--pair` (secret gen + terminal QR), greeting read, AUTH |

README's wire table needs the greeting paragraph and the 0x06 row (same text as
the Wire format section above).

## Measured claims

None added. The gate adds one HMAC over 16 bytes and one extra round trip per
connection — below the noise floor of a single RTT ping, and the bench's own
numbers (RTT/UP/DOWN loops) run on the identical post-admission code path.
