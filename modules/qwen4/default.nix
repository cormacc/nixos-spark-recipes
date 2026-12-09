# Qwen4-35B-A3B served with prestonlogan/Qwen4-35B-Single-DGX-Spark, as an
# OpenAI-compatible API under Podman. One option selects the server, because
# each mode holds 73-81 GB of the GB10's unified memory and both listen on
# the same port:
#
# - standard (standard.nix): vLLM, container vllm-qwen4.
# - fast (fast.nix): Hibana, container qwen4-hibana. Faster, with a small
#   quality cost; see the README.
#
# Both modes share one Hugging Face cache (hfHome) for the 44 GB checkpoint
# and the drafter, so that a change of mode does not download them again.
{ config, lib, ... }:

let
  cfg = config.services.qwen4;
in
{
  imports = [
    ./standard.nix
    ./fast.nix
  ];

  options.services.qwen4 = {
    enable = lib.mkEnableOption "the Qwen4-35B-A3B server (prestonlogan/Qwen4-35B-Single-DGX-Spark)";

    mode = lib.mkOption {
      type = lib.types.enum [ "standard" "fast" ];
      default = "standard";
      description = ''
        The server. "standard" runs vLLM. "fast" runs the Hibana engine with
        3-bit routed experts, which decodes 1.6-1.8 times faster but failed
        more quality-gate runs.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8000;
      description = "Port of the OpenAI-compatible API. The container uses host networking.";
    };

    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Open `port` in the firewall.";
    };

    servedModelName = lib.mkOption {
      type = lib.types.str;
      default = "Qwen4-35B-A3B";
      description = "Model name that the API reports and accepts.";
    };

    hfHome = lib.mkOption {
      type = lib.types.str;
      default = "${cfg.standard.stateDir}/cache/huggingface";
      defaultText = lib.literalExpression ''"''${config.services.qwen4.standard.stateDir}/cache/huggingface"'';
      description = ''
        Hugging Face cache (HF_HOME) for the model checkpoint and the
        drafter, shared by both modes. The unit downloads both into it before
        the first start (about 45 GB).
      '';
    };

    standard.stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/vllm-qwen4";
      description = "Directory for the vLLM, FlashInfer and Triton caches of the standard mode.";
    };

    fast.stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/qwen4-hibana";
      description = ''
        Directory for the fast mode: the Hibana copy and venv, the uv cache,
        the 3-bit experts (13 GB), the kernel caches and the prefix store.
      '';
    };

    fast.watchdog.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Restart the fast-mode server after two consecutive 503 responses
        from /health, checked each 30 s. Hibana answers 503 after an engine
        failure and does not exit.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.hardware.nvidia-container-toolkit.enable;
        message = "services.qwen4 needs hardware.nvidia-container-toolkit.enable for the CDI device nvidia.com/gpu=all.";
      }
    ];

    networking.firewall.allowedTCPPorts = lib.mkIf cfg.openFirewall [ cfg.port ];
  };
}
