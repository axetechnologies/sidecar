# The Memory Hunt — every door to real memory on a 12 GB iPhone 18 Pro

Scope: what one Sidecar process can genuinely hold. Ranked by honesty: a tier is only
as good as the story we can tell about where the bytes live and who can take them back.

Measured baseline (today, build 3, NO entitlements):
- 3.00 GB held via malloc+memset, 286 MB floor, physical 11.36 GB.
- That ~3.3 GB total matches Apple's long-standing *unentitled* jetsam budget, which is
  deliberately conservative and barely scales with physical RAM. The phone has 8+ GB it
  will not admit to an unentitled process.

---

## Door 1 — the entitled malloc ceiling (the honest front door)

`com.apple.developer.kernel.increased-memory-limit` raises the per-process jetsam
footprint limit. It does not change accounting; it moves the line.

Historical yields (community + our own measurements on earlier devices — all are the
*total footprint limit*, app binary + runtime overhead included, so lendable is ~300-500 MB less):

| Device RAM | Unentitled limit | Entitled limit | Entitled as % of RAM |
|-----------:|-----------------:|---------------:|---------------------:|
| 6 GB  (13/14 Pro)     | ~2.1–3.3 GB | ~3.9–4.6 GB | ~65–77% |
| 8 GB  (15/16/17 Pro)  | ~3.0–3.4 GB | ~5.5–6.2 GB | ~69–78% |
| 16 GB (M-series iPad) | ~5 GB       | ~12–13 GB   | ~75–81% |

**ENGINEERING ESTIMATE, clearly marked, for 12 GB iPhone 18 Pro: entitled footprint
limit ≈ 8–9.5 GB (65–80% of 12 GB), so LendEngine should hold ≈ 7.5–9 GB.**
Build 4 measures the truth; the persisted record is the number we publish, never this table.

`com.apple.developer.kernel.extended-virtual-addressing` does NOT raise the physical
budget. It widens the VA map (needed on arm64 iOS where unentitled VA tops out around
64 GB of usable address space). It is the enabler for Door 3 (huge mmap), and for
`maxBufferLength`-scale Metal heaps.

Caveats:
- The limit is on `phys_footprint` (dirty + compressed + IOKit-attributed), not RSS.
  memset(0xA5) defeats the compressor almost not at all — 0xA5 repeated compresses
  well. **v2 fills with per-page unique noise so compressed-memory accounting cannot
  quietly shrink what we "hold".** A page the compressor shrinks is still counted in
  footprint at... no — compressed pages count at their *compressed* size in some
  accountings and full size in phys_footprint; the honest move is incompressible fill,
  then there is no argument.
- The entitled limit is for the *foreground* process. Background drops the budget hard
  (Door 5 table).

## Door 2 — Metal buffers on unified memory (same vault, different key)

On A-series unified memory there is no "GPU RAM" to steal. `MTLBuffer` with
`.storageModeShared` is ordinary anonymous memory, attributed to our task, counted in
`phys_footprint`, **debited from the same jetsam budget as malloc.** It is not extra
memory; it is the same memory reachable by the GPU.

So why a Metal tier at all? Three real reasons:

1. **`recommendedMaxWorkingSetSize`** is the GPU-side advisory and on recent iPhones it
   reports a large fraction of physical RAM — bigger than the unentitled app limit. It
   is a *hint for GPU residency*, not a second allowance. Reporting both numbers side
   by side (ProbeModel already captures it) exposes the gap between what the GPU is
   invited to use and what jetsam lets the process keep. That gap is the pitch for the
   entitlement.
2. **`maxBufferLength`** bounds a *single* buffer (typically working-set-derived);
   multiple buffers stack until footprint hits jetsam. v2 allocates in the same 256 MB
   steps, so the two tiers are comparable bar-for-bar.
3. **Purgeability is the one genuine accounting door.** `setPurgeableState(.volatile)`
   moves a buffer onto the purgeable-volatile queue: the pages stay resident and
   readable, but the kernel may reclaim them under pressure, and **volatile pages are
   excluded from the footprint that jetsam meters.** A lender can therefore sit with
   N GB `.nonVolatile` (counted) plus M GB `.volatile` (loaned, reclaimable) and the
   volatile slice rides *above* the jetsam line — honestly, because we re-check
   `setPurgeableState(.nonVolatile) == .empty` before every use and treat `.empty` as
   "the phone took it back", not as a bug.

Honesty label for the volatile slice: **"lent until the OS wants it back"** — never
counted in the headline "held" number; reported as a separate `loanedBytes`.

## Door 3 — mmap on NAND (the phone lends storage, not RAM)

File-backed, read-mostly `mmap` of files in the app container. Clean file-backed pages
are page cache: evictable, **not charged to phys_footprint**, so the mappable total is
bounded by free NAND and VA space (extended-virtual-addressing makes 50+ GB mappings
routine), not by jetsam.

