# Qwen4 server, fast mode: prestonlogan/Qwen4-35B-Single-DGX-Spark "fast
# mode" (the Hibana engine from the fork prestonlogan/hibana, 3-bit routed
# experts, DFlash2 plus n-gram drafts, NVFP4 trunk and KV cache) under Podman,
# in the same image as the standard mode. Active when services.qwen4.mode is
# "fast".
#
# Measured on a DGX Spark on 9 December 2026 with the recipe's bench, against
# the standard mode: 171.2 vs 103.9 tok/s on agent turns, 213.6 vs 119.1
# tok/s on code at temperature 0. The quality gate matched the standard mode
# except one code task (3/4, failed in both runs) and one list-copy loop in
# 38 runs. In one of two gate runs the engine failed (KeyError in
# hibana/proposers/draft_pages.py) and then answered /health with 503 without
# exiting; the watchdog below restarts it (services.qwen4.fast.watchdog).
#
# Hibana builds its CUDA kernels on first start (a few minutes) and resolves
# its Python dependencies with `uv sync --frozen` from the pinned uv.lock.
{ config, lib, pkgs, ... }:

let
  cfg = config.services.qwen4;
  pins = import ./pins.nix {
    inherit lib pkgs cfg;
    podman = config.virtualisation.podman.package;
  };
  inherit (pins) port;
  inherit (cfg.fast) stateDir;
  unit = "podman-qwen4-hibana";

  hibana = pkgs.fetchFromGitHub {
    owner = "prestonlogan";
    repo = "hibana";
    rev = "88815b3031fef63753ea90bbd240adfd7f7e2506";
    hash = "sha256-Xmnmn5EPe9/VwhsW8THNr4ltM0nra2GVrQGMVijAAb8=";
  };

  w3 = "prestonlogan/Qwen4-35B-A3B-Experts-W3-GPTQ-Hibana";
  w3Revision = "4c786e3ed901beeb9f6b9c5f6fcf13f19f45fb68";

  # Runs in the container as its entrypoint. Mirrors the recipe's
  # tools/fast-mode.sh steps 1, 2 and 4, with two changes for the vLLM image.
  run = pkgs.writeText "qwen4-hibana-run.sh" ''
    set -euo pipefail
    export HOME=/state
    export UV_CACHE_DIR=/state/.cache/uv

    # Hibana and uv write into the project directory (.venv, build files), so
    # work on a writable copy of the read-only source.
    src=/state/hibana
    if [ "$(cat "$src/.nix-source" 2>/dev/null)" != "${hibana}" ]; then
      rm -rf "$src"
      cp -r /src "$src"
      chmod -R u+w "$src"
      echo "${hibana}" > "$src/.nix-source"
    fi
    (cd "$src" && uv sync --frozen --quiet)

    # The image sets TORCH_CUDA_ARCH_LIST to 7.5-12.0; Hibana's kernels need
    # sm_80 or later, and the GB10 is 12.1. Unset, torch targets the GPU.
    unset TORCH_CUDA_ARCH_LIST

    # The image is a runtime image: it lacks CUDA headers such as cusparse.h
    # that torch's extension headers include. Link only the missing ones from
    # the venv's nvidia/cu13 wheel, so that nvcc 13.2 keeps its own headers.
    inc=/state/extra-include
    rm -rf "$inc"; mkdir -p "$inc"
    for v in "$src"/.venv/lib/python3*/site-packages/nvidia/cu13/include; do
      for f in "$v"/*; do
        [ -e "/usr/local/cuda/include/$(basename "$f")" ] || ln -s "$f" "$inc/"
      done
    done
    export CPATH=$inc''${CPATH:+:$CPATH}

    w3_dir=/state/w3-${w3Revision}
    if [ "$(cat "$w3_dir/.revision" 2>/dev/null)" != "${w3Revision}" ] || [ ! -f "$w3_dir/manifest.json" ]; then
      uvx --from 'huggingface_hub[hf_xet]' hf download ${w3} \
        --revision ${w3Revision} --local-dir "$w3_dir" >/dev/null
      [ -f "$w3_dir/manifest.json" ]
      echo ${w3Revision} > "$w3_dir/.revision"
    fi

    export HF_HOME=/hf
    export HIBANA_CONFIG_FILE=/tools/hibana-fast.env
    export HIBANA_W3_CHECKPOINT="$w3_dir"
    export HIBANA_MODEL_ALIAS=${pins.servedModelName}
    export TRITON_CACHE_DIR=/state/triton
    mkdir -p "$TRITON_CACHE_DIR"
    cd "$src"
    exec uv run --frozen hibana serve qwen4 --host 0.0.0.0 --port ${toString port}
  '';

  # Hibana answers /health with 503 once its engine has failed, and keeps
  # running; it does not listen until warm-up ends, so a 503 is never a
  # start-up state. Restart after two 503s in a row.
  watchdog = pkgs.writeShellScript "qwen4-hibana-watchdog" ''
    set -u
    flag=/run/qwen4-hibana-watchdog.503
    code=$(${lib.getExe pkgs.curl} -s -m 10 -o /dev/null -w '%{http_code}' http://127.0.0.1:${toString port}/health)
    if [ "$code" = 503 ]; then
      if [ -e "$flag" ]; then
        rm -f "$flag"
        echo "qwen4-hibana: /health returned 503 twice; restarting ${unit}"
        systemctl restart ${unit}.service
      else
        touch "$flag"
      fi
    else
      rm -f "$flag"
    fi
  '';
in
lib.mkIf (cfg.enable && cfg.mode == "fast") {
  virtualisation.oci-containers = {
    backend = "podman";
    containers.qwen4-hibana = pins.containerOptions // {
      entrypoint = "bash";
      cmd = [ "/run.sh" ];
      volumes = [
        "${run}:/run.sh:ro"
        "${hibana}:/src:ro"
        "${pins.recipe}/tools:/tools:ro"
        # The RadixArk checkpoint and DFlash2 drafter, shared with the
        # standard mode.
        "${pins.hfHome}:/hf"
        # The Hibana copy and venv, the uv cache, the 3-bit experts (13 GB),
        # the kernel caches and Hibana's prefix store on disk.
        "${stateDir}:/state"
      ];
    };
  };

  systemd.tmpfiles.rules = [ "d ${stateDir} 0750 root root -" ];

  systemd.services.${unit} = pins.unitOptions;

  systemd.services.qwen4-hibana-watchdog = lib.mkIf cfg.fast.watchdog.enable {
    description = "Restart the Qwen4 Hibana server when its engine has failed";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = watchdog;
    };
  };
  systemd.timers.qwen4-hibana-watchdog = lib.mkIf cfg.fast.watchdog.enable {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "5min";
      OnUnitActiveSec = "30s";
    };
  };
}
