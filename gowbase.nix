let
  nixpkgs = fetchTarball "https://github.com/NixOS/nixpkgs/tarball/nixos-unstable";
  pkgs = import nixpkgs { overlays = [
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
 ];};
  # Mesa's Vulkan ICD manifests live in $mesa/share/vulkan/icd.d, which
  # the Vulkan loader never searches: this loader generation searches XDG
  # locations ($HOME/.config/vulkan/icd.d first, then the XDG_CONFIG_DIRS
  # entries, /run/opengl-driver/share, and /usr/share); older loaders
  # search /etc/vulkan/icd.d. dockerTools merges this derivation's etc/
  # into the image's /etc, and cont-init script 20-vulkan-icd.sh
  # symlinks it into $HOME/.config/vulkan/.
  vulkan-icd-etc = pkgs.runCommand "vulkan-icd-etc" {} ''
    mkdir -p $out/etc/vulkan/icd.d
    cp ${pkgs.mesa}/share/vulkan/icd.d/*.json $out/etc/vulkan/icd.d/
  '';

  # fix-gpu-renderer.sh, generated at evaluation time. The nixpkgs
  # fetchTarball above is floating, so every evaluation of this file
  # resolves to a different /nix/store hash: a static copy of the script
  # (as previously shipped under supporting_files/gow/opt/) bakes in
  # store paths that are no longer present in the image, leaving
  # /run/opengl-driver, the Vulkan ICD and the locale-archive symlinks
  # dangling. ${pkgs.mesa} / ${pkgs.glibcLocales} are interpolated at
  # evaluation time, so the paths in the script always match the
  # revision this file resolves to. The "opt" content below installs it
  # as /opt/gow/fix-gpu-renderer.sh, which entrypoint.sh sources.
  fix-gpu-renderer = pkgs.writeScript "fix-gpu-renderer.sh" ''
    #!/bin/bash
    MESA=${pkgs.mesa}
    GLIBC_LOCALES=${pkgs.glibcLocales}
    mkdir -p /home/retro/.config/vulkan/icd.d /etc/glvnd/egl_vendor.d
    ln -sf "$MESA/share/vulkan/icd.d/radeon_icd.x86_64.json" \
          /home/retro/.config/vulkan/icd.d/radeon_icd.x86_64.json
    ln -sf "$MESA/share/glvnd/egl_vendor.d/50_mesa.json" \
          /etc/glvnd/egl_vendor.d/50_mesa.json
    mkdir -p /run
    ln -sfnf "$MESA" /run/opengl-driver
    mkdir -p /tmp
    chmod 1777 /tmp
    mkdir -p /dev/input
    ln -s "$GLIBC_LOCALES/lib" /usr
    export LOCALE_ARCHIVE=/usr/lib/locale/locale-archive
  '';

  # Baked Pegasus "Applications" metadata (same content as the moonshine
  # target). One entry per emulator: each game's file: points at the
  # emulator's store-path binary and the collection-level launch: runs
  # {file.path}, so selecting an entry boots that emulator's GUI with no ROM
  # argument and no wrapper. Store paths are interpolated at evaluation time
  # (floating nixpkgs), so they track the pinned emulator packages across
  # rebuilds -- unlike a hand-written copy on the ROM share. A game appears in
  # Pegasus when it belongs to a collection and its file: exists, so no
  # collection-level files: block is needed (matches the per-platform metadata
  # convention). Boxart references resolve against the art baked next to it.
  pegasus-apps-metadata = pkgs.writeText "metadata.pegasus.txt" ''
    collection: Applications
    shortname: app
    launch: {file.path}

    game: Emulators - RPCS3
    file: ${pkgs.rpcs3}/bin/rpcs3
    description: RPCS3 is an open-source Sony PlayStation 3 emulator and debugger written in C++.
    assets.box_front: /opt/cumulus/app/art/rpcs3.jpg

    game: Emulators - Dolphin
    file: ${pkgs.dolphin-emu}/bin/dolphin-emu
    description: Dolphin is an open-source emulator for Nintendo GameCube and Wii.
    assets.box_front: /opt/cumulus/app/art/dolphin.jpg

    game: Emulators - Eden
    file: ${pkgs.eden}/bin/eden
    description: Eden is a high-performance, homebrew-focused Nintendo Switch emulator.
    assets.box_front: /opt/cumulus/app/art/eden.jpg

    game: Emulators - Xenia
    file: ${pkgs.xenia-edge}/bin/xenia_edge
    description: Xenia is an experimental Xbox 360 emulator.
    assets.box_front: /opt/cumulus/app/art/xenia.jpg

    game: Emulators - PCSX2
    file: ${pkgs.pcsx2}/bin/pcsx2-qt
    description: PCSX2 is a free and open-source PlayStation 2 emulator.
    assets.box_front: /opt/cumulus/app/art/pcsx2.jpg

    game: Emulators - Flycast
    file: ${pkgs.flycast}/bin/flycast
    description: Flycast is a self-contained emulator for Dreamcast, Naomi and Atomiswave.
    assets.box_front: /opt/cumulus/app/art/flycast.jpg

    game: Emulators - RMG
    file: ${pkgs.rmg}/bin/RMG
    description: RMG is a Nintendo 64 emulator for Linux.
    assets.box_front: /opt/cumulus/app/art/rmg.jpg

    game: Emulators - XEMU
    file: ${pkgs.xemu}/bin/xemu
    description: xemu is an open-source Xbox emulator based on QEMU.
    assets.box_front: /opt/cumulus/app/art/xemu.jpg
  '';

  # Session setup, generated at evaluation time (like fix-gpu-renderer.sh
  # above) so its store paths always match this build's nixpkgs revision.
  # Two parts, both idempotent and best-effort (never block startup):
  #
  # 1. Point Pegasus at the baked "Applications" metadata via game_dirs.txt.
  #    The metadata + boxart are baked into the image at /opt/cumulus/app, so
  #    a ROM re-sync cannot wipe them; the baked app dir must lead the list
  #    and the legacy /ROMs/app entry is dropped. (The image ships no grep,
  #    so this uses head/sed only.)
  #
  # 2. Auto-maximize new X11 windows: the container session runs no window
  #    manager, so top-level windows open at the app-requested size and can
  #    overflow the streamed screen (RPCS3's gamepad dialog is 1064x996 on a
  #    1280x720 stream, hiding its Save button below the screen edge). Poll
  #    for new top-level windows and resize them to fill the screen once.
  #    Pseudo-windows (compositor, Qt selection owners) and anything under
  #    200px are left alone. Resolution-agnostic; no behavioral change when
  #    no X server is up.
  gow-session-setup = pkgs.writeScript "gow-session-setup.sh" ''
    # ---- Pegasus game_dirs.txt: scan the baked Applications metadata ------
    pg_dir="$HOME/.config/pegasus-frontend"
    mkdir -p "$pg_dir" 2>/dev/null || true
    gd="$pg_dir/game_dirs.txt"
    baked_app="/opt/cumulus/app"
    if [ ! -f "$gd" ]; then
      {
        printf '%s\n' "$baked_app"
        if [ -d /ROMs ]; then
          for d in /ROMs/*/; do
            [ -d "$d" ] || continue
            b=$(basename "$d")
            case "$b" in bios|launchers|roms|app|switch-updates) continue ;; esac
            printf '/ROMs/%s\n' "$b"
          done
        fi
      } > "$gd" 2>/dev/null || true
    fi
    if [ -f "$gd" ]; then
      # The baked app dir must lead the list (idempotent).
      if [ "$(head -n1 "$gd" 2>/dev/null)" != "$baked_app" ]; then
        { printf '%s\n' "$baked_app"; cat "$gd"; } > "$gd.tmp" 2>/dev/null &&
          cat "$gd.tmp" > "$gd" && rm -f "$gd.tmp" || true
      fi
      # Drop the legacy /ROMs/app entry.
      sed -i '/^\/ROMs\/app$/d' "$gd" 2>/dev/null || true
    fi

    # ---- Auto-maximize new windows (the session has no WM) ---------------
    (
      XD=${pkgs.xdotool}/bin/xdotool
      seen=""
      while true; do
        geo=$("$XD" getdisplaygeometry 2>/dev/null)
        if [ -n "$geo" ]; then
          set -- $geo
          sw=$1; sh=$2
          for w in $("$XD" search --name "." 2>/dev/null); do
            case " $seen " in *" $w "*) continue ;; esac
            seen="$seen $w"
            g=$("$XD" getwindowgeometry --shell "$w" 2>/dev/null)
            [ -n "$g" ] || continue
            eval "$g"
            [ -n "$WIDTH" ] && [ -n "$HEIGHT" ] || continue
            [ "$WIDTH" -ge 200 ] 2>/dev/null || continue
            [ "$HEIGHT" -ge 200 ] 2>/dev/null || continue
            nm=$("$XD" getwindowname "$w" 2>/dev/null)
            case "$nm" in
              steamcompmgr*|*"Selection Owner"*) continue ;;
            esac
            "$XD" windowmove "$w" 0 0 2>/dev/null || true
            "$XD" windowsize "$w" "$sw" "$sh" 2>/dev/null || true
          done
        fi
        sleep 0.5
      done
    ) &

    true
  '';