This is NOT RAM and the tier must say so. What it really is:
- **Capacity:** free disk minus safety margin. On a 256 GB-class phone, tens of GB.
- **Latency class:** resident page ≈ RAM; cold fault = NAND read, ~µs–100 µs per page,
  sequential streams at NAND speed (modern iPhone NAND ≈ 1.5–3.5 GB/s read; measure,
  don't quote — that is MmapBench's job).
- **Dirty pages are the trap:** a written `MAP_SHARED` page is dirty until flushed and
  *does* count against footprint. The lender's mmap tier is read-only after creation;
  the file is written once with `F_NOCACHE` streaming writes, then mapped `PROT_READ`.
- **Write endurance:** repeatedly rewriting tens of GB chews consumer NAND. One
  create + many reads is the contract.

Honest ceiling: "the phone will *serve* N GB at NAND speed", never "the phone *holds*
N GB". MmapBench (separate file) measures the real touch bandwidth: cold sequential,
cold random-page, and warm re-touch, so the label carries a measured number.

## Door 4 — the pressure dance (living at the edge without dying)

Jetsam is not a memory warning; it is a kill. But iOS telegraphs:

1. `os_proc_available_memory()` — the budget remaining. Poll it before every step
   (LendEngine already does) and on a 1 s heartbeat while at the edge.
2. `DispatchSource.makeMemoryPressureSource([.warning, .critical])` — system-wide
   pressure, delivered in-process. This is the one signal that arrives *before* the
   kernel starts taking volatile pages and before jetsam walks the priority bands.
3. `UIApplication.didReceiveMemoryWarningNotification` — late and coarse; treat as
   `.critical`.

The dance, encoded in LendEngine2:
- **Edge target with hysteresis:** hunt until available < `floor` (300 MB); hold.
  Re-lend only when available > `floor + 2 steps` for 3 consecutive heartbeats —
  never oscillate on noise.
- **On `.warning`:** release one malloc step (or flip one Metal buffer volatile) —
  give back *before* being asked twice; persist the record first, as ever.
- **On `.critical`:** release malloc steps until available > 2× floor; flip ALL Metal
  buffers volatile (zero-cost give-back the kernel can take page-by-page). The mmap
  tier needs nothing — its clean pages are already the kernel's to take.
- **Why this survives:** jetsam prefers processes over budget or not responding to
  pressure. A process that measurably sheds footprint within the pressure callback
  window generally outlives the sweep. The step size (256 MB) matters: cross the limit
  in one 2 GB leap and jetsam fires before any notification — the fast-crossing kill
  has no warning. Small steps + record-before-step is why the current engine's number
  survives death; v2 keeps both.
- **Background transition:** on `willResignActive`, drop to a configured background
  allowance (default: release everything but the record). The entitled budget does not
  follow you into the background.

## Door 5 — the honest ceiling table (12 GB iPhone 18 Pro)

All GB figures are ENGINEERING ESTIMATES until build 4 reports; the persisted records are the product.

| Tier | Expected on 12 GB phone | Latency class | Survives background? | Honesty label |
|------|------------------------|---------------|----------------------|---------------|
| Entitled malloc (incompressible fill) | ~7.5–9 GB lendable (est. 65–80% footprint limit minus overhead) | RAM, ~100 ns | **No** — background budget is a fraction (order 1–2 GB); expect jetsam or pre-emptive self-release | "Real RAM, held and counted" |
| Metal `.storageModeShared`, nonvolatile | Same pool — shares the malloc budget, no extra GB | RAM (CPU+GPU coherent) | No (same budget) | "Real RAM, GPU-visible, same vault" |
| Purgeable volatile (Metal or VM_FLAGS_PURGABLE) | +1–3 GB *above* the jetsam line, reclaimable any instant | RAM while resident; gone = re-create | No; may return `.empty` even in foreground | "Loaned — OS may take it back; never in the headline number" |
| mmap, read-only, NAND-backed | Free-disk bound: tens of GB (EVA entitlement for VA room) | Warm ≈ RAM; cold = NAND, est. 1.5–3.5 GB/s seq (MmapBench measures) | Pages evicted, file persists — the only tier whose bytes outlive the process | "Storage the phone serves, not RAM it holds" |

Headline arithmetic for the pitch, kept honest: **held (malloc+Metal nonvolatile) +
loaned (volatile) + served (mmap)** — three numbers, never summed into one.

---

## What build 4 must answer
1. Entitled `os_proc_available_memory()` at launch (the new budget).
2. LendEngine record with incompressible fill (the real held ceiling).
3. Volatile overshoot: how many GB volatile survive 60 s at the malloc edge.
4. MmapBench: cold sequential GB/s, cold random µs/page, warm GB/s.
