# Lemonade server (lemond) built from source for the DGX Spark (aarch64-linux).
#
# Exploratory package. If it proves useful, the target is a PR against
# graham33/nixos-dgx-spark (as packages/lemonade/default.nix plus a module),
# so it avoids anything specific to one host.
#
# Adapted from noamsto/nix-amd-ai pkgs/lemonade (MIT, Copyright (c) 2026 Noam
# Stolero), which builds the same source for x86_64-linux only. Dropped here:
# the Tauri desktop app, the AMD-only patches (Strata recipe, TheRock ROCm
# runtime, NPU backend versions) and that flake's download-disconnect patches.
#
# lemond does not download inference engines when the config gives each one a
# path: the NixOS side sets llamacpp.cuda_bin to a Nix-built CUDA
# llama-server, because the upstream prebuilt engines are glibc binaries that
# NixOS cannot run unpatched.
{ lib
, stdenv
, fetchFromGitHub
, buildNpmPackage
, nodejs
, cmake
, ninja
, pkg-config
, python3
, nlohmann_json
, cli11
, curl
, zstd
, brotli
, httplib
, libwebsockets
, mbedtls
, openssl
, systemd
, libcap
, libdrm
, withWebApp ? true
}:

let
  version = "2026.50.7";

  src = fetchFromGitHub {
    owner = "lemonade-sdk";
    repo = "lemonade";
    rev = "v${version}";
    hash = "sha256-6agYjtAaXvQZZBP6I6/4NcOEbOfBXaBqJ4CTQanZFnc=";
  };

  # The React web UI that lemond serves. A separate derivation so that the C++
  # build never runs npm (BUILD_WEB_APP=OFF below).
  web-app = buildNpmPackage {
    pname = "lemonade-web-app";
    inherit version src nodejs;
    sourceRoot = "${src.name}/src/web-app";
    npmDepsHash = "sha256-oNxXTgyz9qgdBn1mrZj53NA3aeg97ySx5tnqDPX7f2Q=";
    npmBuildScript = "build";
    dontNpmInstall = true;
    # webpack.config.js imports the shared renderer from ../app/src/renderer.
    preBuild = ''
      test -d ../app/src/renderer || { echo "missing ../app/src/renderer" >&2; exit 1; }
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p $out
      cp -r dist/renderer/. $out/
      runHook postInstall
    '';
  };
in
stdenv.mkDerivation {
  pname = "lemonade-server";
  inherit version src;

  nativeBuildInputs = [ cmake ninja pkg-config python3 ];

  buildInputs = [
    nlohmann_json
    cli11
    curl
    zstd
    brotli
    httplib
    libwebsockets
    mbedtls
    openssl
    systemd
    libcap
    libdrm
  ];

  cmakeFlags = [
    (lib.cmakeFeature "CMAKE_BUILD_TYPE" "Release")
    (lib.cmakeBool "BUILD_WEB_APP" false)
    (lib.cmakeBool "BUILD_TAURI_APP" false)
    (lib.cmakeBool "REQUIRE_LINUX_TRAY" false)
  ];

  postPatch = ''
    # tools/version.py derives the version from git state; a tarball has no
    # .git, and .version is the script's own override.
    echo -n "${version}" > .version

    # These install(CODE ...) blocks symlink into $DESTDIR/usr/bin and
    # $DESTDIR/usr/lib/systemd/system for Debian packaging. DESTDIR is unset
    # here, so they would write to /usr, which the sandbox refuses.
    sed -i '/Create symlink in standard bin path only if not installing to/,/^endif()$/d' \
      src/cpp/cli/CMakeLists.txt
    sed -i '/Create symlinks\? in standard systemd search paths\? only if not installing to/,/^    endif()$/d' \
      CMakeLists.txt

    # The secrets.conf template installs to an absolute /etc path, which the
    # NixOS module owns. Ship it under $out instead.
    substituteInPlace CMakeLists.txt \
      --replace-fail 'DESTINATION /etc/default' 'DESTINATION share/lemonade/conf.d.example'
  '';

  # lemond looks for resources/ next to its own binary, then in
  # /opt/share/lemonade-server/resources; the symlink satisfies the first.
  postInstall = ''
    ln -s ../share/lemonade-server/resources $out/bin/resources
  '' + lib.optionalString withWebApp ''
    ln -s ${web-app} $out/share/lemonade-server/resources/web-app
  '';

  passthru = { inherit web-app; };

  meta = {
    description = "Local AI server with OpenAI-compatible API (lemond)";
    homepage = "https://github.com/lemonade-sdk/lemonade";
    license = lib.licenses.asl20;
    platforms = lib.platforms.linux;
    mainProgram = "lemond";
  };
}
