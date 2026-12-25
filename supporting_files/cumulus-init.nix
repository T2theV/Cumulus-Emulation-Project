# supporting_files/cumulus-init.nix — shared first-boot init for the target
# images (cumulus.nix and webstation.nix). Returns:
#   cumulusEmuCanned — derivation with /etc/cumulus-emu canned defaults and
#                      firmware-install gadgets.
#   cumulusInit      — bash script body, run as the container user right
#                      before the session starts (best-effort, nonfatal steps).
# `root` is the repo root directory (the gadgets live under <root>/gadgets).
{ pkgs, root }:
let
  cumulusEmuCanned = pkgs.runCommand "cumulus-emu-canned" { } ''
    mkdir -p $out
    mkdir -p $out/etc/cumulus-emu
    cp -r ${${root}/gadgets/root/config} $out/etc/cumulus-emu/config
    cp -r ${${root}/gadgets/root/local} $out/etc/cumulus-emu/local
    cp ${${root}/gadgets/root/overall.sh} $out/etc/cumulus-emu/overall.sh
    chmod +x $out/etc/cumulus-emu/overall.sh
    # PS3FirmwareInstall gadget -> /etc/cumulus-emu/PS3FirmwareInstall/
    cp -r ${${root}/gadgets/root/PS3FirmwareInstall} $out/etc/cumulus-emu/PS3FirmwareInstall
    chmod +x $out/etc/cumulus-emu/PS3FirmwareInstall/install-ps3-firmware.sh
    # EdenFirmwareInstall gadget -> /etc/cumulus-emu/EdenFirmwareInstall/
    cp -r ${${root}/gadgets/root/EdenFirmwareInstall} $out/etc/cumulus-emu/EdenFirmwareInstall
    chmod +x $out/etc/cumulus-emu/EdenFirmwareInstall/install-eden-firmware.sh
    # XboxHddRestore gadget -> /etc/cumulus-emu/XboxHddRestore/
    cp -r ${${root}/gadgets/root/XboxHddRestore} $out/etc/cumulus-emu/XboxHddRestore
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

in {
  inherit cumulusEmuCanned cumulusInit;
}
