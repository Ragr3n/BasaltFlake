# BasaltFlake

Nix package and NixOS module for [Basalt](https://github.com/jesdga95/basalt), a local LLM inference engine
for NVIDIA Blackwell GPUs (sm_120, or sm_121 on GB10 / DGX Spark) with OpenAI- and Anthropic-compatible APIs.

> **Status:** early. The module evaluates, and the Python environment passes Basalt's own `uv.lock` check.
> The full CUDA build and a GPU run haven't been confirmed yet. Reports are welcome.

## What's here

| Output | |
|---|---|
| `packages.<system>.default` | `basalt`, `basalt-bench`, `basalt-device`, `basalt-vision`; built with CUDA 13 from nixpkgs |
| `overlays.default` | adds `pkgs.basalt` (your nixpkgs must allow unfree, for CUDA) |
| `nixosModules.default` | `services.basalt` |
| `checks.<system>.module` | evaluates the module (no CUDA build) |

Systems: `x86_64-linux`, `aarch64-linux`. You need an NVIDIA driver of the R580 branch or newer.

## Quick try

Build every model straight from GitHub. This takes a long time; see [Choosing models](#choosing-models) for a faster build.

```sh
nix build github:Ragr3n/BasaltFlake -L
./result/bin/basalt doctor     # checks the driver, GPU, cuBLAS and Python packages
```

## Using it from your own flake

### Just the package

```nix
{
  inputs = {
    basalt.url = "github:Ragr3n/BasaltFlake";
    nixpkgs.follows = "basalt/nixpkgs";   # reuse its nixpkgs, so CUDA isn't fetched twice
  };

  outputs = { basalt, ... }:
    let
      system = "x86_64-linux";
    in {
      packages.${system}.default =
        basalt.packages.${system}.default.override { models = [ "qwen4exp" ]; };
    };
}
```

```sh
nix build -L
./result/bin/basalt doctor
```

### NixOS module

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    basalt = {
      url = "github:Ragr3n/BasaltFlake";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { nixpkgs, basalt, ... }: {
    nixosConfigurations.myhost = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        ./configuration.nix
        basalt.nixosModules.default
        ({ ... }: {
          nixpkgs.config.allowUnfree = true;              # CUDA
          services.xserver.videoDrivers = [ "nvidia" ];   # also on headless machines
          hardware.nvidia.open = true;
          hardware.graphics.enable = true;

          services.basalt = {
            enable = true;
            package = basalt.packages.x86_64-linux.default.override { models = [ "qwen4exp" ]; };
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

Fetch a model into the state directory, then start the server:

```sh
sudo nixos-rebuild switch --flake .#myhost
sudo -u basalt nix shell nixpkgs#python3Packages.huggingface-hub -c hf download \
  jesdga/Qwen4-35B-A3B-Basalt Qwen4-35B-A3B-NVFP4.basalt --local-dir /var/lib/basalt/models
sudo systemctl restart basalt
journalctl -u basalt -f        # wait for "loaded"
```

```sh
curl -s http://127.0.0.1:8080/v1/chat/completions -H 'Content-Type: application/json' \
  -H "Authorization: Bearer $(sudo cat /run/secrets/basalt-api-key)" \
  -d '{"model":"qwen4","messages":[{"role":"user","content":"Reply with the word ready."}],"max_tokens":32}'
```

If you set no `apiKeyFile`, leave out the `Authorization` header.

### Overlay

To build against your own nixpkgs instead, use the overlay. Your nixpkgs must allow unfree packages:

```nix
nixpkgs.overlays = [ basalt.overlays.default ];
services.basalt.package = pkgs.basalt.override { models = [ "qwen4exp" ]; };
```

## Choosing models

The full build compiles CUDA kernels for every model. Build only the models you serve:

```nix
basalt.packages.x86_64-linux.default.override {
  models = [ "qwen4exp" ];   # qwen4exp deepseek41 qwen35 qwen35moe hy4flash inkling2 ernie55 gemma4 glm5next
  # cudaCapability = "121"; # one capability; defaults to 120 on x86-64, 121 on aarch64 (GB10)
  # peerAda = true;         # an Ada card as expert peer (also: peerAmpere)
}
```

## Module options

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
  layout.

## Updating

```sh
nix flake update basalt-src    # in this repo: move to upstream's newest commit
nix flake update basalt        # in a flake that uses this one: pick up a new BasaltFlake commit
```

## Troubleshooting

- If `nix flake lock` fails with `HTTP error 401 ... Bad credentials`, the GitHub `access-tokens` entry in your
  Nix config has expired. Renew it, or run the command with `--option access-tokens ""`.
