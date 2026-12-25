# supporting_files/selkies/default.nix — pure Selkies streaming image.
#
# SELKIES ONLY — no emulator references. Builds the Selkies server from source
# (supporting_files/selkies-source/default.nix, buildRustPackage), the npm-built
# web client served from disk via SELKIES_WEB_BUNDLE, the LD_PRELOAD interposer
# addons (gamepad input without /dev/uinput), Xwayland + gamescope, the
# Mesa/GBM GPU wiring, and the foot terminal so the image starts a session out
# of the box. buildLayeredImage's includeStorePaths places every contents
# entry's full closure under /nix/store in the image, so the binaries' absolute
# interpreter/RPATH references resolve at runtime.
#
# This file is a FUNCTION so the top-level target (selkies.nix) can layer the
# emulator set, the Pegasus frontend, the canned configs and the first-boot
# init on top of it:
#
#   import ./supporting_files/selkies/default.nix { inherit pkgs; ... }
#
# Building it with no arguments yields the plain Selkies image:
#
#   nix-build supporting_files/selkies/default.nix   # ghcr.io/t2thev/selkies:base
#
# Runtime contract (plain image):
#   docker run --rm -it --shm-size=2g -p 3001:3001 \
#     --device /dev/dri/renderD128 --device /dev/dri/card0 \
#     ghcr.io/t2thev/selkies:base
#   - Port 3001: selkies serves its own HTTPS web client (self-signed cert).
#   - GPU: the session opens host driver libs (libgbm + vendor) at runtime;
#     without them the session falls back to software rendering.
#   - The default session is the foot terminal on the selkies WAYLAND backend
#     (SELKIES_AUTOSTART=<cmd> replaces it; SELKIES_WAYLAND=0 selects the X11
#     backend). Targets replace the default session with their own frontend.
#   - Env overrides:
#       PASSWD=<pw>              login password for the web session (REQUIRED —
#                                the server refuses to start without one)
#       SELKIES_AUTOSTART=<cmd>  session command (default: foot)
#       SELKIES_WAYLAND=<0|1>    backend selector (default 1 = Wayland)
#       SELKIES_WM=1             built-in window manager (default on)
#
# NOTE: every `contents` entry must be a DIRECTORY store path — the
# customisation layer is a symlinkJoin that runs `lndir` per entry, and
# lndir dies on file paths ("Not a directory", exit 2). Hence
# writeShellScriptBin, not writeShellScript.
{
  # Caller-supplied nixpkgs set. The default carries NO overlays (the emulator
  # overlays live in the target): the target (selkies.nix) passes its own
  # overlaid pkgs so the selkies/interposer source builds share store paths
  # with the emulator packages.
  pkgs ? import (fetchTarball "https://github.com/NixOS/nixpkgs/tarball/nixos-unstable") {
    config.allowUnfree = true;
  },

  # Image identity. Defaults describe the plain image; the target overrides.
  name ? "ghcr.io/t2thev/selkies",
  tag ? "base",

  # Additional contents the target layers on (emulator packages, frontend,
  # canned configs). Each entry must be a directory store path (see NOTE).
  extraContents ? [ ],

  # Additional Env entries the target layers on (e.g. CUMULUS_FW_NO_FOOT=1).
  extraEnv ? [ ],

  # Session command when SELKIES_AUTOSTART is unset (the target overrides it).
  defaultSession ? "foot",

  # Bash run as the container user immediately before the session starts.
  # Targets layer their first-boot init here; it may call selkies_log and must
  # be best-effort (the session starts regardless).
  initScript ? "",

  # Internal-listener mode (webstation targets): the server listens on
  # loopback HTTP only (--port 8082, no --public, no basic auth, no HTTPS).
  # A front proxy (nginx) owns the public port and dials the loopback
  # listener. The control plane is protected by SELKIES_MASTER_TOKEN
  # (secure mode) instead of basic auth; the PASSWD requirement is skipped.
  internalListener ? false,
}:

