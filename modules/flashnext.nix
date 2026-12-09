# Qwen3.8-Flash-Next served with
# prestonlogan/Qwen3.8-Flash-Next-Single-DGX-Spark-Ultrafast: the Hibana
# engine with the recipe's 16 patches (image input, distilled MTP draft head,
# GB10 kernels), as an OpenAI- and Anthropic-compatible API under Podman.
#
# The unit follows the recipe's compose.yaml. flashnext-prepare.service builds
# the engine image from the recipe's Dockerfile and runs its download step;
# the container then runs tools/serve.sh. The image is built, not pulled,
# because the recipe publishes no image; its tag carries the recipe commit, so
# a new pin builds a new image.
{ config, lib, pkgs, ... }:

let
  cfg = config.services.flashnext;
  podman = lib.getExe config.virtualisation.podman.package;
  unit = "podman-flashnext-hibana";

  recipe = pkgs.fetchFromGitHub {
    owner = "prestonlogan";
    repo = "Qwen3.8-Flash-Next-Single-DGX-Spark-Ultrafast";
    rev = "cb6380455a368ba9d68faea9a3582fa046fa5f5d"; # v1.4.0
    hash = "sha256-r4BDtSebjvRpx0wEfEMY/CFIVooSrYBzgTl6LWdq7g0=";
  };
  image = "localhost/flashnext-hibana:${builtins.substring 0 12 recipe.rev}";

  hfDir = "${cfg.stateDir}/huggingface";
  dataDir = "${cfg.stateDir}/data";
  kernelDir = "${cfg.stateDir}/kernels";

  # compose.yaml's x-paths and x-python, shared by both steps.
  baseEnvironment = {
    HIBANA_HF_CACHE = "/hf";
    HIBANA_RESULTS = "/data";
    PYTHONUNBUFFERED = "1";
    PYTHONIOENCODING = "UTF-8";
    PROPOSER = cfg.proposer;
    TUNING = cfg.tuning;
  };

  # The Dockerfile names its base image by the short name nvidia/cuda, which
  # Podman resolves only through registries.conf. Resolve it to Docker Hub for
  # this build alone, so that the host's search list stays as it is.
  registriesConf = pkgs.writeText "flashnext-registries.conf" ''
    unqualified-search-registries = ["docker.io"]
  '';

  # Build the image when its tag is absent (about 15 minutes), then run the
  # recipe's download step: the checkpoint and 3-bit copies (about 187 GB),
  # and the draft head with TUNING=v1.1*. download.sh resumes a partial
  # download and is a no-op once the files are present.
  prepare = pkgs.writeShellScript "flashnext-prepare" ''
    set -eu
    if ! ${podman} image exists ${image}; then
      CONTAINERS_REGISTRIES_CONF=${registriesConf} ${podman} build --tag ${image} ${recipe}
    fi
    exec ${podman} run --rm --network host --entrypoint bash \
      ${lib.concatStringsSep " " (lib.mapAttrsToList (n: v: "--env ${n}=${lib.escapeShellArg v}") baseEnvironment)} \
      --volume ${recipe}/tools/download.sh:/download.sh:ro \
      --volume ${hfDir}:/hf \
      --volume ${dataDir}:/data \
      ${image} /download.sh
  '';

  # Hibana answers /health with 503 once its engine has failed, and keeps
  # running. The recipe's tools/health.sh makes the container exit from a
  # Docker healthcheck; this timer restarts the unit from the host instead,
  # as services.qwen4 does. Restart after two 503s in a row.
  watchdog = pkgs.writeShellScript "flashnext-watchdog" ''
    set -u
    flag=/run/flashnext-watchdog.503
    code=$(${lib.getExe pkgs.curl} -s -m 10 -o /dev/null -w '%{http_code}' http://127.0.0.1:${toString cfg.port}/health)
    if [ "$code" = 503 ]; then
      if [ -e "$flag" ]; then
        rm -f "$flag"
        echo "flashnext: /health returned 503 twice; restarting ${unit}"
        systemctl restart ${unit}.service
      else
        touch "$flag"
      fi
    else
      rm -f "$flag"
    fi
  '';
in
{
  options.services.flashnext = {
    enable = lib.mkEnableOption "the Qwen3.8-Flash-Next server (prestonlogan/Qwen3.8-Flash-Next-Single-DGX-Spark-Ultrafast)";

    autoStart = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Start the server at boot. Set false to install it beside another
        large model server and start ${unit}.service by hand after that
        server stops: Hibana sizes its memory pools from the free memory.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8888;
      description = "Port of the API. The container uses host networking.";
    };

    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Open `port` in the firewall.";
    };

    profile = lib.mkOption {
      type = lib.types.enum [ "fast" "exact" "throughput" ];
      default = "fast";
      description = ''
        Hibana profile (the recipe's PROFILE). "fast": 3-bit experts.
        "exact": NVFP4 experts, the only lossless profile, about a third of
        the speed. "throughput": "fast" tuned for many requests.
      '';
    };

    tuning = lib.mkOption {
      type = lib.types.enum [ "v1.1" "v1.1-exact" "stock" ];
      default = "v1.1";
      description = ''
        Speculation settings for the fast profile (the recipe's TUNING).
        "v1.1": distilled draft head, repetition guard, relaxed acceptance.
        "v1.1-exact": the same with exact acceptance. "stock": Hibana's own
        fast settings.
      '';
    };

    proposer = lib.mkOption {
      type = lib.types.enum [ "mtp" "dflash2" ];
      default = "mtp";
      description = "Draft model (the recipe's PROPOSER). The download step fetches the DFlash2 drafter only when it is selected.";
    };

    contextLength = lib.mkOption {
      type = lib.types.ints.positive;
      default = 262144;
      description = "Largest prompt plus output per request (the recipe's CONTEXT).";
    };

    vision = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Load the vision tower (0.84 GiB) and accept images.";
    };

    environment = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = { DRAFT_VOCAB = "0"; SSD_GIB = "200"; };
      description = ''
        More of the recipe's settings, as environment variables of
        tools/serve.sh: see the Settings table of the recipe's README. These
        override the values that the other options set.
      '';
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/flashnext-hibana";
      description = ''
        Directory for the Hugging Face cache (the 135 GB checkpoint), the
        recipe's data directory (the 51 GB 3-bit copies, the draft head and
        the SSD prefix-cache tier of up to SSD_GIB, default 100 GB) and the
        kernel caches.
      '';
    };

    watchdog.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Restart the server after two consecutive 503 responses from
        /health, checked each 30 s. Hibana answers 503 after an engine
        failure and does not exit.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.hardware.nvidia-container-toolkit.enable;
        message = "services.flashnext needs hardware.nvidia-container-toolkit.enable for the CDI device nvidia.com/gpu=all.";
      }
      {
        assertion = !(cfg.autoStart && (config.services.qwen4.enable or false));
        message = ''
          services.flashnext and services.qwen4 both start at boot, and each
          needs most of the unified memory. Disable one, or set
          services.flashnext.autoStart = false and start ${unit} by hand.
        '';
      }
    ];

    virtualisation.oci-containers = {
      backend = "podman";
      containers.flashnext-hibana = {
        inherit image;
        inherit (cfg) autoStart;
        # flashnext-prepare builds the image; there is no registry copy.
        pull = "never";
        entrypoint = "bash";
        cmd = [ "/serve.sh" ];
        environment = baseEnvironment // {
          HF_HUB_OFFLINE = "1";
          PROFILE = cfg.profile;
          CONTEXT = toString cfg.contextLength;
          HOST = "0.0.0.0";
          PORT = toString cfg.port;
          HIBANA_VISION = if cfg.vision then "1" else "0";
          HIBANA_LOG_REQUESTS = "1";
        } // cfg.environment;
        volumes = [
          "${recipe}/tools/serve.sh:/serve.sh:ro"
          "${hfDir}:/hf:ro"
          "${dataDir}:/data"
          # First-use GB10 kernel builds (torch extensions, FlashInfer JIT,
          # Triton), about 2.5 minutes once.
          "${kernelDir}:/root/.cache"
        ];
        # Host networking, as in the recipe: the NixOS firewall then governs
        # the port. A published port (-p) is DNATed past the INPUT chain.
        networks = [ "host" ];
        devices = [ "nvidia.com/gpu=all" ];
        extraOptions = [
          "--ipc=host"
          "--init"
          "--ulimit=memlock=-1"
          "--ulimit=stack=67108864"
          # compose.yaml's stop_grace_period, so that Hibana drains on SIGTERM.
          "--stop-timeout=60"
        ];
      };
    };

    systemd.tmpfiles.rules = map (d: "d ${d} 0750 root root -") [ cfg.stateDir hfDir dataDir kernelDir ];

    systemd.services.flashnext-prepare = {
      description = "Build the Qwen3.8-Flash-Next engine image and download its weights";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = prepare;
        # The first run builds the image and downloads about 187 GB.
        TimeoutStartSec = "infinity";
      };
    };

    # The CDI spec that `--device nvidia.com/gpu=all` resolves is generated at
    # boot.
    systemd.services.${unit} = {
      after = [ "nvidia-container-toolkit-cdi-generator.service" "flashnext-prepare.service" ];
      requires = [ "nvidia-container-toolkit-cdi-generator.service" "flashnext-prepare.service" ];
    };

    systemd.services.flashnext-watchdog = lib.mkIf cfg.watchdog.enable {
      description = "Restart the Qwen3.8-Flash-Next server when its engine has failed";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = watchdog;
      };
    };
    systemd.timers.flashnext-watchdog = lib.mkIf cfg.watchdog.enable {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "5min";
        OnUnitActiveSec = "30s";
      };
    };

    networking.firewall.allowedTCPPorts = lib.mkIf cfg.openFirewall [ cfg.port ];
  };
}
