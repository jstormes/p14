# Toolbox v0.7.8.1 / v0.8.0 on gfx1150: set `GGML_VK_MM_XL=0`

**Finding, 2026-11-11.** The newer strix-halo-llamacpp toolboxes (v0.7.8.1, v0.8.0) run
**3–5× slower at prefill** on the P14s's Radeon 890M (gfx1150) as shipped. One environment
variable fixes it, and then v0.8.0 is **+58% prefill** over the August toolbox (build 458).
**Lemonade on this machine now runs v0.8.0 with this fix.**

## Cause

The XL register-prefetch GEMM tile (halo-box/strix-llama.cpp PR #194, carried into these toolbox
releases) needs more vector registers than gfx1150 has. It spills ~179 VGPRs, and dense GEMM drops
from ~8.8 to ~0.7 TFLOPS. Reported on this exact chip (HX PRO 370 / 890M / 96 GB):
<https://github.com/halo-box/strix-llama.cpp/issues/209>. halo-box fixed it on Oct 23 (PR #210,
spill fallback). The Nathanw1014 v0.8.0 release (Oct 25) does **not** include the fix.

gfx1151 (Strix Halo, llm2) and gfx1103 (780M, llm3) have the registers, which is why llm3 measured
v0.7.8.1 as +7–27% prefill. That result does not transfer to gfx1150.

## Results

Qwen3.6-35B-A3B Q8_0 + MTP (n-max 2), 18k nonce-prefixed prompt, `-np 1 -kvu`, q8_0 KV, DPM `auto`,
`amd_iommu=off`, each arm 1 discarded warm-up + 2 measured. t/s:

| build / setting | prefill | generation |
|---|---|---|
| toolbox 458 (Aug) | 410–420 | 17.7–21.5 |
| v0.7.8.1 as shipped | ~121 | 13–15 |
| v0.8.0 as shipped | ~130 | 10–11 |
| v0.7.8.1 + `GGML_VK_MM_XL=0` | 587–590 | 17.5–20.3 |
| v0.8.0 + `MM_XL=0`, `-ub 1024` | 621–623 | 19.9–21.5 |
| **v0.8.0 + `MM_XL=0`, `-ub 2048`** | **663–689** | 17.9–19.8 |
| v0.8.0 + `MM_XL=0`, `-ub 4096` | 678–680 | 17.9–19.5 |
| production, through Lemonade `:13305` | 649–661 | 19.7–19.9 |

Generation swings 17–21 with MTP draft acceptance (50–72%). It is at parity across all fixed arms.

**No effect** (tested, kept at default):

- `GGML_VK_MMV_SPLIT_COLS=0`. halo-box #88's MTP-decode fix doesn't apply to this build.
- `--spec-draft-n-max 1`. Shorter drafts, TG slightly lower. The +25% reported on an 860M doesn't transfer.
- `GGML_VK_FA_WAVE32=1`. v0.8.0 turns it off by default, and that default is right here.
- Bundled Mesa 26.2.4 vs the old toolbox's 26.3.0-devel, and `--no-mmap` vs `-lm none`.
- llm3's full launcher (`-np 2`, `-ub 2048`, system Mesa). It runs v0.7.8.1 at 162–206 t/s here because it lacks the fix.

## Two wrong turns, recorded so they aren't repeated

1. **"Page-cache fragmentation"** (`toolbox-ab-20261111-fragmented.tsv`). Prefill fell with every
   load: 459 → 452 → 240 → 182 → 155 → 143. It looked like each GTT allocation was landing in more
   fragmented memory. It wasn't. Loads into clean memory (`dd iflag=nocache` first) gave the same
   numbers. The series simply followed build order.
2. **"The GPU isn't the bottleneck."** `GGML_VK_PERF_LOGGER` showed v0.7.8.1 at only +8% GPU time
   per prefill graph while wall time was 3× longer. `gpu_busy_percent` read 100% throughout.
   The logger under-reports the spilled kernels. Its `MUL_MAT q8_0` row did triple (218 → 658 ms),
   and that was the real signal. If a new build looks 3× slow, check `RADV_DEBUG=shaderstats` for
   spilled VGPRs first.

## Deployment (Lemonade)

- `lemonade config set llamacpp.vulkan_bin=/opt/llama/strix-toolbox-0.8.0/vulkan/llama-server`
- `/etc/systemd/system/lemond.service.d/p14-vulkan.conf` → `Environment=GGML_VK_MM_XL=0`. Use a
  drop-in, not `/etc/default/lemond`, which the package rewrites. The child inherits it through `_run`.
- Flags saved on the model with `lemonade load Qwen3.6-35B-A3B-Q8_0 --ctx-size 262144 --save-options
  --llamacpp-args "-ngl 999 --fit off --no-mmap --cache-type-k q8_0 --cache-type-v q8_0 -b 8192 -ub 2048
  -fa 1 -kvu --spec-draft-n-max 2 --spec-draft-type-k q8_0 --spec-draft-type-v q8_0 --reasoning-budget 2048
  --temp 1.0 --top-p 0.95 --top-k 20 --min-p 0.0"`. Lemonade adds `--spec-type draft-mtp` itself.
- Rollback: point `vulkan_bin` back at `/opt/llama/strix-toolbox/vulkan/llama-server`. The drop-in is
  harmless on build 458.

## Files

| file | what |
|---|---|
| `bench-toolbox.sh` | interleaved multi-build A/B, rotating order, per-load memory provenance |
| `bench-diag.sh` | one load, any env/flags. Used for every tuning arm |
| `bench-llm3.sh` | llm3's exact launcher flags on p14 |
| `cpu-sample.sh` | CPU threads + GPU busy during a prefill |
| `perfdiff.py` | per-op diff of two `GGML_VK_PERF_LOGGER` logs, split prefill/decode |
| `toolbox-ab-20261111.tsv` | 458 vs v0.7.8.1 vs v0.8.0 as shipped (round 1, clean memory) |
| `toolbox-ab-20261111-fragmented.tsv` | the aborted first run (wrong-turn 1) |
| `diag-20261111.tsv` | `-lm none`, old-driver, and profiling arms |
| `llm3-mirror-20261111.tsv` | llm3 config: v0.7.8.1 vs 458 |
| `tune-20261111.tsv` | all `MM_XL` / `-ub` / n-max / `FA_WAVE32` arms + 458 control |