let
  version = "2.3.1";

  # Selkies server built from source (Rust workspace) against the caller's
  # nixpkgs revision, so shared dependencies (mesa, glibc, xorg, wayland, ...)
  # resolve to identical store paths.
  selkiesPkg = import ../selkies-source/default.nix { inherit pkgs; };

  # Interposer addon libraries (input-interposer + fake-udev) from the same
  # pinned tree. The session command preloads them into the app tree via
  # SELKIES_INTERPOSER / FAKE_UDEV_LIB (APPLICATION_PRELOADS in
  # crates/selkies/src/commands/session.rs); children inherit LD_PRELOAD.
  interposersPkg = import ../selkies-interposer/default.nix { inherit pkgs; };

  # Web client bundle: scripts/ci/build-web.sh runs `npm ci` on the committed
  # lockfiles (web/selkies-web-core, then web/selkies-dashboard with
  # SELKIES_INJECT=1) and writes dist/web. The source-built server embeds no
  # client; it serves this directory from disk via SELKIES_WEB_BUNDLE (see
  # crates/selkies/src/http/static_files.rs).
  webClient = pkgs.stdenv.mkDerivation {
    pname = "selkies-webclient";
    inherit version;
    src = pkgs.fetchFromGitHub {
      owner = "selkies-project";
      repo = "selkies";
      rev = "d671debc46e0bc513ecfd604a670ccbf2b795b3a"; # the 2.3.1 release commit
      hash = "sha256-+T54UXIoqd7KVGVVzaxzVeKxzeezEkmE4UqlxOgyhsY=";
    };
    nativeBuildInputs = [ pkgs.nodejs_22 ];
    # npm ci writes node_modules next to the lockfiles, so the read-only
    # store path $src must be copied into the writable build directory; HOME
    # is redirected too because the sandbox's /homeless-shelter is read-only
    # (npm wants ~/.npm/_logs).
    buildCommand = ''
      export HOME="$TMPDIR/home"
      mkdir -p "$HOME"
      # node ignores SSL_CERT_FILE; without NODE_EXTRA_CA_CERTS every npm
      # fetch fails with UNABLE_TO_GET_ISSUER_CERT_LOCALLY against the
      # nix sandbox CA bundle.
      export NODE_EXTRA_CA_CERTS="${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
      cp -r "$src" repo
      # Store paths are 555; plain cp copies those bits, so the tree needs
      # write permission before npm ci can create node_modules inside it.
      chmod -R u+w repo
      cd repo
      sh scripts/ci/build-web.sh
      mkdir -p "$out"
      cp -r dist/web "$out/web"
      test -f "$out/web/index.html"
    '';
  };

  # Image layout: /usr/bin symlinks to the source-built wrappers, baked user
  # 1000, /tmp 1777, /run/user/1000, passwd/group entries. No s6, no cont-init,
  # no gosu. The nix-built binaries carry absolute /nix/store interpreter +
  # RPATH references; buildLayeredImage (includeStorePaths) places the whole
  # closure of every contents entry under /nix/store in the image, so no FHS
  # glibc shims are needed.
  rootfs = pkgs.runCommand "selkies-rootfs" { } ''
    mkdir -p $out/usr/bin $out/home/selkies $out/tmp \
             $out/run/user/1000 $out/etc $out/config
    ln -s ${selkiesPkg}/bin/selkies $out/usr/bin/selkies
    ln -s ${selkiesPkg}/bin/selkies-desktop $out/usr/bin/selkies-desktop
    chmod 1777 $out/tmp
    chmod 0700 $out/run/user/1000
    printf '%s\n' 'selkies:x:1000:1000:Selkies:/home/selkies:/bin/sh' > $out/etc/passwd
    printf '%s\n' 'selkies:x:1000:' > $out/etc/group
  '';

  # Startup script. writeShellScriptBin (NOT writeShellScript): the customisation
  # layer symlinkJoins the contents and runs `lndir` per entry, which requires a
  # DIRECTORY. writeShellScript yields a bare file and lndir dies "Not a directory";
  # writeShellScriptBin yields $out/bin/<name>, a directory, so it joins cleanly and
  # lands on PATH at /bin/start-selkies inside the image.
  startSelkies = pkgs.writeShellScriptBin "start-selkies" ''
    set -e

    if [ -z "$SELKIES_WM" ]; then
      SELKIES_WM=1
    fi
    export SELKIES_WM

    # The baked /run/user/<uid> may be root-owned at runtime; fall back safely.
    if [ -z "$XDG_RUNTIME_DIR" ] || [ ! -w "$XDG_RUNTIME_DIR" ]; then
      mkdir -p "$HOME/.xdg-runtime" 2>/dev/null || true
      if [ -d "$HOME/.xdg-runtime" ] && [ -w "$HOME/.xdg-runtime" ]; then
        XDG_RUNTIME_DIR="$HOME/.xdg-runtime"
      else
        XDG_RUNTIME_DIR="/dev/shm"
      fi
      export XDG_RUNTIME_DIR
      chmod 700 "$XDG_RUNTIME_DIR" 2>/dev/null || true
    fi

    # selkies-desktop is the desktop PANEL (it needs an existing session);
    # `selkies session` starts the session itself and streams it. Basic auth is
    # on by default. Bridge PASSWD/CUSTOM_USER into CLI flags here so the
    # credentials are passed explicitly regardless of how 2.3.1 resolves env
    # vars. Note: the doubled quote before $ escapes Nix interpolation.
    user="''${CUSTOM_USER:-''${USERNAME:-''${USER:-ubuntu}}}"

    # Listener mode. internalListener=1 (webstation targets): loopback HTTP on
    # 8082, no basic auth, no HTTPS — a front proxy (nginx) owns the public
    # port and dials this listener; the control plane is protected by
    # SELKIES_MASTER_TOKEN (secure mode) instead. internalListener=0 (default):
    # public HTTPS on 3001 with basic auth from PASSWD.
    internalListener=${if internalListener then "1" else "0"}
    if [ "$internalListener" = "1" ]; then
      # Basic auth is on by default in selkies 2.3.1 — turn it off for the
      # loopback listener; the master token protects the control plane instead.
      args=(--port 8082 --enable-basic-auth=false --master-token "$SELKIES_MASTER_TOKEN")
    else
      if [ -z "$PASSWD" ]; then
        echo "start-selkies: PASSWD is required (basic auth is on by default)" >&2
        exit 1
      fi
      args=(--public --https-port 3001 --basic-auth-user "$user" --basic-auth-password "$PASSWD")
    fi

    # Logging helper for the optional init hook below.
    selkies_log() { echo "[selkies-init] $*"; }

    # --- Optional extra init (targets only; empty for the plain image) -----
    # Runs as the container user (uid 1000) before the session starts; targets
    # layer their first-boot init in here. Best-effort: a failure must never
    # block the session.
    ${initScript}

    # Session command: SELKIES_AUTOSTART overrides; the fallback is the
    # defaultSession parameter (foot for the plain image, the target's
    # frontend for the composed image).
    session="''${SELKIES_AUTOSTART:-${defaultSession}}"

    # Backend: Wayland by default. The Wayland backend composites headless and
    # runs Xwayland for X11 clients, so X11 apps work too. SELKIES_WAYLAND=0
    # selects the X11 backend.
    if [ "''${SELKIES_WAYLAND:-1}" = "1" ]; then
      exec selkies session --wayland --session "$session" --wayland-session "$session" ''${args[@]}
    fi
    # Quote the expansion: a password containing glob chars (e.g. '*') or
    # spaces must stay ONE argv element.
    exec selkies session --session "$session" ''${args[@]}
  '';
