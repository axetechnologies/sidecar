# Sidecar

Your phone rides alongside your computer and helps it run a local AI model.

Plug a recent iPhone (or Android phone) into your Mac or PC with a fast USB-C cable, open the Sidecar app, and the
model server on the computer starts handing the phone the work it is good at: part of reading long prompts, and the
oldest part of a long conversation's memory. Unplug it and everything keeps working on the computer alone.

**Status: design.** Nothing here runs yet. This README says what Sidecar will do and how we will prove it; numbers
appear only once we have measured them on real hardware, with the raw rows checked in under `bench/`.

## What it is for

| Job | Who does it | Why it helps |
|---|---|---|
| Reading a long prompt (prefill) | computer runs the first layers of each chunk, the phone the last ones, pipelined | prompt reading is compute-bound, and the phone's GPU adds compute |
| Long conversations past the computer's memory | the phone holds the oldest context pages and computes attention over them | more context without dropping to lower precision |
| Writing (decode) | the computer | writing is memory-bandwidth-bound on one machine; a cable hop per token would slow it down |

Sidecar is model-agnostic by design: a **scanner** reads the model's architecture (layers, attention layout, expert
structure, per-layer size) and both devices' free memory, compute and link speed, and an **adjuster** picks the split
that actually pays off — including "don't use the phone" when it would not. Every choice is logged with the numbers
behind it.

## Layout

```
host/       the computer side: split scheduler, scanner + adjuster, the server integration
device/     the phone apps (ios/ first; android/ next) — the phone's half of the work
protocol/   the wire format between computer and phone, versioned, with a reference test vector set
bench/      reproducible benchmarks and the raw rows of every published number
docs/       design, decisions, security model
scripts/    setup and run helpers
```

## Principles

1. **The phone is a helper, never a dependency.** No phone, slow cable, app in the background, phone too hot: the
   computer carries on alone and the log says why.
2. **Same answers.** A split run must produce the same output as the computer alone (checked by hash at temperature 0
   on every release).
3. **Measured, not claimed.** Every speed or memory number names the hardware, model, build and how it was measured.
4. **Paired, local, private.** The phone answers only the computer it was paired with over the cable; nothing is
   advertised on the network.

## Prior art

Sidecar is a new implementation written by AXe Technologies. The idea of splitting local inference between a Mac and an
iPhone was demonstrated by [Backburner](https://github.com/StayLameBro/backburner) (MIT), and the general approach of
pooling devices by [exo](https://github.com/exo-explore/exo). We studied their published designs and results; Sidecar's
code is our own.

## License

Copyright © 2026 AXe Technologies Canada. All rights reserved. See [LICENSE](LICENSE).
