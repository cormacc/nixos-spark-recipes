# nixos-spark-recipes

NixOS packages and modules for local inference on the NVIDIA DGX Spark (GB10, aarch64-linux).

This is a personal playground, building on top of the excellent [graham33/nixos-dgx-spark](https://github.com/graham33/nixos-dgx-spark), whose host module these modules expect.

Currently it includes a package for [lemonade server](https://lemonade-server.ai/), and flake-based services for the following models:
- Qwen4-35B-A3B :: Two optimised recipes published by Preston Logan [here](https://github.com/prestonlogan/Qwen4-35B-Single-DGX-Spark)
- Qwen3.8-Flash-Next :: Another optimised recipe published by Preston Logan [here](https://github.com/prestonlogan/Qwen3.8-Flash-Next-Single-DGX-Spark-Ultrafast)

## AI usage disclaimer

(Pretty self-evidently) this is mostly developed by robot. This preamble was written by a human, and the remaining content by the robot.

## Outputs

- `nixosModules.qwen4` :: `services.qwen4`. Qwen4-35B-A3B from [prestonlogan/Qwen4-35B-Single-DGX-Spark](https://github.com/prestonlogan/Qwen4-35B-Single-DGX-Spark) under Podman, as an OpenAI-compatible API. `mode` selects the server: `"standard"` (vLLM) or `"fast"` (Hibana).
- `nixosModules.lemonade` :: `services.lemonade`. Lemonade server (`lemond`) with a Nix-built CUDA `llama-server` as its llama.cpp engine. See [docs/lemonade.md](docs/lemonade.md).
- `nixosModules.flashnext` :: `services.flashnext`. Qwen3.8-Flash-Next from [prestonlogan/Qwen3.8-Flash-Next-Single-DGX-Spark-Ultrafast](https://github.com/prestonlogan/Qwen3.8-Flash-Next-Single-DGX-Spark-Ultrafast) on the patched Hibana engine under Podman, as an OpenAI- and Anthropic-compatible API with image input.
- `nixosModules.default` :: all three modules.
- `packages.aarch64-linux.lemonade-server` :: the `lemond` package, from dgx-spark's nixpkgs pin.
- `checks.<system>.{lemonade,qwen4-standard,qwen4-fast,flashnext,flashnext-manual}` :: evaluation checks. Each evaluates a minimal Spark host and does not build it. `flashnext-manual` enables `services.flashnext` with `autoStart = false` beside `services.qwen4`; the others enable one module.

## Use

The modules take their packages from the importing system. Evaluate the host with dgx-spark's nixpkgs (`inputs.dgx-spark.inputs.nixpkgs.lib.nixosSystem`) and enable `hardware.dgx-spark`, which supplies the NVIDIA driver, CUDA, Podman and the CDI device that the containers use.

```nix
{
  inputs = {
    dgx-spark.url = "github:graham33/nixos-dgx-spark";
    spark-recipes = {
      url = "github:cormacc/nixos-spark-recipes";
      inputs.dgx-spark.follows = "dgx-spark";
    };
  };
}
```

```nix
{
  imports = [ inputs.spark-recipes.nixosModules.default ];

  services.qwen4 = {
    enable = true;
    mode = "fast";
    openFirewall = true;
  };
}
```

Do not enable `services.lemonade` with a Qwen4 model loaded beside `services.qwen4`: each holds 70-81 GB of the 121 GB of unified memory. For the same reason, `services.flashnext` and `services.qwen4` can both be enabled only with `services.flashnext.autoStart = false`; an assertion enforces this. Stop `podman-qwen4-hibana` (or `podman-vllm-qwen4`) before you start `podman-flashnext-hibana`.

## Qwen4 modes

Both modes use the RadixArk NVFP4 checkpoint and the DFlash2 drafter at pinned revisions, the recipe's `tools/` directory at v1.7.0, and the `vllm/vllm-openai` image by digest. They share one Hugging Face cache (`hfHome`, default `/var/lib/vllm-qwen4/cache/huggingface`). Before the first start the unit downloads the checkpoint and the drafter into it (about 45 GB), so the first start takes a long time; the fast mode also downloads its 3-bit experts (13 GB) and builds its CUDA kernels.

| Mode | Container and unit | State | Memory used |
|---|---|---|---|
| `standard` | `vllm-qwen4`, `podman-vllm-qwen4` | `/var/lib/vllm-qwen4` | about 73 GB |
| `fast` | `qwen4-hibana`, `podman-qwen4-hibana` | `/var/lib/qwen4-hibana` | about 81 GB |

Measured on one Spark on 8-9 December 2026 with the recipe's bench, one request at a time (tok/s):

| Workload | fast | standard |
|---|---|---|
| Agent turns | 171.2 | 103.9 |
| Code, temperature 0 | 213.6 | 119.1 |
| Prose, temperature 0 | 134.9 | 98.2 |

Quality gate: the standard mode passed all 38 runs without a loop. The fast mode failed one code task (`rle_codec`, 3 of 4, in both runs) and looped once in 38 list-copy runs. In one of two gate runs the Hibana engine failed (`KeyError` in `hibana/proposers/draft_pages.py`) and then answered `/health` with 503 without exiting. The `fast.watchdog` timer restarts the unit after two consecutive 503 responses.

## Qwen3.8-Flash-Next

`services.flashnext` runs the recipe at v1.4.0 as its `compose.yaml` does, with Podman in place of Docker Compose:

1. `flashnext-prepare.service` builds the engine image from the recipe's `Dockerfile` (Hibana `d474b74` plus the recipe's 16 patches, on `nvidia/cuda:13.0.0-devel` by digest). The tag `localhost/flashnext-hibana:<recipe commit>` carries the recipe pin, so the build runs again only after a pin change. Images of earlier pins stay in Podman's storage until you remove them.
2. The same unit runs the recipe's `tools/download.sh`: the NVFP4 checkpoint (135 GB), the 3-bit copies (51 GB) and, with `tuning = "v1.1"` or `"v1.1-exact"`, the distilled draft head (1.2 GB). It resumes a partial download, and the recipe states that it is a no-op once the files are present.
3. `podman-flashnext-hibana.service` requires the prepare unit, then runs `tools/serve.sh` with the options as its environment. The first start builds the GB10 kernels (about 2.5 minutes, the recipe states) into `stateDir`.

The options `profile`, `tuning`, `proposer`, `contextLength` and `vision` set the recipe's `PROFILE`, `TUNING`, `PROPOSER`, `CONTEXT` and `VISION`. `environment` passes any other setting of the recipe's Settings table to `serve.sh`. State is in `/var/lib/flashnext-hibana` (`stateDir`): about 190 GB of downloads, plus up to 100 GB for the SSD prefix-cache tier (`SSD_GIB`). The `watchdog` timer restarts the unit after two consecutive 503 responses from `/health`, in place of the recipe's Docker healthcheck.

## Licences

This repository is MIT-licensed (see [LICENSE](LICENSE)). `pkgs/lemonade-server` is adapted from [noamsto/nix-amd-ai](https://github.com/noamsto/nix-amd-ai) `pkgs/lemonade` (MIT, Copyright (c) 2026 Noam Stolero).

The modules fetch the `tools/` directory of [prestonlogan/Qwen4-35B-Single-DGX-Spark](https://github.com/prestonlogan/Qwen4-35B-Single-DGX-Spark) and the Hibana source of [prestonlogan/hibana](https://github.com/prestonlogan/hibana) (Apache-2.0, a fork of sharar-project/hibana) at pinned commits with `fetchFromGitHub`. This repository holds no copy of either. The recipe repository has no licence file at the pinned commit, so its terms of use are not known; a contribution upstream waits for that answer.

`services.flashnext` fetches [prestonlogan/Qwen3.8-Flash-Next-Single-DGX-Spark-Ultrafast](https://github.com/prestonlogan/Qwen3.8-Flash-Next-Single-DGX-Spark-Ultrafast) at v1.4.0 (MIT; its Hibana patches are Apache-2.0, see its `NOTICE`) and builds its image from that source. The model weights carry their own licences; the distilled draft head is under the Qwen Community License 1.0.

## Development

```shell
nix flake check
```

The checks evaluate aarch64-linux hosts on any system. To build the package, use an aarch64-linux builder, for example the Spark itself: `nix build '.#lemonade-server' --eval-store auto --store ssh-ng://spark.internal`.
