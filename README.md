# Qwen4-35B-A3B-Uncensored on one DGX Spark

Serving recipe for two uncensored NVFP4 finetunes of `Qwen/Qwen4-35B-A3B`
(35B MoE, 1M ctx, vision) on a single DGX Spark (GB10, 128 GB unified memory),
plus the optional RadixArk **DFlash2** speculative-decoding drafter.

| model key    | HuggingFace repo                                      | port | container                |
|--------------|--------------------------------------------------------|------|--------------------------|
| `heabsy`     | `heabsy/Qwen4-35B-A3B-Uncensored-NVFP4` (gated)        | 8000 | `qwen4-unc-heabsy`       |
| `benthecarman` | `benthecarman/Qwen4-35B-A3B-uncensored-NVFP4` (renamed to `spellbreak/...`, redirect works) | 8001 | `qwen4-unc-benthecarman` |
| `drafter`    | `RadixArk/Qwen4-35B-A3B-Dflash2` (SGLang-only draft)   | —    | —                        |

Weights stay in the standard HF cache (`~/.cache/huggingface/hub`) and are
mounted read-only into the container — nothing is duplicated (~47 GB each).

## Quick start

```bash
./download.sh            # idempotent: weights (already present) + docker pull
./start.sh heabsy        # vLLM + MTP=1, 1M ctx -> http://<spark>:8000/v1
./logs.sh heabsy         # follow logs
./stop.sh heabsy         # stop it
./start.sh --list        # what's downloaded / running
```

## Profiles

**`vllm` (default, proven).** `vllm/vllm-openai:qwen4`, TP=1, MTP=1
speculative decoding, `--kv-cache-dtype fp8`, `--gpu-memory-utilization 0.62`,
`--max-model-len 1048576`, `--max-num-seqs 2`, prefix caching, qwen4
reasoning + tool parsers. This mirrors the CONTEXT/NVFP4 tiers of
[tonyd2wild/Qwen4-35B-A3B-DGX-Spark](https://github.com/tonyd2wild/Qwen4-35B-A3B-DGX-Spark)
(48 tok/s single stream, 141 tok/s at 4 streams on the stock NVFP4
checkpoint; ~3.5M-token KV pool at util 0.62).

**`dflash2` (experimental).** `./start.sh heabsy --profile dflash2` runs the
model on SGLang with the RadixArk DFlash2 drafter
(`--speculative-algorithm DFLASH`, block size 8, BF16 draft KV). The drafter
reports acceptance length ~4.4-5.8 on code/math benchmarks. **Caveat:** the
SGLang build must capture Qwen4 DFlash taps (`radixark/sglang-day0-qwen4`
lineage); verify your `SGLANG_IMAGE` before relying on this profile.

## Knobs (`config.env`)

| var | default | notes |
|-----|---------|-------|
| `MAX_MODEL_LEN` | `1048576` | 1M context. **Never booted upstream** — if startup OOMs/freezes, drop to `524288` or `262144`. |
| `MAX_NUM_SEQS` | `2` | use `1` for fastest single stream |
| `GPU_MEMORY_UTILIZATION` | `0.62` | **do not raise past ~0.68**: 0.75 froze the box (GB10 freezes, it does not OOM-kill) |
| `MTP_NUM_SPECULATIVE_TOKENS` | `1` | set `0` if an uncensored finetune fails to load MTP weights; MTP=3 is slower on GB10 |
| `KV_CACHE_DTYPE` | `fp8` | NVFP4 KV fails on GB10 with the stock image |
| `HOST` | `0.0.0.0` | `127.0.0.1` for local-only |
| `PORT_HEABSY` / `PORT_BENTHECARMAN` | `8000` / `8001` | |
| `DROP_CACHES` | `true` | page-cache drop before launch (upstream: page cache nearly empties MemFree right when KV is allocated) |
| `EXTRA_VLLM_ARGS` / `EXTRA_DOCKER_ARGS` | | word-split passthrough |
| `HF_TOKEN` | | `heabsy/*` is gated; needed only if re-downloading |

## start.sh options

```
--profile vllm|dflash2   engine profile (default: vllm)
--port N                 override host port
--fg                     foreground (no daemon)
--no-wait                skip /health wait
--dry-run                print the docker command only
--list                   downloads + running containers
```

## Measured results on this Spark (gx10-1, 2026-12-23)

Prompt: "Write a detailed explanation of how speculative decoding works...", `max_tokens=300`, single stream:

| profile | engine | speed | spec-decoding | boot time |
|---|---|---|---|---|
| `vllm` (default) | vllm/vllm-openai:qwen4, MTP=1 | **48.1 tok/s** | acceptance length 1.64–1.72 | ~2 min |
| `--profile dflash2` | lmsysorg/sglang:qwen4 + RadixArk DFlash2 drafter | **42.0 tok/s** | accept len 2.1–2.8, rate 0.15–0.25 | ~8.5 min (first-run JIT) |

**Verdict: DFlash2 works but is slower than vLLM+MTP on this box** (42.0 < 48.1 tok/s),
so the vLLM profile is kept as the default. DFlash2 acceptance is below the
drafter's published AL 4.3–5.8 — likely because the `sglang:qwen4` image lacks
the finetune's chat template ("No chat template found" at boot) and is not the
exact `radixark/sglang-day0-qwen4@e5465283` build the drafter was tuned for.
Also note: at `SGLANG_MEM_FRACTION=0.6` the SGLang KV pool is 782,528 bf16
tokens (< 1M); raise the fraction or lower `MAX_MODEL_LEN` for the dflash2
profile if you need the full window there.

## Known quirks (from the upstream day-0 write-up)

- Boot takes ~2 min (stock NVFP4); a 1M-context boot may be slower.
- `--trust-remote-code` is required (custom tiktoken tokenizer); the
  "Using a slow tokenizer" warning is harmless.
- Don't use exact-echo identity prompts as health checks (the model denies
  being "Qwen 4" by name).
- Keep >10 GB free on the NVMe; in this recipe weights are read from local
  disk every boot.
- Both finetunes are multimodal (image-text-to-text); image inputs work
  through the same OpenAI-compatible endpoint.