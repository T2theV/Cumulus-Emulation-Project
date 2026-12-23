# selkies.nix — TARGET: the Selkies streaming image WITH the emulator set.
#
# Layers the emulator set onto the pure-selkies base built by
# supporting_files/selkies/default.nix:
#   - the repo overlays + emulator packages (xenia-edge, eden, dolphin,
#     flycast, rpcs3, xemu, rmg, pcsx2) — same nixpkgs revision and overlays
#     as gowbase.nix, so the selkies/interposer source builds share store
#     paths with the GOW/emulator packages;
#   - the Pegasus frontend (the default session);
#   - the canned emulator defaults ("cumulus init") and the first-boot
#     firmware installs: PS3 firmware for RPCS3 from /ROMs/bios/ps3 and
#     Eden (Switch) firmware + keys from /ROMs/bios/switch.
#
# Build:
#   nix-build selkies.nix    # ghcr.io/t2thev/selkies:latest
#
# The plain Selkies image (no emulators) comes from
# supporting_files/selkies/default.nix (ghcr.io/t2thev/selkies:base).
#
# Runtime contract (target image):
#   docker run --rm -it --shm-size=2g -p 3001:3001 \
#     --device /dev/dri/renderD128 --device /dev/dri/card0 \
#     -v /home/tim/storage/games:/ROMs \
#     -e PASSWD=<pw> ghcr.io/t2thev/selkies:latest
#   - Mount the ROMs volume at /ROMs for the first-boot firmware installs and
#     the game libraries.
#   - The default session is the Pegasus frontend (pegasus-fe) on the selkies
#     WAYLAND backend (its Xwayland runs the X11/Qt app); SELKIES_AUTOSTART
#     replaces it (e.g. SELKIES_AUTOSTART=foot or rpcs3).
#   - First boot (best-effort, never blocks the session): seeds the canned
#     emulator defaults from /etc/cumulus-emu into $HOME (only files that do
#     not exist yet), installs PS3 firmware for RPCS3, installs Eden
#     firmware + keys.
let
  # Same nixpkgs revision and overlays as gowbase.nix: the emulator/pegasus
  # derivations are already cached in the build environment, and the
  # resulting store paths are shared with the GOW images.
  nixpkgs = fetchTarball "https://github.com/NixOS/nixpkgs/tarball/nixos-unstable";
  pkgs = import nixpkgs {
    config.allowUnfree = true;
    overlays = [
      (import ./overlays/xenia-edge-overlay.nix)
      (import ./overlays/eden-overlay.nix)
      (import ./overlays/eden-overlay-hash.nix)
      (import ./overlays/dolphin-emu-overlay.nix)
      (import ./overlays/dolphin-emu-overlay-hash.nix)
      (import ./overlays/flycast-overlay.nix)
      (import ./overlays/flycast-overlay-hash.nix)
      (import ./overlays/pcsx2-overlay.nix)
      (import ./overlays/pcsx2-overlay-hash.nix)
      (import ./overlays/rmg-overlay.nix)
      (import ./overlays/rmg-overlay-hash.nix)
      (import ./overlays/rpcs3-overlay.nix)
      (import ./overlays/rpcs3-overlay-hash.nix)
    ];
  };

  # Canned emulator defaults + firmware gadgets ("cumulus init"), mirroring
  # gowbase's cumulus-emu-canned. The trees land in /etc/cumulus-emu; the
  # init hook below seeds them into $HOME and runs the firmware installs on
  # first boot (slim-image replacement for gowbase's cont-init.d chain:
  # 40-cumulus-canned, 45-ps3-firmware, 50-eden-firmware).
  cumulusEmuCanned = pkgs.runCommand "cumulus-emu-canned" { } ''
    mkdir -p $out
    mkdir -p $out/etc/cumulus-emu
    cp -r ${./gadgets/root/config} $out/etc/cumulus-emu/config
    cp -r ${./gadgets/root/local} $out/etc/cumulus-emu/local
    cp ${./gadgets/root/overall.sh} $out/etc/cumulus-emu/overall.sh
    chmod +x $out/etc/cumulus-emu/overall.sh
    # PS3FirmwareInstall gadget -> /etc/cumulus-emu/PS3FirmwareInstall/
    cp -r ${./gadgets/root/PS3FirmwareInstall} $out/etc/cumulus-emu/PS3FirmwareInstall
    chmod +x $out/etc/cumulus-emu/PS3FirmwareInstall/install-ps3-firmware.sh
    # EdenFirmwareInstall gadget -> /etc/cumulus-emu/EdenFirmwareInstall/
    cp -r ${./gadgets/root/EdenFirmwareInstall} $out/etc/cumulus-emu/EdenFirmwareInstall
    chmod +x $out/etc/cumulus-emu/EdenFirmwareInstall/install-eden-firmware.sh
    # XboxHddRestore gadget -> /etc/cumulus-emu/XboxHddRestore/
    cp -r ${./gadgets/root/XboxHddRestore} $out/etc/cumulus-emu/XboxHddRestore
    chmod +x $out/etc/cumulus-emu/XboxHddRestore/ensure-xbox-hdd.sh
  '';

  # Cumulus first-boot init, layered into the base image's start script via
  # initScript. Runs as the container user (uid 1000); every step is
  # nonfatal. selkies_log is provided by the base start script.
  cumulusInit = ''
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
  '';
in
import ./supporting_files/selkies/default.nix {
  inherit pkgs;
  tag = "latest";
  defaultSession = "pegasus-fe";
  extraContents = [
    # Frontend: the default session of the target image.
    pkgs.pegasus-frontend
    # The emulator set (repo overlays; closures land under /nix/store inside
    # the image; merged-tree symlinks resolve against them).
    pkgs.xenia-edge
    pkgs.eden
    pkgs.dolphin-emu
    pkgs.flycast
    pkgs.rpcs3
    pkgs.xemu
    pkgs.rmg
    pkgs.pcsx2
    # Canned emulator defaults + firmware gadgets (/etc/cumulus-emu).
    cumulusEmuCanned
  ];
  extraEnv = [
    # Gadget installers: never open the Foot window (headless mode).
    "CUMULUS_FW_NO_FOOT=1"
  ];
  initScript = cumulusInit;
}