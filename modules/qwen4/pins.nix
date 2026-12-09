# Pins shared by the two Qwen4 servers: the vLLM standard mode (standard.nix)
# and the Hibana fast mode (fast.nix), both from
# prestonlogan/Qwen4-35B-Single-DGX-Spark. `cfg` is config.services.qwen4.
{ lib, pkgs, podman, cfg }:

rec {
  inherit (cfg) port servedModelName hfHome;

  # vllm/vllm-openai:qwen4-arm64-cu132 by digest. Fast mode runs in it too:
  # it carries nvcc 13.2 and uv, which Hibana needs to build its kernels.
  image = "docker.io/vllm/vllm-openai@sha256:d835af2c76ac370346ada7d8e8e61152fbf0a401b03f7732be3039fb49951d67";

  # The upstream repository has no licence file; it is fetched, not copied
  # into this one.
  recipe = pkgs.fetchFromGitHub {
    owner = "prestonlogan";
    repo = "Qwen4-35B-Single-DGX-Spark";
    rev = "21c7c3ddf737ff177b3b2c6b9d38e1d24e6094e6"; # v1.7.0
    hash = "sha256-tQVs1/r1ZkukvXnSYBI9GJa5kCf2O3+5aOmUgBVcdA4=";
  };

  # Both servers run code from these repositories: pin them.
  model = "RadixArk/Qwen4-35B-A3B-NVFP4";
  modelRevision = "7d83fac3c8f038eebf69d6373e332853fb5001a7";
  drafter = "RadixArk/Qwen4-35B-A3B-Dflash2";
  drafterRevision = "cb9d9b21871526620506c9a6fb4d3f5ffff1bdc7";

  # Path of a snapshot under an HF_HOME.
  snapshot = home: repo: rev:
    "${home}/hub/models--${lib.replaceStrings [ "/" ] [ "--" ] repo}/snapshots/${rev}";

  # Download the model and drafter snapshots into hfHome if they are absent.
  prefetch = pkgs.writeShellScript "qwen4-prefetch" ''
    set -eu
    have() { [ -f "$1/config.json" ]; }
    if have ${snapshot hfHome model modelRevision} && have ${snapshot hfHome drafter drafterRevision}; then
      exit 0
    fi
    mkdir -p ${hfHome}
    ${lib.getExe podman} run --rm \
      --entrypoint python3 -v ${hfHome}:/hf -e HF_HOME=/hf ${image} -c '
    from huggingface_hub import snapshot_download as s
    s("${model}", revision="${modelRevision}")
    s("${drafter}", revision="${drafterRevision}")'
  '';

  # The recipe drops the page cache before a load: on the GB10's unified
  # memory, weight loading plus page cache has driven MemFree low enough to
  # freeze a host while MemAvailable still looked fine.
  dropCaches = pkgs.writeShellScript "qwen4-drop-caches" ''
    sync
    echo 3 > /proc/sys/vm/drop_caches
  '';

  containerOptions = {
    inherit image;
    autoStart = true;
    # Host networking, as in the recipe: the NixOS firewall then governs the
    # port. A published port (-p) is DNATed past the INPUT chain, so it would
    # be open whatever the firewall says.
    networks = [ "host" ];
    # CDI device from hardware.nvidia-container-toolkit.
    devices = [ "nvidia.com/gpu=all" ];
    extraOptions = [
      "--ipc=host"
      "--init"
      "--ulimit=memlock=-1"
      "--ulimit=stack=67108864"
    ];
  };

  # The CDI spec that `--device nvidia.com/gpu=all` resolves is generated at
  # boot. (The oci-containers module already orders the unit after
  # network-online.target for the image pull, and sets TimeoutStartSec = 0,
  # which a first download in ExecStartPre needs.)
  unitOptions = {
    after = [ "nvidia-container-toolkit-cdi-generator.service" ];
    requires = [ "nvidia-container-toolkit-cdi-generator.service" ];
    serviceConfig.ExecStartPre = [ "${prefetch}" "${dropCaches}" ];
  };
}
