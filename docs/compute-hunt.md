# The first real remote kernel — COMPUTE, the economics, and ATTEND

2026-12-24. Scope: design 0x07 COMPUTE and 0x08 ATTEND for the SidecarProbe wire
protocol, the economics table that decides what is worth shipping, and complete
implementation sources for 0x07 (phone + host). Nothing here touches the repo;
sources mirror repo paths under this folder.

## 1. cmd 0x07 COMPUTE — wire format

Same envelope as every other command: `1 byte cmd + u32be length`, where length
is the byte count of the body that follows.

Byte-order rule (new, and deliberate): **control fields are big-endian like the
rest of the protocol; bulk matrix payloads are little-endian IEEE 754 half,
tightly packed, row-major** — both ends are little-endian ARM, and a 100 MB
byteswap on a phone would be pure waste. The asymmetry is the point.

```
host -> phone
  0x07
  u32be  length            = 12 + 2·M·K + 2·K·N
  u32be  M                 rows of A and C
  u32be  K                 cols of A, rows of B
  u32be  N                 cols of B and C
  fp16   A[M][K]           row-major, little-endian, tightly packed
  fp16   B[K][N]           row-major, little-endian, tightly packed

phone -> host
  u64be  gpuNs             GPU time measured phone-side (MTLCommandBuffer
                           gpuEndTime - gpuStartTime), the honest kernel cost
  fp16   C[M][N]           row-major, little-endian; C = A·B
```

Lengths are fully determined by the dims: the phone validates
`length == 12 + 2(MK + KN)` and drops the connection on a mismatch — same
fail-fast posture as the existing commands. Largest frame in the bench matrix
(4096³) is 67.1 MB up, 33.6 MB down, comfortably inside u32.

On the phone, the multiply is `MPSMatrixMultiplication` over `.float16`
matrices in `storageModeShared` buffers (unified memory — no blit, the wire
bytes land where the GPU reads them). `gpuNs` is the device-timestamped GPU
interval, not wall clock, so the host can separate kernel cost from link cost
with one round trip.

## 2. The economics table — this is the business case

Square matmul, M = K = N. FLOPs = 2N³. Wire bytes = A + B up, C down
= 6N²·2/2... precisely **6N² bytes total** (fp16, 2 B/element, 3 matrices).
Arithmetic intensity of the *shipped* problem = 2N³ / 6N² = **N/3 FLOP per
byte moved**.

Phone GPU: A19-class, **~2 TFLOPS fp16 sustained (estimate — the whole point
of 0x07 is to replace this row with a measured number)**. Transfer times use
decimal Gb/s and ignore RTT (flattering to the link).

| N | FLOPs | bytes moved | FLOP/byte | phone GPU (est) | xfer @0.16 Gb/s | @1 Gb/s | @5 Gb/s | verdict |
|---|---|---|---|---|---|---|---|---|
| 512 | 0.27 GF | 1.57 MB | 171 | ~0.13 ms | 78.6 ms | 12.6 ms | 2.5 ms | **never** — link 19–600× the kernel |
| 1024 | 2.15 GF | 6.29 MB | 341 | ~1.1 ms | 314.6 ms | 50.3 ms | 10.1 ms | **never** — link 9–290× the kernel |
| 2048 | 17.2 GF | 25.2 MB | 683 | ~8.6 ms | 1258 ms | 201 ms | 40.3 ms | **no** — even wired, link 4.7× the kernel |
| 4096 | 137.4 GF | 100.7 MB | 1365 | ~68.7 ms | 5033 ms | 805 ms | 161 ms | **no** — at 5 Gb/s link is still 2.3× the kernel |

Break-even requires intensity ≥ GPU rate / link byte rate:

