{
  lib,
  cudaPackages,
  cmake,
  ninja,
  autoAddDriverRunpath,
  ffmpeg-headless,

  src,
  version,
  # The server's virtualenv (built from upstream's uv.lock), linked in as <root>/.venv.
  pythonEnv,

  # Which models to compile: "all", or a list of architecture ids from cmake/models.cmake
  # (qwen4exp deepseek41 qwen35 qwen35moe hy4flash inkling2 ernie55 gemma4 glm5next).
  # Fewer models build much faster.
  models ? "all",
  # One compute capability: "120" (discrete Blackwell) or "121" (DGX Spark / GB10). null = upstream's
  # default for the platform (120 on x86-64, 121 on Arm64).
  cudaCapability ? null,
  # Peer-tier kernels for an older second card (Ada sm_89 / Ampere sm_86, sm_80). They add build time.
  peerAda ? false,
  peerAmpere ? false,
}:

let
  inherit (cudaPackages) backendStdenv;
  modelsFlag = if lib.isList models then lib.concatStringsSep ";" models else models;

  # Loaded with dlopen at run time, never linked, so they go on the RUNPATH after fixup
  # (fixup's --shrink-rpath would drop them as unused).
  runtimeLibs = [
    (lib.getLib cudaPackages.libcublas) # libcublas.so.13, libcublasLt.so.13
    (lib.getLib ffmpeg-headless) # video input (libavformat & co.)
  ];
in
backendStdenv.mkDerivation {
  pname = "basalt";
  inherit version src;

  nativeBuildInputs = [
    cmake
    ninja
    cudaPackages.cuda_nvcc
    # Adds /run/opengl-driver/lib so the static CUDA runtime finds libcuda.so.1 and NVML.
    autoAddDriverRunpath
  ];

  buildInputs = with cudaPackages; [
    cuda_cudart
    cuda_cccl
    cuda_nvtx
    libcublas
  ];

  cmakeFlags = [
    (lib.cmakeFeature "CMAKE_BUILD_TYPE" "Release")
    (lib.cmakeFeature "BASALT_MODELS" modelsFlag)
    # The venv comes from Nix (uv2nix), not from `uv sync` at build time.
    (lib.cmakeBool "BASALT_PYTHON_ENV" false)
    # A RUNPATH to the build's toolkit folder: replaced below with the exact library paths.
    (lib.cmakeBool "BASALT_CUDA_RUNPATH" false)
    (lib.cmakeBool "PEER_ADA" peerAda)
    (lib.cmakeBool "PEER_AMPERE" peerAmpere)
    (lib.cmakeBool "BUILD_TESTING" false)
  ]
  ++ lib.optional (cudaCapability != null) (lib.cmakeFeature "CMAKE_CUDA_ARCHITECTURES" cudaCapability);

  # The programs are written to <source>/bin, not the build folder.
  installPhase = ''
    runHook preInstall

    cd ..
    root=$out/share/basalt
    mkdir -p $root $out/bin

    # The tree of a release archive: each program finds serve/, tools/, data/, docs/, uv.lock and .venv
    # in the directory above its own (resolved) path.
    cp -r bin serve tools data docs pyproject.toml uv.lock LICENSE THIRD_PARTY_LICENSES $root/
    ln -s ${pythonEnv} $root/.venv

    for p in $root/bin/*; do
      ln -s "$p" "$out/bin/$(basename "$p")"
    done

    runHook postInstall
  '';

  postFixup = ''
    for p in $out/share/basalt/bin/*; do
      patchelf --add-rpath ${lib.makeLibraryPath runtimeLibs} "$p"
    done
  '';

  passthru = {
    inherit pythonEnv;
  };

  meta = {
    description = "Local inference engine for large language models on NVIDIA Blackwell GPUs, with OpenAI and Anthropic APIs";
    homepage = "https://github.com/jesdga95/basalt";
    license = lib.licenses.mit;
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
    mainProgram = "basalt";
  };
}
