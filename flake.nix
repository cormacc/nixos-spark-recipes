{
  description = "NixOS packages and modules for local inference on the NVIDIA DGX Spark";

  # Only dgx-spark is an input. The modules take their packages from the
  # importing system, which on a Spark is evaluated with dgx-spark's nixpkgs.
  # The package and check outputs use that same nixpkgs pin, so that they match
  # such a host and the graham33 cache. A consumer that has its own dgx-spark
  # input can set `inputs.spark-recipes.inputs.dgx-spark.follows`.
  inputs.dgx-spark.url = "github:graham33/nixos-dgx-spark";

  outputs = { self, dgx-spark }:
    let
      inherit (dgx-spark.inputs) nixpkgs;
      inherit (nixpkgs) lib;

      # A minimal Spark host, to evaluate the modules (not to build it).
      sparkSystem = modules: lib.nixosSystem {
        system = "aarch64-linux";
        modules = [
          dgx-spark.nixosModules.dgx-spark
          {
            hardware.dgx-spark.enable = true;
            nixpkgs.overlays = [ dgx-spark.overlays.fixes ];
            boot.loader.grub.enable = false;
            fileSystems."/" = { device = "/dev/null"; fsType = "ext4"; };
            system.stateVersion = "27.05";
          }
        ] ++ modules;
      };

      evalChecks = {
        lemonade = sparkSystem [
          self.nixosModules.lemonade
          { services.lemonade.enable = true; }
        ];
        qwen4-standard = sparkSystem [
          self.nixosModules.qwen4
          { services.qwen4.enable = true; }
        ];
        qwen4-fast = sparkSystem [
          self.nixosModules.qwen4
          { services.qwen4 = { enable = true; mode = "fast"; }; }
        ];
        flashnext = sparkSystem [
          self.nixosModules.flashnext
          { services.flashnext.enable = true; }
        ];
        # Installed beside qwen4, started by hand.
        flashnext-manual = sparkSystem [
          self.nixosModules.default
          {
            services.qwen4.enable = true;
            services.flashnext = { enable = true; autoStart = false; };
          }
        ];
      };

      forSystems = lib.genAttrs [ "aarch64-linux" "x86_64-linux" ];
    in
    {
      nixosModules = {
        lemonade = ./modules/lemonade.nix;
        qwen4 = ./modules/qwen4;
        flashnext = ./modules/flashnext.nix;
        default.imports = [
          self.nixosModules.lemonade
          self.nixosModules.qwen4
          self.nixosModules.flashnext
        ];
      };

      packages.aarch64-linux =
        let
          pkgs = import nixpkgs {
            system = "aarch64-linux";
            overlays = [ dgx-spark.overlays.fixes ];
          };
        in
        rec {
          lemonade-server = pkgs.callPackage ./pkgs/lemonade-server { };
          default = lemonade-server;
        };

      # Evaluation checks: each records the drvPath of a Spark toplevel that
      # enables one module, so that `nix flake check` on either system
      # evaluates the aarch64-linux host without building it. The Spark is
      # the only aarch64-linux builder and the CUDA closure is large.
      checks = forSystems (system:
        let pkgs = nixpkgs.legacyPackages.${system};
        in lib.mapAttrs
          (name: host: pkgs.writeText "eval-${name}"
            (builtins.unsafeDiscardStringContext host.config.system.build.toplevel.drvPath))
          evalChecks);

      formatter = forSystems (system: nixpkgs.legacyPackages.${system}.nixpkgs-fmt);
    };
}