| link | required FLOP/byte | required N (ship both operands) |
|---|---|---|
| 0.16 Gb/s (today's Wi-Fi) | 100,000 | ~300,000 |
| 1 Gb/s | 16,000 | ~48,000 |
| 5 Gb/s | 3,200 | ~9,600 |

And break-even only *hides* the phone — it never *wins*, because the M1 Max
host does ~10 TFLOPS fp16 locally (est): it finishes the 4096³ in ~14 ms while
the first operand is still on the wire at any link speed we will ever have.

**Verdict: shipping both operands is a dead business at every size and every
plausible link.** cmd 0x07 is therefore not a workload — it is the
**calibration kernel**: one round trip measures (a) real phone GEMM FLOPS,
(b) real framed-payload goodput, (c) real per-command overhead, on the same
wire the real workload will use. Those three constants price everything below.

The only compute worth buying from the phone is compute over data that
**already lives on the phone**, where the wire carries queries and partials
instead of operands. That is 0x08.

## 3. cmd 0x06 KVPUT — the prerequisite (design)

Today's LEND (0x04) wires ballast; ATTEND needs the phone to hold *addressable*
KV pages. One command turns the lend into a store:

```
host -> phone
  0x06
  u32be  length            = 20 + 2·(2·Hkv·S·d)
  u32be  pageID            host-assigned handle
  u32be  layerID           bookkeeping only; echoed in diagnostics
  u32be  Hkv               KV heads in this page
  u32be  S                 tokens in this page
  u32be  d                 head dim
  fp16   K[Hkv][S][d]      little-endian, tightly packed
  fp16   V[Hkv][S][d]

phone -> host
  u64be  totalKvBytes      held across all pages after this call
```

`S == 0` releases `pageID`; `pageID == 0xFFFFFFFF` with `S == 0` releases all.
KV pages are write-once (the brief's strongest observation: prefix KV never
changes), so there is no update path — only put and release. Nothing persists:
pages live in app memory and die with the connection or the app, which is the
at-rest security story in one sentence.

## 4. cmd 0x08 ATTEND — the one that matters

### The math (flash-decoding partials, exact, no approximation)

The phone holds a span of S tokens of K/V for a layer. The Mac sends a query
batch. For each query head `h` with query vector `q` (GQA: query head `h`
reads stored KV head `h / (Hq/Hkv)`), over the phone's span:

```
s_i = (q · k_i) / sqrt(d)          i = 1..S
m_p = max_i s_i                     running max
l_p = Σ_i exp(s_i − m_p)            sum of exponentials, shifted
o_p = Σ_i exp(s_i − m_p) · v_i      unnormalized output, d-vector
```

The phone returns `(o_p, m_p, l_p)` per head. The Mac merges partials from
any number of disjoint spans p (its own local KV included) with the standard
log-sum-exp merge:

```
m* = max_p m_p
l* = Σ_p l_p · exp(m_p − m*)
o* = Σ_p o_p · exp(m_p − m*)
out = o* / l*
```

This is bit-honest attention: the merged result equals monolithic softmax over
the concatenated spans. Partials travel as fp32 so the merge does not eat the
fp16 mantissa.

### Wire format

One frame per decode step carries **all offloaded layers** (L sections), not
one frame per layer — at Wi-Fi RTT (~2–5 ms), per-layer round trips would cost
more than the payload. Sections are independent; the phone runs them as one
command buffer.

```
host -> phone
  0x08
  u32be  length            = 4 + Σ sections
  u32be  L                 section count
  per section:
    u32be  pageID          which stored page (defines Hkv, S, d)
    u32be  Hq              query heads
    u32be  d               head dim; must match the page, else drop
    fp16   Q[Hq][d]        little-endian, tightly packed

phone -> host
  u64be  gpuNs             GPU time for the whole frame
  per section, in order:
    fp32   o[Hq][d]        unnormalized partial output, little-endian
    fp32   m[Hq]           per-head running max
    fp32   l[Hq]           per-head sumexp
```

### Bytes per token — the win, quantified

Example shape (Qwen-class): Hq = 32, Hkv = 8, d = 128, phone span S = 32,768
tokens, 16 offloaded layers.

Per layer per decode token:
- **ATTEND**: up 12 + 32·128·2 = 8.2 KB; down 32·128·4 + 2·32·4 = 16.6 KB
  → **~25 KB**
- **full-KV fetch** (pull the span back and attend on the Mac):
  2·8·32768·128·2 = **134.2 MB**

**Ratio: ~5,400× fewer bytes.** Per token, 16 layers batched in one frame:
~400 KB → 20 ms at 0.16 Gb/s, 3.2 ms at 1 Gb/s, 0.6 ms at 5 Gb/s, plus one
RTT. The link stops being the bottleneck — which is the entire victory
condition the §2 table says matmul can never reach.

The honest new limit: the phone's own memory bandwidth. Each ATTEND reads the
whole span — 134 MB/layer → ~2.1 GB/token for 16 layers, ~25–40 ms/token at
LPDDR ~60–100 GB/s (est; 0x07's sibling measurement once ATTEND exists).
So ATTEND is not free speed: it trades **Mac RAM for phone memory bandwidth
at near-zero wire cost**. It pays when the alternative is the Mac not holding
that KV at all — evicted cold context, or a re-prefill measured in tens of
seconds. On this fleet (3×256K slots eating a 64 GB box) that is exactly the
pressure that exists.

## 5. Implementation shipped here (0x07 complete)

Repo-mirrored sources in this folder:

- `device/ios/SidecarProbe/SidecarProbe/Compute.swift` — new. `ComputeEngine`:
  MPS fp16 matmul in shared-memory buffers, GPU-timestamped.
- `device/ios/SidecarProbe/SidecarProbe/LinkServer.swift` — full updated file.
  Adds the 0x07 case, a chunked exact-length receive (bodies are tens of MB;
  the existing one-shot receive pattern caps at the transport's buffer), and
  the COMPUTE handler + reply.
- `host/linkbench/Sources/linkbench/main.swift` — full updated file. Adds
  `--matmul N`: random fp16 operands, one 0x07 round trip, prints wall time,
  phone GPU time, effective GFLOPS, link-attributed time, and a spot check of
  8 entries against an fp32 CPU reference (reports worst absolute error; fp16
  accumulation makes exact equality the wrong test).

README protocol table rows to add when this lands for real:

```
| 0x06 | KVPUT | header pageID/layer/Hkv/S/d + fp16 K,V pages; replies u64be total KV held (design) |
| 0x07 | COMPUTE | u32be M,K,N + fp16 A,B; phone GEMMs on GPU, replies u64be gpu ns + fp16 C |
| 0x08 | ATTEND | L sections of (pageID, Hq, d, fp16 Q); replies u64be gpu ns + fp32 o,m,l partials (design) |
```

Not built, by design: 0x06/0x08 phone code (their economics are argued above
but their shapes should be frozen against the real model the fleet splits,
and the KV store wants the LendEngine record machinery extended, a separate
change); any repo edit; any build or run (per task constraints — the sources
compile-in-the-head against the APIs used by the existing files, but have not
been through xcodebuild).
