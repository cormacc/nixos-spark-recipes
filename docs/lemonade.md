# Lemonade server on the DGX Spark (exploratory)

This repository packages Lemonade server (`lemond`) for aarch64-linux and gives a NixOS module for it. The module follows the style of [graham33/nixos-dgx-spark](https://github.com/graham33/nixos-dgx-spark) `modules/vllm.nix`, so that it can move there later. The tests below used the `spark` host of the `cormacc/dotfiles` flake, which sets `services.lemonade` with the same LAN-facing settings as its `strix` host: `0.0.0.0:13305`, an open firewall port, an `allowedOrigins` list for `spark`, `spark.internal` and `spark.local`, and `global_timeout = 3600`.

- [../pkgs/lemonade-server/default.nix](../pkgs/lemonade-server/default.nix) :: the package. It is adapted from `noamsto/nix-amd-ai` `pkgs/lemonade` (MIT), without the Tauri desktop app and the AMD-only patches.
- [../modules/lemonade.nix](../modules/lemonade.nix) :: `services.lemonade`. It runs `lemond` as a system user and gives it the CUDA `llama-server` from `pkgs.llama-cpp` through `llamacpp.cuda_bin`, so that `lemond` does not download a prebuilt engine.

## Build

The Spark is the only aarch64-linux builder available here. From the repository root on an x86_64 host, this evaluates locally and builds on the Spark, with dgx-spark's nixpkgs pin:

```shell
nix build --no-link --eval-store auto --store ssh-ng://spark.internal '.#packages.aarch64-linux.lemonade-server'
```

CAUTION: a build on the Spark shares the unified memory with the model server. On 8 December 2026 a source build of `nodejs-slim` (a build input of `pkgs.llama-cpp`, which was not in a binary cache) made the kernel OOM-kill the vLLM engine that ran then. Unload large models before a large build, or restrict the build parallelism.

## Test result (8 December 2026)

A manual run as `cormacc`, with a temporary config directory and `127.0.0.1:13306`, gave these results:

- `lemond` 2026.50.7 detected `NVIDIA GB10 (compute 12.1, sm_121)` with `nvidia-smi` on `PATH`.
- `POST /api/v1/pull` for `Qwen3-0.6B-GGUF` succeeded.
- A chat completion ran on the `cuda` backend through the Nix-built `llama-server` (llama.cpp build 12977). `nvidia-smi` showed the process on the GPU, and the generation rate was 299 tokens/s.
- `lemond` downloaded no engine binary: `$LEMONADE_CACHE_DIR/bin` stayed empty.
- The web UI at `/` returned HTTP 200.

## Deployment (8 December 2026)

The spark host runs `lemond` from the module, as the `lemonade` system user, with state in `/var/lib/lemonade`. Checks from strix:

- `GET /api/v1/health` returned 200.
- With `Origin: http://spark.local:13305` a request returned 200; with `Origin: http://evil.example` it returned 403.
- `lemond` logged `NVIDIA GB10 (compute 12.1, sm_121)`.

`lemond`'s `ctx_size` auto-tune (`-1`) resolved to 4096 on the Spark, probably because `nvidia-smi` reports the GB10 memory as `[N/A]`. The host therefore sets `settings.ctx_size = 65536` for all models, and `recipeOptions."builtin.Qwen4-35B-A3B-GGUF".ctx_size = 1048576` for Qwen4. 1048576 is the model's native window (`qwen4exp.context_length` in the GGUF) and the value that auto-tune picks on strix. With Qwen4 loaded at that size, `free -g` showed 71 GB used of 121 GB.

`lemond` on Linux uses `$STATE_DIRECTORY` as its config directory before `$XDG_CONFIG_HOME` and `$HOME`, so `config.json`, `recipe_options.json` and `user_models.json` are directly in `/var/lib/lemonade`.

## Benchmark: vLLM against Lemonade, Qwen4-35B-A3B (8 December 2026)

Client: `.tmp/llm-bench.clj` (not tracked) on strix, over the LAN, one request at a time, temperature 0. Decode is a short prompt with 512 output tokens; prefill is a 5,650-token prompt with a unique prefix and 1 output token. Three runs each, after one warm-up request. Only one server ran at a time.

| Server | Model | Decode (tok/s) | Prefill (tok/s) |
|---|---|---|---|
| vLLM container (an earlier set-up, before the prestonlogan recipe) | `sambit9238/Qwen4-35B-A3B-NVFP4` | 47.1, 47.1, 47.0 | 4,516, 5,938, 6,003 |
| Lemonade, llama.cpp CUDA | `unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_XL` | 72.2, 71.9, 72.0 | 2,125, 2,142, 2,143 |
| Lemonade, llama.cpp CUDA | the vLLM checkpoint converted to GGUF (below) | 42.5, 44.4, 44.3 | 2,266, 2,106, 1,916 |

The comparison is not like-for-like:

- llama.cpp used MTP speculative decoding (draft acceptance about 0.34 to 0.38); the vLLM container does not enable speculative decoding.
- The vLLM container runs with `--max-num-seqs 8`, prefix caching and an FP8 KV cache. The benchmark sends one request at a time, so it does not measure batched throughput, where vLLM is designed to lead.

## Benchmark: strix against spark, Qwen4-35B-A3B (8 December 2026)

Same client and method as above. The two Lemonade rows use `unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_XL` at a 1,048,576-token context; the vLLM row uses the recipe's checkpoint at a 262,144-token context.

| Host | Server | Decode (tok/s) | Prefill (tok/s) |
|---|---|---|---|
| strix | `gufo` (`Qwen4-35B-A3B-Gufo`) | 79.8, 80.4, 80.5 | 2,090, 2,882, 2,873 |
| spark | vLLM, prestonlogan recipe standard mode (`Qwen4-35B-A3B`, RadixArk NVFP4) | 99.8, 96.0, 95.2 | 4,850, 4,950, 4,989 |
| spark | llama.cpp CUDA (`Qwen4-35B-A3B-GGUF`) | 71.7, 71.5, 71.4 | 2,138, 2,143, 2,136 |

The client ran on strix, so only the spark figures include the LAN. The engines differ, and whether `gufo` uses speculative decoding was not checked, so the gap is not only the hardware.

## The vLLM NVFP4 checkpoint on llama.cpp

Lemonade's own vLLM backend supports ROCm only, so the ModelOpt checkpoint runs on Lemonade only as a GGUF. No published GGUF exists. `convert_hf_to_gguf.py` from the same llama.cpp source as `pkgs.llama-cpp` (llama.cpp build 12977) converted it in about 2 minutes, from the vLLM container's Hugging Face cache, without changes:

- The NVFP4 experts became GGUF `NVFP4` tensors (120 tensors, 18.1 GB) without re-quantisation.
- The FP8 attention projections and the per-layer n-gram embedding table stayed `F8_E4M3` (131 tensors, 21.8 GB, of which the table is 20.5 GB). The other tensors are BF16 or F32.
- The file is 44.7 GB, architecture `qwen4exp`, text model only (no vision projector).

Procedure, as root on the Spark (CPU only):

1. Build a Python environment from the system `nixpkgs` flake: `python3.withPackages (p: with p; [ torch numpy sentencepiece transformers protobuf pyyaml safetensors tqdm requests tiktoken jinja2 ])`.
2. Run `convert_hf_to_gguf.py <snapshot-dir> --outfile <file>.gguf` with `PYTHONPATH=<llama.cpp-src>/gguf-py:<llama.cpp-src>`, where `<llama.cpp-src>` is `pkgs.llama-cpp.src`. Run it under `systemd-run -p MemoryMax=64G`: the peak was 64 GB, including page cache.
3. Move the GGUF into a directory that the `lemonade` user can read, such as `/var/lib/lemonade/models/`.
4. Register it: `POST /api/v1/pull` with `{"model_name": "user.Qwen4-35B-A3B-NVFP4", "recipe": "llamacpp", "checkpoint": "/var/lib/lemonade/models/Qwen4-35B-A3B-NVFP4.gguf", "source": "local_path"}`.

The converted model answered a sanity question correctly, but its single-stream decode is slower than the 4-bit K-quant GGUF. The cause is not measured; the 21.8 GB of `F8_E4M3` tensors and the NVFP4 kernel path in llama.cpp are candidates. The converted GGUF and its registration were deleted after the benchmark. The source checkpoint stays in the vLLM container's cache, `/var/lib/vllm-qwen4/cache/huggingface` (43 GB), with the container image (`docker.io/vllm/vllm-openai`, 26.9 GB) in Podman's store.

Not tested: engines other than llama.cpp under the unit's hardening options, and concurrent requests.

## Observations for the module

- `lemond` opens a WebSocket server on port 9000 in addition to the HTTP port, and broadcasts on the RFC1918 interfaces by default (`broadcast` key).
- `lemond` did not exit within 4 s of SIGINT, which is the upstream unit's `KillSignal`. SIGTERM stopped it.
- `lemond` sets `__NV_PRIME_RENDER_OFFLOAD=1` for `llama-server`. This had no visible effect on the Spark.

## Status on spark

`services.lemonade.enable` is false on spark. The spark serves Qwen4 with `services.qwen4` (see [../README.md](../README.md)): fast mode uses about 81 GB, standard mode (the vLLM row in the table above) about 73 GB. Lemonade with Qwen4 at a 1M context used 71 GB, so it cannot keep Qwen4 loaded beside either. To use Lemonade again, set `services.lemonade.enable = true` and `services.qwen4.enable = false`. Its state, with the `UD-Q4_K_XL` GGUF, stays in `/var/lib/lemonade`.
