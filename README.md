# basalt-flake

Nix package and NixOS module for [Basalt](https://github.com/jesdga95/basalt), a local LLM inference engine
for NVIDIA Blackwell GPUs (sm_120, or sm_121 on GB10 / DGX Spark) with OpenAI- and Anthropic-compatible APIs.

## What's here

| Output | |
|---|---|
| `packages.<system>.default` | `basalt`, `basalt-bench`, `basalt-device`, `basalt-vision`; built with CUDA 13 from nixpkgs |
| `overlays.default` | adds `pkgs.basalt` (your nixpkgs must allow unfree, for CUDA) |
| `nixosModules.default` | `services.basalt` |
| `checks.<system>.module` | evaluates the module (no CUDA build) |

Systems: `x86_64-linux`, `aarch64-linux`.

## How the package is put together

- **Layout.** Each program finds its server, data and Python by looking one directory above its own resolved path,
  so the package installs the release-archive tree to `share/basalt/` (`bin/ serve/ tools/ data/ docs/ uv.lock`)
  and links the programs into `bin/`.
- **Python.** `basalt serve` refuses to start when a package's version differs from `uv.lock`, so the server's
  environment is built from that lock with [uv2nix](https://github.com/pyproject-nix/uv2nix) and linked as
  `share/basalt/.venv`. nixpkgs' Python packages aren't used.
- **Run-time libraries.** cuBLAS and FFmpeg (for video) are loaded with `dlopen`. Their paths are added to the
  programs' RUNPATH, along with `/run/opengl-driver/lib` for the driver's `libcuda` and NVML.
- **Source.** Upstream's `main` branch, pinned by `flake.lock`. The tags up to v0.7.3 predate the `uv.lock`
  layout. To update, run `nix flake update basalt-src`.

## Building

The full build compiles CUDA kernels for every model and takes a long time. Build only the models you serve:

```nix
basalt-flake.packages.x86_64-linux.default.override {
  models = [ "qwen4exp" ];   # qwen4exp deepseek41 qwen35 qwen35moe hy4flash inkling2 ernie55 gemma4 glm5next
  # cudaCapability = "121"; # one capability; defaults to 120 on x86-64, 121 on aarch64 (GB10)
  # peerAda = true;         # an Ada card as expert peer (also: peerAmpere)
}
```

```sh
nix build .#default
./result/bin/basalt doctor
```

## NixOS

```nix
{
  inputs.basalt-flake.url = "path:/home/robin/Code/BasaltFlake";   # or wherever you keep it

  outputs = { nixpkgs, basalt-flake, ... }: {
    nixosConfigurations.myhost = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        basalt-flake.nixosModules.default
        ({ ... }: {
          # Basalt needs the NVIDIA driver, R580 or newer.
          services.xserver.videoDrivers = [ "nvidia" ];
          hardware.nvidia.open = true;
          hardware.graphics.enable = true;

          services.basalt = {
            enable = true;
            package = basalt-flake.packages.x86_64-linux.default.override { models = [ "qwen4exp" ]; };
            settings = {
              models = [{
                model = "/var/lib/basalt/models/Qwen4-35B-A3B-NVFP4.basalt";  # absolute paths only
                alias = "qwen4";
                gpu = 0;
                kv = "int8";
                max-context = 8192;
              }];
              server = { host = "0.0.0.0"; port = 8080; };
            };
            apiKeyFile = "/run/secrets/basalt-api-key";   # a string, so it doesn't land in the Nix store
            openFirewall = true;
          };
        })
      ];
    };
  };
}
```

Fetching a model into the state directory:

```sh
sudo -u basalt nix shell nixpkgs#python3Packages.huggingface-hub -c hf download \
  jesdga/Qwen4-35B-A3B-Basalt Qwen4-35B-A3B-NVFP4.basalt --local-dir /var/lib/basalt/models
```

### Options

| Option | Default | |
|---|---|---|
| `enable` | `false` | |
| `package` | this flake's package | override `models` here to cut build time |
| `settings` | `{ version = 2; server = { host = "127.0.0.1"; port = 8080; }; }` | becomes `basalt_config.json` |
| `configFile` | `null` | use your own config file; `settings` is then ignored |
| `apiKeyFile` | `null` | passed as a systemd credential to `--api-key-file` |
| `extraArgs` | `[ ]` | extra `basalt serve` arguments |
| `openFirewall` | `false` | opens `settings.server.port` |
| `user`, `group` | `basalt` | the service user is created when left at the default |
| `stateDir` | `/var/lib/basalt` | `HOME`, so engine logs and the disk tier go to `~/.cache/basalt` |

The service runs with `LimitMEMLOCK=infinity` (the engine mlocks the experts it keeps in RAM),
`TimeoutStartSec=15min` for large packs, and systemd hardening that still leaves `/dev/nvidia*` reachable.
`ProtectHome=read-only` means models kept under `/home` can be read but nothing there can be written.

## Notes

- If `nix flake lock` fails with `HTTP error 401 ... Bad credentials`, the GitHub `access-tokens` entry in your
  Nix config has expired. Renew it, or run the command with `--option access-tokens ""`.