in
pkgs.dockerTools.buildLayeredImage {
  name = name;
  tag = tag;

  contents = [
    rootfs
    startSelkies
    pkgs.busybox
    pkgs.bash
    pkgs.dockerTools.usrBinEnv
    # Source-built selkies server (Rust workspace). Its closure (glibc, libgbm,
    # mesa, libvpx, x264, x265, svt-av1, dav1d, libde265, libinput, eudev,
    # pulseaudio, alsa, wayland, xorg, ...) lands under /nix/store via
    # includeStorePaths, which is what the binaries' RPATH/interpreter need.
    selkiesPkg
    # Web client bundle served from disk via SELKIES_WEB_BUNDLE (the source
    # build embeds no client).
    webClient
    # Interposer addons: gamepad input without /dev/uinput. SELKIES_INTERPOSER
    # / FAKE_UDEV_LIB in Env name them; the session command preloads them.
    interposersPkg
    # Real libudev for fake-udev's passthrough (SELKIES_REAL_LIBUDEV); eudev
    # is not otherwise in the closure, so it must be a contents entry.
    pkgs.eudev
    # Terminal: the default session app of the plain image. Targets layer the
    # frontend + emulator set on top via extraContents.
    pkgs.foot

    # GPU: Mesa provides the GBM backend (lib/gbm/dri_gbm.so) and the amdgpu
    # DRI driver (lib/dri/radeonsi_dri.so); nix libgbm finds its backend under
    # /run/opengl-driver, so the whole mesa derivation is exposed there (see
    # fakeRootCommands). pkgs.libgbm supplies the libgbm.so.1 SELKIES dlopens
    # by name from its RUNPATH. egl-gbm + vulkan-loader cover the EGL-GBM
    # platform and Vulkan paths. Mirrors gowbase's fix-gpu-renderer wiring.
    pkgs.mesa
    pkgs.libgbm
    pkgs.egl-gbm
    pkgs.vulkan-loader
    # Xwayland: the compositor starts it for X11 clients (pixelflux xwm.rs).
    # Without it every X11 app fails; PIXELFLUX_XWAYLAND in Env names it.
    pkgs.xwayland
    # gamescope: nested compositor the session can run apps under (e.g.
    # SELKIES_AUTOSTART="gamescope pegasus-fe"). It handles X11 clients via
    # its own Xwayland and presents a fixed-resolution surface to the selkies
    # compositor; its Vulkan renderer needs the RADV ICD discoverable by the
    # loader (etc/vulkan/icd.d, wired in fakeRootCommands).
    pkgs.gamescope
  ] ++ extraContents;

  # Runs under fakeroot before the layer tar; lndir does NOT preserve directory
  # modes from the joined store paths, so /tmp's sticky bit and the root-owned
  # /tmp/.X11-unix (which Xvfb insists on) must be set here, not in rootfs.
  fakeRootCommands = ''
    mkdir -p tmp/.X11-unix
    chmod 1777 tmp tmp/.X11-unix
    # --- GPU (Mesa / GBM hardware acceleration) -------------------------
    # nix libgbm searches /run/opengl-driver/lib/gbm for its GBM backend, and
    # the amdgpu DRI driver lives in the same mesa output, so expose the whole
    # mesa derivation there. SELKIES dlopens libgbm.so.1 by name from its own
    # RUNPATH ($ORIGIN/../lib/selkies), so link it into the bundle lib dir too.
    # glvnd EGL vendor + Vulkan ICD cover the EGL/Vulkan paths. Mirrors
    # gowbase's fix-gpu-renderer.
    mkdir -p etc/glvnd/egl_vendor.d etc/vulkan/icd.d home/selkies/.config/vulkan/icd.d
    ln -sfn ${pkgs.mesa} run/opengl-driver
    ln -sf ${pkgs.mesa}/share/glvnd/egl_vendor.d/50_mesa.json etc/glvnd/egl_vendor.d/50_mesa.json
    ln -sf ${pkgs.mesa}/share/vulkan/icd.d/radeon_icd.x86_64.json etc/vulkan/icd.d/radeon_icd.x86_64.json
    ln -sf ${pkgs.mesa}/share/vulkan/icd.d/radeon_icd.x86_64.json home/selkies/.config/vulkan/icd.d/radeon_icd.x86_64.json
    # --- base addon: pipewire-pulse audio latency tuning -------------------
    # addons/base/pipewire-pulse.conf.d/50-selkies-latency.conf. A PulseAudio
    # client that leaves its buffer to pipewire-pulse gets a 40 ms target here
    # instead of upstream's 2 s, keeping session/game audio in sync with the
    # capture selkies streams (base Dockerfile, audio section).
    mkdir -p etc/pipewire/pipewire-pulse.conf.d
    printf '%s\n' \
      'pulse.properties = {' \
      '    pulse.default.req     = 480/48000' \
      '    pulse.default.tlength = 1920/48000' \
      '}' > etc/pipewire/pipewire-pulse.conf.d/50-selkies-latency.conf
    # The source-built selkies finds libgbm.so.1 through its own RUNPATH
    # (nixpkgs libgbm is in its closure, placed under /nix/store by
    # includeStorePaths), so the release bundle's $ORIGIN/../lib/selkies shim
    # is no longer needed.
    # Ownership pass runs LAST, deliberately. The GPU wiring above creates
    # home/selkies/.config (vulkan icd.d) as root, but target images seed app
    # configs there as the unprivileged container user (uid 1000) on first
    # boot. If .config stays root:root that seeding hits EACCES creating the
    # app config dirs and nothing is seeded. Chowning home after the GPU
    # wiring leaves .config owned by the container user so it can write.
    # -h keeps the nix-store symlink targets (vulkan ICD json) untouched.
    # config: the romm-broker state dir (/config/broker-exports,
    # broker-imports, rom-cache, broker-emulator.json pid records, emulator
    # logs) — the broker writes there as uid 1000; without it every launch
    # dies on FileNotFoundError /config/broker-emulator.tmp (seen 2026-12-25).
    chown -Rh 1000:1000 home run config
  '';

  config = {
    User = "1000:1000";
    Entrypoint = [ "${startSelkies}/bin/start-selkies" ];
    ExposedPorts = { "3001/tcp" = { }; };
    Env = [
      "PATH=/usr/bin:/bin"
      "HOME=/home/selkies"
      "XDG_RUNTIME_DIR=/run/user/1000"
      # Web client: the source-built server embeds none; serve the npm-built
      # bundle from disk (crates/selkies/src/http/static_files.rs).
      "SELKIES_WEB_BUNDLE=${webClient}/web"
      # Xwayland for X11 clients: pixelflux names its executable via
      # PIXELFLUX_XWAYLAND and prepends its dir to the child PATH (xwm.rs).
      "PIXELFLUX_XWAYLAND=${pkgs.xwayland}/bin/Xwayland"
      # Gamepad interposers (no /dev/uinput): the session command preloads
      # SELKIES_INTERPOSER into the app tree (APPLICATION_PRELOADS) and
      # children inherit LD_PRELOAD, so the browser pad reaches emulators
      # over selkies' unix sockets. fake-udev reports the four virtual pads
      # to libudev-discovering apps (SDL2/Flycast); everything else passes
      # through to the real libudev named by SELKIES_REAL_LIBUDEV.
      "SELKIES_INTERPOSER=${interposersPkg}/lib/selkies_input_interposer.so"
      "FAKE_UDEV_LIB=${interposersPkg}/lib/libudev.so.1"
      "SELKIES_REAL_LIBUDEV=${pkgs.eudev}/lib/libudev.so.1"
      # Webcam interposer (base addon): the browser camera reaches unmodified
      # consumers over a virtual /dev/video0 fed by the pixelflux virtual
      # camera; the session command preloads it via SELKIES_WEBCAM_INTERPOSER.
      "SELKIES_WEBCAM_INTERPOSER=${interposersPkg}/lib/selkies_v4l2_interposer.so"
    ] ++ extraEnv;
  };
}