#  dol_retro = import ./emus/dolphin.nix;
in pkgs.dockerTools.buildLayeredImage {
  name = "ghcr.io/t2thev/cumulus-emulation-project";
  tag = "latest";
  contents = [ 
  (pkgs.runCommand "entrypoint" {} ''
    mkdir -p $out
    cp ${./supporting_files/gow/entrypoint.sh} $out/entrypoint.sh
  '')
  (pkgs.runCommand "etc" {} ''
    mkdir -p $out
    cp -r ${./supporting_files/gow/etc} $out/etc
  '')
  # Canned emulator defaults ("canned init"). The trees land in /etc/cumulus-emu
  # and are seeded into $HOME on first boot by /etc/cont-init.d/40-cumulus-canned.sh
  # (installed via the "etc" layer above) calling /etc/cumulus-emu/overall.sh.
  (pkgs.runCommand "cumulus-emu-canned" {} ''
    mkdir -p $out
    mkdir -p $out/etc/cumulus-emu
    cp -r ${./gadgets/root/config} $out/etc/cumulus-emu/config
    cp -r ${./gadgets/root/local} $out/etc/cumulus-emu/local
    cp ${./gadgets/root/overall.sh} $out/etc/cumulus-emu/overall.sh
    chmod +x $out/etc/cumulus-emu/overall.sh
    # PS3FirmwareInstall gadget -> /etc/cumulus-emu/PS3FirmwareInstall/
    # (auto-run on first boot by /etc/cont-init.d/45-ps3-firmware.sh)
    cp -r ${./gadgets/root/PS3FirmwareInstall} $out/etc/cumulus-emu/PS3FirmwareInstall
    chmod +x $out/etc/cumulus-emu/PS3FirmwareInstall/install-ps3-firmware.sh
    # EdenFirmwareInstall gadget -> /etc/cumulus-emu/EdenFirmwareInstall/
    # (auto-run on first boot by /etc/cont-init.d/50-eden-firmware.sh when a
    #  Switch firmware zip is dropped in /ROMs/bios/switch)
    cp -r ${./gadgets/root/EdenFirmwareInstall} $out/etc/cumulus-emu/EdenFirmwareInstall
    chmod +x $out/etc/cumulus-emu/EdenFirmwareInstall/install-eden-firmware.sh
    # XboxHddRestore gadget -> /etc/cumulus-emu/XboxHddRestore/
    # (auto-run at boot by /etc/cont-init.d/90-xbox-hdd.sh; restores XEMU's
    #  hdd image into $HOME from the ROMs volume if it is missing)
    cp -r ${./gadgets/root/XboxHddRestore} $out/etc/cumulus-emu/XboxHddRestore
    chmod +x $out/etc/cumulus-emu/XboxHddRestore/ensure-xbox-hdd.sh
  '')
  (pkgs.runCommand "opt" {} ''
    mkdir -p $out
    cp -r ${./supporting_files/gow/opt} $out/opt
    # cp -r preserves the store path's read-only perms (555 dirs / 444 files),
    # so make the copied tree writable before adding fix-gpu-renderer.sh below.
    chmod -R u+w $out
    # fix-gpu-renderer.sh is generated at evaluation time (see above) so
    # its MESA/glibc-locales store paths always match this build's
    # nixpkgs revision — it cannot be a static file here.
    cp ${fix-gpu-renderer} $out/opt/gow/fix-gpu-renderer.sh
    # Baked Pegasus "Applications" metadata + per-emulator boxart (eval-time
    # store paths, so they track the pinned emulators across rebuilds). The
    # session setup points Pegasus at this dir via game_dirs.txt.
    mkdir -p $out/opt/cumulus/app/art
    cp ${pegasus-apps-metadata} $out/opt/cumulus/app/metadata.pegasus.txt
    cp ${./supporting_files/pegasus/art/dolphin.jpg} $out/opt/cumulus/app/art/dolphin.jpg
    cp ${./supporting_files/pegasus/art/xenia.jpg} $out/opt/cumulus/app/art/xenia.jpg
    cp ${./supporting_files/pegasus/art/rpcs3.jpg} $out/opt/cumulus/app/art/rpcs3.jpg
    cp ${./supporting_files/pegasus/art/eden.jpg} $out/opt/cumulus/app/art/eden.jpg
    cp ${./supporting_files/pegasus/art/pcsx2.jpg} $out/opt/cumulus/app/art/pcsx2.jpg
    cp ${./supporting_files/pegasus/art/rmg.jpg} $out/opt/cumulus/app/art/rmg.jpg
    cp ${./supporting_files/pegasus/art/xemu.jpg} $out/opt/cumulus/app/art/xemu.jpg
    cp ${./supporting_files/pegasus/art/flycast.jpg} $out/opt/cumulus/app/art/flycast.jpg
    # Session setup (eval-time generated): game_dirs.txt seeding + the
    # auto-maximize poll loop. Sourced by startup.sh before the launcher.
    cp ${gow-session-setup} $out/opt/gow/session-setup.sh
  '')
  (pkgs.runCommand "share" {} '' 
    mkdir -p $out
    cp -r ${./supporting_files/gow/share} $out/share
  '')
  (pkgs.runCommand "cfg" {} ''
    mkdir -p $out
    cp -r ${./supporting_files/gow/cfg} $out/cfg
  '')
  # /tmp must exist from container start: the entrypoint sources every
  # /etc/cont-init.d/*.sh before fix-gpu-renderer.sh (which does
  # mkdir -p /tmp), and init gadgets such as PS3FirmwareInstall write
  # /tmp during init. Baked into the image; fix-gpu-renderer.sh's
  # mkdir -p remains as a harmless no-op.
  (pkgs.runCommand "tmp" {} ''
    mkdir -p $out/tmp
    chmod 1777 $out/tmp
  '')


    pkgs.mesa
    pkgs.mesa.opencl
    pkgs.mesa.cross_tools
    pkgs.mesa.spirv2dxil
    pkgs.egl-gbm
    pkgs.vulkan-headers
    pkgs.vulkan-loader
    pkgs.coreutils
    pkgs.curl
    pkgs.ffmpeg
    pkgs.jq
    pkgs.dbus
    pkgs.libGLU
    pkgs.gtk3
    pkgs.sdl2-compat
    pkgs.libdrm
    pkgs.p7zip
    pkgs.qt5.qtbase
    pkgs.qt6.qtbase
    pkgs.wget
    pkgs.x11docker
    pkgs.clinfo
    pkgs.vulkan-tools
    pkgs.libusb1
    pkgs.xz
    pkgs.gosu
    pkgs.gnused
    pkgs.getent
    pkgs.coreutils
    pkgs.shadow
    pkgs.glibc
    pkgs.xwayland
    pkgs.foot
    pkgs.libxcb-cursor
    pkgs.qt6.qtwayland    
    pkgs.findutils
    pkgs.strace
    pkgs.xcb-util-cursor
    pkgs.gamescope
    pkgs.waybar
    pkgs.sway
    pkgs.mangohud
    pkgs.xdpyinfo
    pkgs.xkbcomp
    pkgs.xdotool        # auto-maximize poll loop (opt/gow/session-setup.sh)
    pkgs.xdg-desktop-portal
    pkgs.xdg-desktop-portal-gtk
    pkgs.mako
    pkgs.systemd
    pkgs.fontconfig
    pkgs.glibcLocales

    # Internet access: ping, DNS lookup, and CA certificates for TLS
    pkgs.iputils        # ping (iputils)
    pkgs.dnsutils       # dig / nslookup (bind dnsutils)
    pkgs.cacert         # CA certificates (nss-cacert) for TLS verification

#    etc
#    opt
#    entrypoint
#    share_dir
#    cfg_dir
    vulkan-icd-etc

    # The emulator for this image: has207/xenia-edge fork (branch edge).
    # Package: ./emus/xenia-edge/xenia-edge.nix (overlay: ./overlays/xenia-edge-overlay.nix).
    pkgs.xenia-edge

    pkgs.eden
    pkgs.dolphin-emu
    pkgs.flycast
    pkgs.rpcs3
    pkgs.xemu
    pkgs.rmg
    pkgs.pcsx2

    pkgs.pegasus-frontend

    pkgs.bash
    pkgs.dockerTools.binSh
    pkgs.dockerTools.usrBinEnv
   ];
  config = {
    Cmd = [ "/bin/sh" "/entrypoint.sh" ];
    Env = [
      "PUID=1000"
      "PGID=1000"
      "UMASK=000"
      "UNAME=retro"
      "HOME=/home/retro"
      "TZ=America/Chicago" 
      "NEEDRESTART_SUSPEND=1"
      "LANG=en_US.UTF-8"
      "QT_QPA_PLATFORM=wayland-egl"
    ];
  };
  
}
