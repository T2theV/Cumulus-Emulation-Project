# Cordial overlay: open-source Roblox runtime for Linux (GPL-3.0).
# Runs Roblox's official Android x86-64 build natively -- no Wine, no
# Android emulator. Package definition mirrors upstream's flake.nix
# packages.default at tag v0.37.4 (commit 9ea94447bc7fb3e34dd9115f80e33d06a244e0e9),
# adapted to a plain nixpkgs overlay: fetchFromGitHub with recursive
# submodules instead of the flake's `self` source, and cargoLock.lockFile
# pointing at the lockfile inside the fetched tree instead of ./Cargo.lock.
final: prev: {
  cordial = prev.rustPlatform.buildRustPackage rec {
    pname = "cordial";
    version = "0.37.4";

    src = prev.fetchFromGitHub {
      owner = "luohoa97";
      repo = "cordial";
      tag = "v${version}";
      # third_party/mcpelauncher-linker (with nested bionic + core
      # submodules) and third_party/libjnivm are git submodules;
      # crates/cordial-linker-sys/build.rs panics without them.
      # fetchSubmodules is recursive; this hash covers all of them.
      fetchSubmodules = true;
      hash = "sha256-lKkqwM1Y2CB9t+FTWnbtljgSpEe7mr394nBLwZlsD8k=";
    };

    # Upstream ships a committed Cargo.lock; point cargo at the one in the
    # fetched tree rather than recomputing a cargoHash.
    cargoLock.lockFile = "${src}/Cargo.lock";

    # AOSP bionic does not build with GCC -- native/CMakeLists.txt refuses
    # a non-Clang compiler outright, and build.rs passes the literal names
    # `clang`/`clang++` to CMake, so clang is listed explicitly too.
    stdenv = prev.clangStdenv;

    nativeBuildInputs = with prev; [
      clang
      cmake
      pkg-config
      wrapGAppsHook4
    ];

    buildInputs = with prev; [
      # gtk4-sys and libadwaita-sys link against the system libraries.
      gtk4
      libadwaita
      glib
      gdk-pixbuf
      cairo
      pango
      graphene
      wayland
      libxkbcommon
      gsettings-desktop-schemas
      # The audio backends and the web view compile only when their
      # headers are found and silently fall back to an "unavailable"
      # stub otherwise -- required, not optional, for a packaged build.
      pipewire
      webkitgtk_6_0
      # GIO's TLS backend, loaded by the web view at run time.
      glib-networking
      alsa-lib
      libpulseaudio
      # -lz on cordial-linker-sys's native link line.
      zlib
      # Headers only, for dynarmic (the VR mode's translator).
      boost
    ];

    # Both crates' webview feature -- enabling only the shell's leaves the
    # caller cfg'd out and the binary links no WebKitGTK (postInstall
    # tripwire below). Plus the VR runtime behind dynarmic.
    buildFeatures = [
      "cordial-shell/webview"
      "cordial-runtime/webview"
      "cordial-runtime/vr"
    ];

    doCheck = false;

    # Best-effort provenance (short rev of the tagged commit); upstream's
    # flake reads self.shortRev, which a fetchFromGitHub src cannot give.
    CORDIAL_GIT_SHA = "9ea9444";

    # dlopen'd libraries (Vulkan loader, audio backends) and deno (plugin
    # runtime) get no RPATH from the Rust linker; add them via the same
    # gappsWrapperArgs array wrapGAppsHook4 populates.
    preFixup = ''
      gappsWrapperArgs+=(
        --prefix LD_LIBRARY_PATH : "${prev.lib.makeLibraryPath (with prev; [
          vulkan-loader
          pipewire
          libpulseaudio
          alsa-lib
        ])}"
        --prefix PATH : "${prev.lib.makeBinPath [ prev.deno ]}"
      )
    '';

    postInstall = ''
      # `cordial` alias for `cordial-shell` (same as every other format).
      ln -sf cordial-shell "$out/bin/cordial"

      # Tripwire: the failure it guards against builds cleanly and links
      # no WebKitGTK. Not `grep -q` (quits at the match; under pipefail a
      # still-writing readelf then fails a good build).
      readelf -d "$out/bin/cordial-run" | grep -i webkit >/dev/null || {
        echo "error: cordial-run linked no WebKitGTK; the webview features did not take" >&2
        exit 1
      }

      # First-party plugins, read-only beside the binary.
      for plugin in plugins/*/; do
        id=$(basename "$plugin")
        [ -f "$plugin/plugin.json" ] || continue
        install -Dm644 "$plugin/plugin.json" "$out/share/cordial/plugins/$id/plugin.json"
        install -Dm644 "$plugin/main.ts" "$out/share/cordial/plugins/$id/main.ts"
      done

      install -Dm644 packaging/icons/hicolor/scalable/apps/io.github.luohoa97.Cordial.svg \
        "$out/share/icons/hicolor/scalable/apps/io.github.luohoa97.Cordial.svg"
      install -Dm644 packaging/icons/hicolor/scalable/apps/io.github.luohoa97.Cordial.Frostbite.svg \
        "$out/share/icons/hicolor/scalable/apps/io.github.luohoa97.Cordial.Frostbite.svg"
      install -Dm644 packaging/io.github.luohoa97.Cordial.desktop \
        "$out/share/applications/io.github.luohoa97.Cordial.desktop"
      install -Dm644 packaging/io.github.luohoa97.Cordial.metainfo.xml \
        "$out/share/metainfo/io.github.luohoa97.Cordial.metainfo.xml"

      install -Dm644 LICENSE "$out/share/licenses/cordial/LICENSE"
      install -Dm644 THIRD-PARTY-NOTICES.md "$out/share/licenses/cordial/THIRD-PARTY-NOTICES.md"
      install -Dm644 NOTICE "$out/share/licenses/cordial/NOTICE"
      install -Dm644 third_party/libbadcpu/LICENSE.upstream \
        "$out/share/licenses/cordial/libbadcpu-MIT.txt"
      install -Dm644 third_party/mcpelauncher-linker/LICENSE \
        "$out/share/licenses/cordial/mcpelauncher-linker-MIT.txt"
      install -Dm644 third_party/mcpelauncher-linker/core/NOTICE \
        "$out/share/licenses/cordial/aosp-NOTICE.txt"
      install -Dm644 third_party/libjnivm/LICENSE \
        "$out/share/licenses/cordial/libjnivm-MIT.txt"
      install -Dm644 third_party/mocktail-webview/LICENSE \
        "$out/share/licenses/cordial/mocktail-webview-Apache-2.0.txt"
      install -Dm644 third_party/dynarmic/LICENSE.txt \
        "$out/share/licenses/cordial/dynarmic-0BSD.txt"
      install -Dm644 third_party/dynarmic/externals/fmt/LICENSE \
        "$out/share/licenses/cordial/fmt-MIT.txt"
      install -Dm644 third_party/dynarmic/externals/mcl/LICENSE \
        "$out/share/licenses/cordial/mcl-MIT.txt"
      install -Dm644 third_party/dynarmic/externals/robin-map/LICENSE \
        "$out/share/licenses/cordial/robin-map-MIT.txt"
      install -Dm644 third_party/dynarmic/externals/xbyak/COPYRIGHT \
        "$out/share/licenses/cordial/xbyak-BSD-3-Clause.txt"
      install -Dm644 third_party/dynarmic/externals/zydis/LICENSE \
        "$out/share/licenses/cordial/zydis-MIT.txt"
      install -Dm644 third_party/dynarmic/externals/zycore/LICENSE \
        "$out/share/licenses/cordial/zycore-MIT.txt"
    '';

    meta = {
      description = "Run Roblox natively on Linux -- you supply the Roblox build, none is shipped";
      homepage = "https://github.com/luohoa97/cordial";
      license = prev.lib.licenses.gpl3Plus;
      mainProgram = "cordial-shell";
      # The engine loaded is Roblox's Android x86-64 build, run with no
      # emulation, so other architectures cannot load anything.
      platforms = [ "x86_64-linux" ];
    };
  };
}