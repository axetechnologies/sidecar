# Sidecar design (v0, draft)

## Goal
Make a phone a useful co-processor for a local model on a computer, for any model whose architecture makes it pay off,
and say plainly when it does not.

## Where a phone can help, and where it cannot
- **Prefill is compute-bound.** Splitting each prompt chunk by layers and pipelining (computer: layers 1..k, phone:
  k+1..n) adds the phone's GPU compute. The cost is one activation transfer per chunk (hidden_size × chunk_tokens ×
  bytes), small next to the compute at 256+ tokens on a 10 Gb/s link.
- **Decode is memory-bandwidth-bound** and needs one hop per token if split. On a USB link the hop costs more than the
  token for most models, so the computer decodes alone — except attention over context pages the phone already holds.
- **Context memory** (KV cache) grows with conversation length. Old pages never change, so they can live on the phone,
  which then computes attention over them and returns a partial result (output, max, sum) the computer merges.

## Scanner
Reads, never guesses:
- the model: architecture, layer count and per-layer weight bytes, attention layout (full / sliding / linear-recurrent),
  KV heads and head size per layer, MoE expert structure, any embedding tables read lazily from disk;
- each device: free memory, GPU memory limit, measured matmul throughput, thermal state, power;
- the link: measured bandwidth and round-trip latency, re-measured while running.

## Adjuster
Chooses, per model and per pair of devices, among: no split · prefill split at layer k · phone-held context from token
T · both. It picks k and T from the scanned numbers with a simple cost model, verifies the choice on a short calibration
run, and keeps re-checking (thermal throttling, link drops). It writes every decision and its numbers to the log.

## Model families to support, and the expected fit (to be measured)
| Family | Expected fit | Why |
|---|---|---|
| Dense or small-MoE models where the phone can hold a meaningful share of layers (e.g. 20–30B at 4-bit) | prefill split: good; context offload: good | phone RAM holds a real fraction of the layers |
| Large MoE models (100B+ total, few B active) | prefill split: small; context offload: depends on KV size | per-layer weights are large, so the phone holds few layers; models with few full-attention layers have small KV caches |
| Hybrid attention (linear/recurrent + full) | context offload applies only to the full-attention layers; recurrent state stays on the computer | |

## Protocol (sketch)
Versioned, length-prefixed binary frames over a paired USB connection: HELLO (capabilities, versions) → PLAN (the
adjuster's assignment) → CHUNK (activations, KV rows for the phone's layers) → RESULT → ATTN_Q / ATTN_PARTIAL for
phone-held pages → HEARTBEAT. Any timeout or checksum failure returns that work to the computer.

## Proof
Each claim ships with a benchmark in `bench/`: computer alone vs computer + phone, same build, same prompts, outputs
compared by hash at temperature 0, raw rows committed.
