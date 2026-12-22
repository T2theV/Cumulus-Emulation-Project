# selkies.nix — Selkies streaming image via dockerTools.buildLayeredImage.
#
# SELKIES IS BUILT FROM SOURCE: the Rust workspace is compiled via
# supporting_files/selkies-source/default.nix (buildRustPackage) against the
# same nixpkgs revision + overlays, so its runtime closure shares store paths
# with the GOW/emulator packages. buildLayeredImage's includeStorePaths places
# every contents entry's full closure under /nix/store in the image, so the
# binary's absolute interpreter/RPATH references resolve at runtime. The
# upstream self-contained glibc bundle is no longer used.
#
# The web client is NOT embedded in the source build (crates/selkies/build.rs
# embeds dist/web only if present); it is built separately with npm
# (scripts/ci/build-web.sh) and served from disk via SELKIES_WEB_BUNDLE.
#
# Also included: the foot terminal, Pegasus frontend and the emulator set
# (xenia-edge, eden, dolphin, flycast, rpcs3, xemu, rmg, pcsx2) from the repo
# overlays, plus the cumulus first-boot init: the canned-config seeder and the
# PS3 (RPCS3) + Eden (Switch) firmware gadgets.
#
# Runtime contract:
#   docker run --rm -it --shm-size=2g -p 3001:3001 \
#     --device /dev/dri/renderD128 --device /dev/dri/card0 \
#     ghcr.io/t2thev/selkies:latest
#   - Port 3001: selkies serves its own HTTPS web client (self-signed cert).
#   - GPU: the bundle opens host driver libs (libgbm + vendor) at runtime;
#     without them the session falls back to software rendering.
#   - The default session is the Pegasus frontend (pegasus-fe) on the selkies
#     WAYLAND backend (its Xwayland runs the X11/Qt app). The Wayland backend
#     composites headless and runs Xwayland for X11 apps, so the emulators
#     work too:
#       SELKIES_AUTOSTART=foot       (or rpcs3, dolphin-emu, ...)
#       SELKIES_WAYLAND=0            (X11/Xvfb backend instead)
#   - Env overrides:
#       PASSWD=<pw>            login password for the web session (REQUIRED —
#                              the server refuses to start without one)
#       SELKIES_AUTOSTART=<cmd> session command (default: pegasus-fe)
#       SELKIES_WAYLAND=<0|1>  backend selector (default 1 = Wayland)
#       SELKIES_WM=1           built-in window manager (default on)
#   - Mount the ROMs volume at /ROMs for the first-boot firmware installs and
#     the game libraries:
#       -v /home/tim/storage/games:/ROMs
#     First boot (best-effort, never blocks the session): seeds the canned
#     emulator defaults from /etc/cumulus-emu into $HOME (only files that do
#     not exist yet), installs PS3 firmware for RPCS3 from /ROMs/bios/ps3, and
#     installs Eden (Switch) firmware + keys from /ROMs/bios/switch.
#
# NOTE: every `contents` entry must be a DIRECTORY store path — the
# customisation layer is a symlinkJoin that runs `lndir` per entry, and
# lndir dies on file paths ("Not a directory", exit 2). Hence
# writeShellScriptBin, not writeShellScript.
let
  version = "2.3.1";

  # Same nixpkgs revision and overlays as gowbase.nix: the emulator/foot/
  # pegasus derivations are already cached in the build environment, and the
  # resulting store paths are shared with the GOW images.
  nixpkgs = fetchTarball "https://github.com/NixOS/nixpkgs/tarball/nixos-unstable";
  pkgs = import nixpkgs {
    config.allowUnfree = true;
    overlays = [
      (import ../../overlays/xenia-edge-overlay.nix)
      (import ../../overlays/eden-overlay.nix)
      (import ../../overlays/eden-overlay-hash.nix)
      (import ../../overlays/dolphin-emu-overlay.nix)
      (import ../../overlays/dolphin-emu-overlay-hash.nix)
      (import ../../overlays/flycast-overlay.nix)
      (import ../../overlays/flycast-overlay-hash.nix)
      (import ../../overlays/pcsx2-overlay.nix)
      (import ../../overlays/pcsx2-overlay-hash.nix)
      (import ../../overlays/rmg-overlay.nix)
      (import ../../overlays/rmg-overlay-hash.nix)
      (import ../../overlays/rpcs3-overlay.nix)
      (import ../../overlays/rpcs3-overlay-hash.nix)
    ];
  };

  # Selkies server built from source (Rust workspace) with the same nixpkgs
  # revision + overlays as the emulator packages, so shared dependencies
  # (mesa, glibc, xorg, wayland, ...) resolve to identical store paths.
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
             $out/run/user/1000 $out/etc
    ln -s ${selkiesPkg}/bin/selkies $out/usr/bin/selkies
    ln -s ${selkiesPkg}/bin/selkies-desktop $out/usr/bin/selkies-desktop
    chmod 1777 $out/tmp
    chmod 0700 $out/run/user/1000
    printf '%s\n' 'selkies:x:1000:1000:Selkies:/home/selkies:/bin/sh' > $out/etc/passwd
    printf '%s\n' 'selkies:x:1000:' > $out/etc/group
  '';

  # Canned emulator defaults + firmware gadgets ("cumulus init"), mirroring
  # gowbase's cumulus-emu-canned. The trees land in /etc/cumulus-emu; the
  # startup script seeds them into $HOME and runs the firmware installs on
  # first boot (slim-image replacement for gowbase's cont-init.d chain:
  # 40-cumulus-canned, 45-ps3-firmware, 50-eden-firmware).
  cumulusEmuCanned = pkgs.runCommand "cumulus-emu-canned" { } ''
    mkdir -p $out
    mkdir -p $out/etc/cumulus-emu
    cp -r ${../../gadgets/root/config} $out/etc/cumulus-emu/config
    cp -r ${../../gadgets/root/local} $out/etc/cumulus-emu/local
    cp ${../../gadgets/root/overall.sh} $out/etc/cumulus-emu/overall.sh
    chmod +x $out/etc/cumulus-emu/overall.sh
    # PS3FirmwareInstall gadget -> /etc/cumulus-emu/PS3FirmwareInstall/
    cp -r ${../../gadgets/root/PS3FirmwareInstall} $out/etc/cumulus-emu/PS3FirmwareInstall
    chmod +x $out/etc/cumulus-emu/PS3FirmwareInstall/install-ps3-firmware.sh
    # EdenFirmwareInstall gadget -> /etc/cumulus-emu/EdenFirmwareInstall/
    cp -r ${../../gadgets/root/EdenFirmwareInstall} $out/etc/cumulus-emu/EdenFirmwareInstall
    chmod +x $out/etc/cumulus-emu/EdenFirmwareInstall/install-eden-firmware.sh
    # XboxHddRestore gadget -> /etc/cumulus-emu/XboxHddRestore/
    cp -r ${../../gadgets/root/XboxHddRestore} $out/etc/cumulus-emu/XboxHddRestore
    chmod +x $out/etc/cumulus-emu/XboxHddRestore/ensure-xbox-hdd.sh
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
    if [ -z "$PASSWD" ]; then
      echo "start-selkies: PASSWD is required (basic auth is on by default)" >&2
      exit 1
    fi
    args=(--public --https-port 3001 --basic-auth-user "$user" --basic-auth-password "$PASSWD")

    # --- Cumulus first-boot init (best-effort; never blocks the session) ---
    # Slim-image replacement for gowbase's cont-init.d chain (40-cumulus-canned,
    # 45-ps3-firmware, 50-eden-firmware). Runs as the container user (uid 1000);
    # every step is nonfatal.
    selkies_log() { echo "[selkies-init] $*"; }

    # 1. Seed canned emulator defaults: copies /etc/cumulus-emu/{config,local}
    #    into $HOME/.config and $HOME/.local/share, creating only files that do
    #    not already exist (a returning user's configs are never clobbered).
    if [ -f /etc/cumulus-emu/overall.sh ]; then
      bash /etc/cumulus-emu/overall.sh 2>&1 | sed 's/^/[selkies-init] /' || true
    fi

    # 2. PS3 firmware for RPCS3, from /ROMs/bios/ps3 (mounted volume), only when
    #    dev_flash is not already installed. CUMULUS_FW_NO_PAUSE and
    #    CUMULUS_FW_NO_FOOT keep the gadget headless (no Foot window, no
    #    Enter-to-continue prompt).
    ps3_flash="''${HOME}/.config/rpcs3/dev_flash"
    if [ ! -d "''${ps3_flash}/vsh" ] || [ ! -d "''${ps3_flash}/sys" ]; then
      if [ -x /etc/cumulus-emu/PS3FirmwareInstall/install-ps3-firmware.sh ]; then
        selkies_log "installing PS3 firmware (first boot)..."
        HOME="''${HOME}" CUMULUS_FW_NO_PAUSE=1 CUMULUS_FW_NO_FOOT=1 \
          bash /etc/cumulus-emu/PS3FirmwareInstall/install-ps3-firmware.sh \
          || selkies_log "ps3 firmware install failed (nonfatal)"
      fi
    fi

    # 3. Eden (Switch) firmware + keys, from /ROMs/bios/switch (mounted volume),
    #    only when a firmware archive is present and none is installed yet.
    eden_reg="''${HOME}/.local/share/eden/nand/system/Contents/registered"
    eden_installed=""
    for f in "''${eden_reg}"/*.nca "''${eden_reg}"/*.NCA; do
      [ -f "$f" ] && eden_installed="$f" && break
    done
    if [ -z "$eden_installed" ]; then
      eden_fw=""
      for f in /ROMs/bios/switch/*.zip /ROMs/bios/switch/*.ZIP /ROMs/bios/switch/*.7z; do
        [ -f "$f" ] && eden_fw="$f" && break
      done
      if [ -n "$eden_fw" ] && [ -x /etc/cumulus-emu/EdenFirmwareInstall/install-eden-firmware.sh ]; then
        selkies_log "installing Eden firmware + keys (first boot)..."
        HOME="''${HOME}" CUMULUS_FW_NO_PAUSE=1 CUMULUS_FW_NO_FOOT=1 \
        FIRMWARE_DIR=/ROMs/bios/switch KEYS_DIR=/ROMs/bios/switch \
          bash /etc/cumulus-emu/EdenFirmwareInstall/install-eden-firmware.sh \
          || selkies_log "eden firmware install failed (nonfatal)"
      fi
    fi

    # Session command: default is the Pegasus frontend; SELKIES_AUTOSTART
    # overrides (e.g. SELKIES_AUTOSTART=foot for a terminal).
    session="''${SELKIES_AUTOSTART:-pegasus-fe}"

    # Backend: Wayland by default. pegasus-fe is an X11/Qt app and runs under
    # the Wayland backend's Xwayland; the backend also runs a headless
    # compositor with the built-in WM. SELKIES_WAYLAND=0 selects the X11
    # backend.
    if [ "''${SELKIES_WAYLAND:-1}" = "1" ]; then
      exec selkies session --wayland --session "$session" --wayland-session "$session" ''${args[@]}
    fi
    # Quote the expansion: a password containing glob chars (e.g. '*') or
    # spaces must stay ONE argv element.
    exec selkies session --session "$session" ''${args[@]}
  '';
in
pkgs.dockerTools.buildLayeredImage {
  name = "ghcr.io/t2thev/selkies";
  tag = "latest";

  contents = [
    rootfs
    startSelkies
    cumulusEmuCanned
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
    # Terminal + frontend + emulator set (closures land under /nix/store
    # inside the image; merged-tree symlinks resolve against them).
    pkgs.foot
    pkgs.pegasus-frontend
    pkgs.xenia-edge
    pkgs.eden
    pkgs.dolphin-emu
    pkgs.flycast
    pkgs.rpcs3
    pkgs.xemu
    pkgs.rmg
    pkgs.pcsx2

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
  ];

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
    # home/selkies/.config (vulkan icd.d) as root, but the first-boot seeder
    # (overall.sh) runs as the unprivileged container user (uid 1000). If .config
    # stays root:root the seeder hits EACCES creating .config/pegasus-frontend,
    # .config/eden, .config/rpcs3, ... and NOTHING is seeded -- Pegasus never
    # receives game_dirs.txt and reports no ROMs. Chowning home after the GPU
    # wiring leaves .config owned by the container user so the seeder can write.
    # -h keeps the nix-store symlink targets (vulkan ICD json) untouched.
    chown -Rh 1000:1000 home run
  '';

  config = {
    User = "1000:1000";
    Entrypoint = [ "${startSelkies}/bin/start-selkies" ];
    ExposedPorts = { "3001/tcp" = { }; };
    Env = [
      "PATH=/usr/bin:/bin"
      "HOME=/home/selkies"
      "XDG_RUNTIME_DIR=/run/user/1000"
      # Gadget installers: never open the Foot window (headless mode).
      "CUMULUS_FW_NO_FOOT=1"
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
    ];
  };
}