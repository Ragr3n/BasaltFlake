{
  description = "Nix package and NixOS module for Basalt, a local LLM inference engine for NVIDIA Blackwell GPUs";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    # Upstream source: the main branch, pinned to a commit by flake.lock. `nix flake update basalt-src`
    # moves to the newest commit. (Tags up to v0.7.3 predate the uv.lock layout this flake builds.)
    basalt-src = {
      url = "github:jesdga95/basalt";
      flake = false;
    };

    # The server's Python environment is built from upstream's uv.lock: `basalt serve` refuses to start
    # when an installed package's version differs from the lock, so nixpkgs' own Python packages won't do.
    pyproject-nix = {
      url = "github:pyproject-nix/pyproject.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    uv2nix = {
      url = "github:pyproject-nix/uv2nix";
      inputs.pyproject-nix.follows = "pyproject-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    pyproject-build-systems = {
      url = "github:pyproject-nix/build-system-pkgs";
      inputs.pyproject-nix.follows = "pyproject-nix";
      inputs.uv2nix.follows = "uv2nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      basalt-src,
      pyproject-nix,
      uv2nix,
      pyproject-build-systems,
    }:
    let
      inherit (nixpkgs) lib;

      # Upstream builds for x86-64 (sm_120) and Arm64 (sm_121, DGX Spark / GB10).
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = f: lib.genAttrs systems (system: f system);

      # <CMakeLists.txt's version>-unstable-<commit date>, so a source bump needs no edit here.
      version =
        let
          m = builtins.match ".*project\\(basalt VERSION ([0-9.]+) .*" (
            builtins.readFile "${basalt-src}/CMakeLists.txt"
          );
          base = if m == null then "0" else builtins.head m;
          d = basalt-src.lastModifiedDate;
          date = "${builtins.substring 0 4 d}-${builtins.substring 4 2 d}-${builtins.substring 6 2 d}";
        in
        "${base}-unstable-${date}";

      # Build basalt (and its Python env) against any package set: used by `packages` and by the overlay.
      mkBasalt =
        pkgs:
        let
          workspace = uv2nix.lib.workspace.loadWorkspace { workspaceRoot = basalt-src; };
          pythonSet =
            (pkgs.callPackage pyproject-nix.build.packages { python = pkgs.python3; }).overrideScope
              (
                lib.composeManyExtensions [
                  pyproject-build-systems.overlays.wheel
                  (workspace.mkPyprojectOverlay { sourcePreference = "wheel"; })
                ]
              );
          pythonEnv = pythonSet.mkVirtualEnv "basalt-python-env" workspace.deps.default;
        in
        pkgs.callPackage ./nix/package.nix {
          src = basalt-src;
          inherit version pythonEnv;
        };

      pkgsFor =
        system:
        import nixpkgs {
          inherit system;
          # CUDA is unfree.
          config.allowUnfree = true;
        };
    in
    {
      packages = forAllSystems (
        system:
        let
          basalt = mkBasalt (pkgsFor system);
        in
        {
          inherit basalt;
          default = basalt;
        }
      );

      # For use with your own nixpkgs (which must allow unfree packages for CUDA).
      overlays.default = final: _prev: { basalt = mkBasalt final; };

      nixosModules = {
        basalt = import ./nix/module.nix { inherit self; };
        default = self.nixosModules.basalt;
      };

      # Evaluates the module and renders its unit (no GPU or CUDA build needed): `nix flake check`.
      checks = forAllSystems (
        system:
        let
          pkgs = pkgsFor system;
          eval = lib.nixosSystem {
            inherit system;
            modules = [
              self.nixosModules.default
              {
                system.stateVersion = "26.11";
                fileSystems."/" = {
                  device = "/dev/null";
                  fsType = "ext4";
                };
                boot.loader.grub.enable = false;
                services.xserver.videoDrivers = [ "nvidia" ];
                hardware.nvidia.open = true;
                nixpkgs.config.allowUnfree = true;
                services.basalt = {
                  enable = true;
                  # A stub, so the check evaluates the module without compiling the CUDA kernels.
                  package = pkgs.writeShellScriptBin "basalt" "";
                  apiKeyFile = "/run/secrets/basalt-api-key";
                  openFirewall = true;
                  settings.models = [
                    {
                      model = "/var/lib/basalt/models/Qwen4-35B-A3B-NVFP4.basalt";
                      alias = "qwen4";
                      gpu = 0;
                    }
                  ];
                };
              }
            ];
          };
        in
        {
          module = pkgs.writeText "basalt-unit" eval.config.systemd.units."basalt.service".text;
        }
      );

      formatter = forAllSystems (system: (pkgsFor system).nixfmt-rfc-style);
    };
}
