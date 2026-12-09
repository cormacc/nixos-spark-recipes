# Qwen4 server, standard mode: prestonlogan/Qwen4-35B-Single-DGX-Spark
# (vLLM, RadixArk NVFP4 checkpoint, DFlash2 speculative decoding, online
# NVFP4/FP8 weight quantisation, Marlin MoE) under Podman. Active when
# services.qwen4.mode is "standard". Measured on a DGX Spark on 8-9 December
# 2026 with the recipe's bench: 103.9 tok/s on agent turns and 119.1 tok/s on
# code at temperature 0, for one request; quality gate 38/38 runs without a
# loop.
#
# The recipe's tools/ directory (serve.sh maps the variables below to `vllm
# serve` flags; apply_dflash2_taps.py patches vLLM in the container for
# DFlash2) is fetched at a pinned commit and mounted read-only.
{ config, lib, pkgs, ... }:

let
  cfg = config.services.qwen4;
  pins = import ./pins.nix {
    inherit lib pkgs cfg;
    podman = config.virtualisation.podman.package;
  };
  inherit (pins) port model modelRevision drafter drafterRevision;
  inherit (cfg.standard) stateDir;
  # Inside the container, HF_HOME is /root/.cache/huggingface, which is
  # cfg.hfHome by default.
  snapshot = pins.snapshot "/root/.cache/huggingface";
  hfHomeInCache = cfg.hfHome == "${stateDir}/cache/huggingface";
in
lib.mkIf (cfg.enable && cfg.mode == "standard") {
  virtualisation.oci-containers = {
    backend = "podman";
    containers.vllm-qwen4 = pins.containerOptions // {
      entrypoint = "bash";
      cmd = [ "/tools/serve.sh" ];
      # Hugging Face downloads and the vLLM, FlashInfer and Triton compile
      # caches survive a container replacement or an image change.
      volumes = [
        "${pins.recipe}/tools:/tools:ro"
        "${stateDir}/cache:/root/.cache"
        "${stateDir}/triton:/root/.triton"
      ] ++ lib.optional (!hfHomeInCache) "${cfg.hfHome}:/root/.cache/huggingface";
      # The recipe's compose.yaml defaults. MODEL_PATH must name a cached
      # snapshot (pins.prefetch): otherwise serve.sh passes --revision before
      # the model name, which `vllm serve` rejects. The recipe caps the memory
      # utilisation at 0.68 on the GB10; vLLM then holds ~73 GB.
      environment = {
        PYTHONUNBUFFERED = "1";
        PYTHONIOENCODING = "UTF-8";
        MODEL_ID = model;
        MODEL_REVISION = modelRevision;
        MODEL_PATH = snapshot model modelRevision;
        DFLASH_MODEL_ID = drafter;
        DFLASH_MODEL_REVISION = drafterRevision;
        DFLASH_MODEL_PATH = snapshot drafter drafterRevision;
        GDN_FP8 = "0";
        SERVED_MODEL_NAME = pins.servedModelName;
        HOST = "0.0.0.0";
        PORT = toString port;
        GPU_MEMORY_UTILIZATION = "0.60";
        MAX_MODEL_LEN = "262144";
        KV_CACHE_DTYPE = "auto";
        INDEXER_KV_DTYPE = "bf16";
        # Keeps the 20.5 GB n-gram embedding table out of GPU memory. It
        # needs file-backed weights, so --safetensors-load-strategy eager
        # (used by an earlier recipe) cannot be added.
        ENGRAM_DISK_OFFLOAD = "true";
        DISABLE_FLASHINFER_AUTOTUNE = "1";
        ENABLE_PREFIX_CACHING = "1";
        MOE_BACKEND = "marlin";
        HF_HUB_OFFLINE = "0";
        VLLM_USE_RUST_FRONTEND = "1";
        VLLM_MARLIN_USE_ATOMIC_ADD = "1";
      };
    };
  };

  systemd.tmpfiles.rules = [
    "d ${stateDir}/cache 0750 root root -"
    "d ${stateDir}/triton 0750 root root -"
  ];

  systemd.services.podman-vllm-qwen4 = pins.unitOptions;
}
