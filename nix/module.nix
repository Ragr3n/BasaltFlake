{ self }:
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.basalt;
  json = pkgs.formats.json { };

  configFile =
    if cfg.configFile != null then cfg.configFile else json.generate "basalt_config.json" cfg.settings;

  port = cfg.settings.server.port or 8080;
in
{
  options.services.basalt = {
    enable = lib.mkEnableOption "Basalt, a local LLM inference server with OpenAI and Anthropic APIs";

    package = lib.mkOption {
      type = lib.types.package;
      default = self.packages.${pkgs.stdenv.hostPlatform.system}.default;
      defaultText = lib.literalExpression "basalt-flake.packages.\${system}.default";
      example = lib.literalExpression ''
        basalt-flake.packages.''${system}.default.override { models = [ "qwen4exp" ]; }
      '';
      description = ''
        The Basalt package. Override `models` to build only the models you serve (much faster
        to build) and `cudaCapability` for a GB10 / DGX Spark ("121").
      '';
    };

    settings = lib.mkOption {
      type = lib.types.submodule {
        freeformType = json.type;
        options = {
          version = lib.mkOption {
            type = lib.types.int;
            default = 2;
            description = "Config file format version.";
          };
          server = lib.mkOption {
            type = lib.types.submodule {
              freeformType = json.type;
              options = {
                host = lib.mkOption {
                  type = lib.types.str;
                  default = "127.0.0.1";
                  description = "Listen address. Don't serve `0.0.0.0` without `apiKeyFile`.";
                };
                port = lib.mkOption {
                  type = lib.types.port;
                  default = 8080;
                  description = "TCP port.";
                };
              };
            };
            default = { };
            description = "The `server` section of `basalt_config.json`.";
          };
        };
      };
      default = { };
      example = lib.literalExpression ''
        {
          models = [{
            model = "/var/lib/basalt/models/Qwen4-35B-A3B-NVFP4.basalt";
            alias = "qwen4";
            gpu = 0;
            kv = "int8";
            max-context = 8192;
          }];
          server.port = 8080;
        }
      '';
      description = ''
        Contents of `basalt_config.json`. See upstream's docs/configuration/index.md and
        docs/configuration/basalt_config.schema.json.

        The generated file lives in the Nix store, and Basalt resolves relative paths from the
        config file's directory, so model paths must be absolute. The API key can't go here:
        use `apiKeyFile`.
      '';
    };

    configFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "An existing `basalt_config.json`. When set, `settings` is ignored.";
    };

    apiKeyFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      example = "/run/secrets/basalt-api-key";
      description = ''
        A file whose first line is the API key that clients must send. It's passed to the
        service as a systemd credential, so it can be readable by root only.
      '';
    };

    extraArgs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [
        "--gpu"
        "0,1"
      ];
      description = "Extra arguments for `basalt serve`.";
    };

    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Open `settings.server.port` in the firewall.";
    };

    user = lib.mkOption {
      type = lib.types.str;
      default = "basalt";
      description = "User the server runs as. It needs read access to the model files.";
    };

    group = lib.mkOption {
      type = lib.types.str;
      default = "basalt";
      description = "Group the server runs as.";
    };

    stateDir = lib.mkOption {
      type = lib.types.path;
      default = "/var/lib/basalt";
      description = ''
        The service's home. Basalt keeps its per-model engine logs and the optional conversation
        disk tier under `~/.cache/basalt` there. It's also a sensible place for model files.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    warnings = lib.optional (!(lib.elem "nvidia" config.services.xserver.videoDrivers)) ''
      services.basalt needs the NVIDIA driver (R580 or newer). Set
      services.xserver.videoDrivers = [ "nvidia" ]; (also on headless machines) and pick a driver
      package with hardware.nvidia.package.
    '';

    users.users = lib.mkIf (cfg.user == "basalt") {
      basalt = {
        isSystemUser = true;
        group = cfg.group;
        home = cfg.stateDir;
        extraGroups = [
          "video"
          "render"
        ];
      };
    };
    users.groups = lib.mkIf (cfg.group == "basalt") { basalt = { }; };

    systemd.tmpfiles.settings."10-basalt".${cfg.stateDir}.d = {
      inherit (cfg) user group;
      mode = "0750";
    };

    networking.firewall.allowedTCPPorts = lib.mkIf cfg.openFirewall [ port ];

    systemd.services.basalt = {
      description = "Basalt LLM inference server";
      wantedBy = [ "multi-user.target" ];
      after = [ "network.target" ];

      environment = {
        HOME = cfg.stateDir;
        PYTHONUNBUFFERED = "1";
        PYTHONDONTWRITEBYTECODE = "1";
      };

      serviceConfig = {
        ExecStart = lib.escapeShellArgs (
          [
            (lib.getExe cfg.package)
            "serve"
            "--config"
            "${configFile}"
          ]
          ++ lib.optionals (cfg.apiKeyFile != null) [
            "--api-key-file"
            "%d/api-key"
          ]
          ++ cfg.extraArgs
        );
        LoadCredential = lib.optional (cfg.apiKeyFile != null) "api-key:${cfg.apiKeyFile}";

        User = cfg.user;
        Group = cfg.group;
        WorkingDirectory = cfg.stateDir;
        Restart = "on-failure";
        RestartSec = 10;
        # Loading a large pack takes a while.
        TimeoutStartSec = "15min";

        # The experts that don't fit in VRAM are mlock'ed in system RAM.
        LimitMEMLOCK = "infinity";

        # Hardening that leaves the GPU (/dev/nvidia*) reachable.
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ReadWritePaths = [ cfg.stateDir ];
        ProtectHome = "read-only";
        PrivateTmp = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectHostname = true;
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
          "AF_NETLINK"
        ];
      };
    };
  };
}
