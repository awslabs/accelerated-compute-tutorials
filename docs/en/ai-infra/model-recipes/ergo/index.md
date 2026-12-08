---
title: Amazon Ergo Overview
description: Amazon Ergo (1.1T MoE open-weights model) architecture, checkpoints, KV cache sizing, what fits on each instance, and per-hardware serving recipes
draft: true
tags:
  - inference
  - open-weight-models
---

# Amazon Ergo Overview

[Amazon Ergo](https://aws.amazon.com/products/ergo/) is a 1.1T-parameter MoE open-weights model for software engineering and agentic workflows. This page covers the model facts and memory sizing that apply on any hardware. For commands and measurements, see the per-hardware recipes.

## What matters for self-hosting

- **Large, but fits on one node.** It has 1.1T total parameters, but the default checkpoint is MXFP4 (626 GB), so a single 8-GPU node can serve it. Each token activates 55B parameters.
- **Small KV cache for its context length.** 48 of its 64 layers use sliding-window attention over the last 512 tokens, so a 1M-token sequence needs only about 32 GiB of FP8 KV (section 2).
- **Built for coding and agentic work.** It always reasons, and vLLM and SGLang ship dedicated reasoning and tool-call parsers for it.
- **Released with a speculative decoding model (DSpark).** On coding tasks, it makes single-user decode about 3.5× faster.
- **License allows commercial use, fine-tuning, and redistribution.** Check the [license text](https://huggingface.co/Amazon-FMR/Ergo/blob/main/LICENSE.md) for conditions.

## Recipes by hardware

<div class="grid cards" markdown>

-   :material-expansion-card:{ .lg .middle } **P6-B200**

    ---

    Single-node vLLM and SGLang serving. 15.04M KV tokens with MXFP4 + DSpark. Covers performance and accuracy plus a 4-hour soak, prefix cache, and mixed long/short load.

    [:octicons-arrow-right-24: View recipe](p6-b200.md)

-   :material-expansion-card-variant:{ .lg .middle } **P6-B300**

    ---

    Single-node vLLM and SGLang serving. 36.40M KV tokens, about 2.4× P6-B200, and MXFP8 runs with default settings. Covers MXFP4 vs MXFP8 and performance compared with P6-B200.

    [:octicons-arrow-right-24: View recipe](p6-b300.md)

</div>

---

## 1. Model Summary

| Item | Details |
|---|---|
| Architecture | MoE Transformer, 1.1T total parameters, 55B active per token |
| Experts | 256 routed experts (top-8 per token) + 1 shared expert |
| Layers / hidden | 64 layers / 8192 |
| Attention | GQA (64 query heads, 8 KV heads, head_dim 128). **3 of every 4 layers use a 512-token sliding window; 1 is global** |
| Context | Up to 1,048,576 input tokens, up to 131,072 output tokens |
| Reasoning | Always reasons. API responses separate `reasoning_content` from `content` |
| Sampling (model card) | `temperature=1.0`, `top_p=0.99` |
| License | Amazon Ergo Open-Weights License (commercial use, fine-tuning, and redistribution allowed — check the [license text](https://huggingface.co/Amazon-FMR/Ergo/blob/main/LICENSE.md) for conditions) |

### Checkpoints

| Repository | Expert weight precision | Size | Use |
|---|---|---|---|
| `Amazon-FMR/Ergo` | MXFP4 (default) | 626 GB | **Default for serving** |
| `Amazon-FMR/Ergo-mxfp8` | MXFP8 | 1.17 TB | Higher precision |
| `Amazon-FMR/Ergo-bf16` | BF16 | 2.22 TB | Fine-tuning (does not fit on one node) |
| `Amazon-FMR/Ergo-dspark` | BF16 (draft model) | 6 GB | DSpark speculative decoding |

!!! note "What is DSpark?"
    DSpark is the speculative decoding method released with Ergo.

    - A small draft model guesses several upcoming tokens at once (8 by default).
    - The main model verifies them in a single pass and keeps the ones that match.
    - Because of the verification step, the output distribution is designed to match the main model alone. Only speed changes.

    We saw no accuracy difference in our P6-B200 measurements ([P6-B200 recipe](p6-b200.md), section 7.2).

---

## 2. KV Cache Sizing

Only 16 of the 64 layers use global attention over all tokens. The other 48 keep just the most recent 512 tokens, so the KV cache per token is small.

| Item | Calculation | BF16 KV | FP8 KV |
|---|---|---|---|
| KV per token (whole node) | 16 layers × 2 (K,V) × 8 heads × 128 × bytes | 64 KiB | 32 KiB |
| One 1M-token sequence (whole node) | | ~64 GiB | ~32 GiB |
| Sliding-window layers (fixed per sequence) | 48 × 512 × 4 KiB | ~96 MiB | ~48 MiB |

Both vLLM and SGLang support hybrid KV allocation, which handles sliding-window layers separately, so they allocate KV as calculated above.

---

## 3. What Fits on One Node (8 GPUs)

| Instance | GPU HBM | MXFP4 (626 GB) | MXFP8 (1.17 TB) | BF16 (2.22 TB) |
|---|---|---|---|---|
| **[p6-b200.48xlarge](p6-b200.md)** | 1,440 GB | ✅ Boots with default settings, 15.04M KV tokens | ⚠️ Boots only with a reduced batch, 1.53M KV tokens | ❌ |
| **[p6-b300.48xlarge](p6-b300.md)** | 2,304 GB | ✅ Boots with default settings, 36.40M KV tokens | ✅ Boots with default settings, 21.38M KV tokens | ❌ |
| p5en.48xlarge (H200) | 1,128 GB | vLLM recipe has a preset (not validated). SGLang requires Blackwell or newer for MXFP4/MXFP8 | ❌ | ❌ |

KV token counts are for vLLM + DSpark + FP8 KV. For measured memory and performance by configuration, see the per-hardware recipes.
