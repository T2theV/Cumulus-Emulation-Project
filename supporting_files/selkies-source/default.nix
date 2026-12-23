# Build the Selkies server from source (the Rust workspace) with Nix, replacing
# the upstream pre-built glibc bundle. Tactic change directed 2026-12-22.
#
# Upstream's own bundle build (infra/bundle/build-in-image.sh) compiles only the
# server, the shell and the interposers; everything else it carries is pre-built
# in a pinned toolchain image. Here every runtime dependency comes from Nixpkgs
# instead, and the Rust workspace is compiled here.
#
# crates/selkies/build.rs embeds the web client from dist/web (built by
# scripts/ci/build-web.sh); when it is absent the build embeds an empty table and
# warns, so this derivation builds the server first and the web client is added
# separately.
{ pkgs ? import <nixpkgs> { config.allowUnfree = true; } }:

let
  version = "2.3.1";
  rev = "d671debc46e0bc513ecfd604a670ccbf2b795b3a"; # the 2.3.1 release commit
in
pkgs.rustPlatform.buildRustPackage rec {
  pname = "selkies";
  inherit version;

  src = pkgs.fetchFromGitHub {
    owner = "selkies-project";
    repo = "selkies";
    inherit rev;
    hash = "sha256-+T54UXIoqd7KVGVVzaxzVeKxzeezEkmE4UqlxOgyhsY=";
  };

  # Vendor the crates from Cargo.lock (no network at build time).
  cargoHash = "sha256-wTMLDFdEHns6efJbt5cEZozEyv3a3FYSxY/rhW+6ujc=";

  # nixpkgs' cargo setup hook (cargoUseSystemLibs, recent nixpkgs) exports
  # AWS_LC_SYS_USE_SYSTEM=1, which makes aws-lc-sys demand a system-installed
  # AWS-LC; nixpkgs ships none, so the build panics ("requires a system-installed
  # AWS-LC, but none was found"). Skip the hook so the crypto libs build from
  # source, matching the standalone build that worked on the older channel
  # nixpkgs.
  dontCargoUseSystemLibs = true;

  nativeBuildInputs = with pkgs; [
    pkg-config
    pkgconf
    clang
    libclang # LLVM environment: provides libclang.so for bindgen (codec-sys/vpx etc.)
    llvm # full LLVM toolchain available in the build environment
    nasm
    cmake
    autoconf
    automake
    libtool
    patchelf
    wrapGAppsHook3
  ];

  # bindgen (via libclang-sys) needs libclang.so. In this nixpkgs revision
  # clang/clang-unwrapped have no `lib` output; the libclang package does.
  env = {
    LIBCLANG_PATH = "${pkgs.libclang.lib}/lib";
  };

  buildInputs = with pkgs; [
    # Graphics / GPU (the reason for this rebuild: nixpkgs mesa + libgbm)
    mesa
    libgbm
    libglvnd
    pixman
    # Wayland / X11
    wayland
    wayland-protocols
    libxkbcommon
    libinput.out # smithay backend_libinput: libinput.so (-linput)
    libinput.dev # libinput.pc for pkg-config
    xorg.libX11
    xorg.libXfixes
    xorg.libXrandr
    xorg.libXrender
    xorg.libXres
    xorg.libXtst
    xorg.libXcursor
    xorg.libXext
    # Codecs (pixelflux codec-sys / va-sys / openh264)
    libvpx
    svt-av1
    dav1d
    libde265
    libva
    openh264
    libjpeg_turbo
    x264 # codec-sys x264 feature (needs >= 0.155)
    x265 # codec-sys x265 feature (needs >= 3.5); pixelflux default `gpl` enables x264+x265
    # Audio
    libpulseaudio
    alsa-lib
    # Misc
    openssl
    zstd
    eudev
  ];

  # The workspace builds the default members (selkies, selkies-rtc,
  # selkies-desktop). build.rs tolerates a missing dist/web.
  cargoBuildFlags = [ "--bin" "selkies" "--bin" "selkies-desktop" ];
  cargoTestFlags = [ "--workspace" ];
  doCheck = false;

  # Faster iteration: skip fat LTO. Set to "" for the shipping build.
  # (handled via RUSTFLAGS below)

  postPatch = ''
    # Nothing patched yet.
  '';

  # Selkies dlopen()s its display/GPU backends instead of linking them, so
  # those libraries carry no DT_NEEDED entry and never reach the runtime
  # closure or the loader search path. The compositor then aborts with
  # "display init failed: could not load libwayland-server.so" (wayland-sys
  # dlopens libwayland-server.so.0), EGL comes up as "Failed to load LibEGL"
  # (libEGL.so.1 via glvnd) and VA-API dlopens libva.so.2 / libva-drm.so.2.
  # Pinning those lib dirs into the rpath does two things at once: the loader
  # finds the libraries, and the store references pull them into the output
  # closure so buildLayeredImage's includeStorePaths ships them in the image.
  postFixup = ''
    rpath="${pkgs.wayland.out}/lib:${pkgs.libglvnd.out}/lib:${pkgs.libva.out}/lib:${pkgs.mesa}/lib"
    for bin in "$out/bin/.selkies-wrapped" "$out/bin/.selkies-desktop-wrapped"; do
      if [ -f "$bin" ]; then
        patchelf --add-rpath "$rpath" "$bin"
      fi
    done
  '';

  meta = with pkgs.lib; {
    description = "Selkies: low-latency Linux WebRTC HTML5 remote desktop / game streaming server (built from source)";
    homepage = "https://github.com/selkies-project/selkies";
    license = licenses.mpl20;
    platforms = [ "x86_64-linux" ];
  };
}