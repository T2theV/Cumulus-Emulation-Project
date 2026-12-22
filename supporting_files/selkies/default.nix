# selkies.nix — Selkies streaming image via dockerTools.buildLayeredImage.
#
# Bundles the upstream self-contained glibc release bundle
# (selkies-<ver>-x86_64-linux-gnu.tar.gz) at /opt/selkies with selkies/
# selkies-desktop symlinked onto /usr/bin, plus the foot terminal, Pegasus
# frontend and the emulator set (xenia-edge, eden, dolphin, flycast, rpcs3,
# xemu, rmg, pcsx2) from the repo overlays. Emulator packages come from the
# same nixpkgs revision + overlays as gowbase.nix, so their store paths are
# shared with the GOW images. Also ships the cumulus first-boot init: the
# canned-config seeder and the PS3 (RPCS3) + Eden (Switch) firmware gadgets.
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

  # Release bundle, checksum from the release's published SHA256SUMS (GitHub-attested).
  src = pkgs.fetchurl {
    url = "https://github.com/selkies-project/selkies/releases/download/${version}/selkies-${version}-x86_64-linux-gnu.tar.gz";
    hash = "sha256:2b8d365558fbbe7fcabc5b40dc5b1be4a2a633c2111ae1e5e354d6daa7bc8cda";
  };

  # Image layout: bundle at /opt/selkies, /usr/bin symlinks, baked user 1000,
  # /tmp 1777, /run/user/1000, passwd/group entries. No s6, no cont-init, no gosu.
  rootfs = pkgs.runCommand "selkies-rootfs" { } ''
    mkdir -p $out/opt/selkies $out/usr/bin $out/home/selkies $out/tmp \
             $out/run/user/1000 $out/etc $out/lib64 $out/lib/x86_64-linux-gnu
    tar -xzf ${src} --strip-components=1 -C $out/opt/selkies
    ln -s /opt/selkies/bin/selkies $out/usr/bin/selkies
    ln -s /opt/selkies/bin/selkies-desktop $out/usr/bin/selkies-desktop
    # The release bundle is built against standard glibc paths (interpreter
    # /lib64/ld-linux-x86-64.so.2). Expose nixpkgs glibc at the FHS locations
    # the loader searches, plus libgcc_s from the libgcc package.
    ln -s ${pkgs.glibc}/lib/ld-linux-x86-64.so.2 $out/lib64/ld-linux-x86-64.so.2
    for f in ${pkgs.glibc}/lib/*.so*; do
      ln -s $f $out/lib/x86_64-linux-gnu/$(basename $f)
    done
    ln -s ${pkgs.libgcc}/lib/libgcc_s.so.1 $out/lib/x86_64-linux-gnu/libgcc_s.so.1
    ln -s ${pkgs.libgcc}/lib/libgcc_s.so.1 $out/lib64/libgcc_s.so.1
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
    mkdir -p etc/glvnd/egl_vendor.d home/selkies/.config/vulkan/icd.d
    ln -sfn ${pkgs.mesa} run/opengl-driver
    ln -sf ${pkgs.mesa}/share/glvnd/egl_vendor.d/50_mesa.json etc/glvnd/egl_vendor.d/50_mesa.json
    ln -sf ${pkgs.mesa}/share/vulkan/icd.d/radeon_icd.x86_64.json home/selkies/.config/vulkan/icd.d/radeon_icd.x86_64.json
    ln -sfn ${pkgs.libgbm}/lib/libgbm.so.1 opt/selkies/lib/selkies/libgbm.so.1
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
    ];
  };
}