# Moonshine target: a slim, self-contained headless game-streaming host.
#
# No GOW base reuse: standalone dockerTools image running the moonshine
# GameStream daemon headless. Moonlight clients stream it; the streamable
# app is Pegasus Frontend, which launches the emulators from /ROMs.
#
# Design (user-approved; see plans/cumulus-moonshine-target-plan.md Revision 2):
# - Bubblewrap pinned to 0.12.0, the version upstream moonshine's flake.lock
#   builds against (nixpkgs rev 31ecbaca1bdefa45dffc409f0250bd8039ea0010).
# - Busybox replaces coreutils/bash/gnused/findutils/getent/shadow/gosu;
#   the startup script is busybox ash and gadget scripts run via `sh <script>`.
# - Fixed uid baked via image config User (1000:1000): no gosu/PUID/PGID,
#   no cont-init chain, no user creation.
# - First-boot seeding (canned configs, XEMU files, firmware gadgets) runs
#   best-effort from the startup script; CUMULUS_FW_NO_FOOT=1 skips Foot.
#
# Runtime requirements (docker run):
#   --device /dev/dri/renderD128 --device /dev/dri/card1   (GPU encode + input)
#   --group-add 992 (render) --group-add 44 (video) --group-add 996 (input)
#   unprivileged user namespaces for the bubblewrap app sandbox
#   (add --security-opt seccomp=unconfined --security-opt apparmor=unconfined
#    if the host profile blocks clone)
#   macvlan network for Moonlight discovery (e.g. --ip 192.168.1.11)
#   GameStream ports: TCP 47984/47989/47990, UDP 47998-48010
#   Host GPU must support Vulkan video encoding (e.g. AMD RDNA2+).
let
  nixpkgs = fetchTarball "https://github.com/NixOS/nixpkgs/tarball/nixos-unstable";
  # RPCS3 trips nixpkgs' unfree-license check (license resolves to
  # 'gpl2Only gpl3Plus unfree' on current nixos-unstable), so allow unfree
  # to keep the emulator set (same set as gowbase.nix) evaluating.
  pkgs = import nixpkgs {
    config.allowUnfree = true;
    overlays = [
	# Pin bubblewrap to 0.12.0: the version used by the upstream moonshine repo
	# (hgaiser/moonshine flake.lock pins nixpkgs rev 31ecbaca1bdefa45dffc409f0250bd8039ea0010,
	# whose bubblewrap is 0.12.0). Overridden globally so moonshine's wrapper too.
	(final: prev: {
	  bubblewrap = prev.bubblewrap.overrideAttrs (old: {
	    version = "0.12.0";
	    src = prev.fetchFromGitHub {
	      owner = "containers";
	      repo = "bubblewrap";
	      rev = "v0.12.0";
	      hash = "sha256-VnhJ5bej3/GTHcU8+AkyR7f3J0KKDuoc94SFxo4grhk=";
	    };
	  });
	})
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

  # Startup script (busybox ash). Store paths are interpolated at evaluation
  # time (floating nixpkgs => never bake static paths into scripts). Shell
  # variables use bare $VAR / $@ forms only (no ${...}) so there is no
  # ambiguity with nix interpolation.
  startup-script = pkgs.writeScript "start-moonshine.sh" ''
    #!/bin/sh
    # Cumulus Moonshine -- slim headless startup. Runs as the baked uid 1000.
    if [ -z "$HOME" ]; then HOME=/home/moonshine; fi
    export HOME
    if [ -z "$XDG_RUNTIME_DIR" ]; then XDG_RUNTIME_DIR=/run/user/1000; fi
    mkdir -p "$XDG_RUNTIME_DIR" "$HOME/.config" 2>/dev/null || true
    # The baked /run/user/1000 is root-owned 0755: the nix build sandbox cannot
    # chown to uid 1000 and store permissions normalise away the write bits, so
    # uid 1000 cannot write it. Fall back to a writable runtime dir under $HOME
    # (a mounted volume), then /dev/shm.
    if [ ! -w "$XDG_RUNTIME_DIR" ]; then
      for cand in "$HOME/.xdg-runtime" /dev/shm; do
        mkdir -p "$cand" 2>/dev/null || continue
        if [ -w "$cand" ]; then XDG_RUNTIME_DIR="$cand"; break; fi
      done
    fi
    export XDG_RUNTIME_DIR
    chmod 700 "$XDG_RUNTIME_DIR" 2>/dev/null || true

    # Smithay binds its X11 sockets under /tmp/.X11-unix but never creates the
    # directory itself; without it the Xwayland spawn fails with AddrInUse.
    mkdir -p /tmp/.X11-unix
    chmod 1777 /tmp/.X11-unix 2>/dev/null || true

    # Vulkan ICD discovery: this loader generation searches XDG locations
    # first ($HOME/.config/vulkan/icd.d), then /run/opengl-driver/share
    # (symlinked to mesa by the baked fs-layout layer).
    if [ ! -e "$HOME/.config/vulkan/icd.d" ]; then
      mkdir -p "$HOME/.config/vulkan"
      ln -s /run/opengl-driver/share/vulkan/icd.d "$HOME/.config/vulkan/icd.d"
    fi

    # Session D-Bus (best effort; launched applications may expect it).
    if [ -z "$DBUS_SESSION_BUS_ADDRESS" ]; then
      eval `${pkgs.dbus}/bin/dbus-launch --sh-syntax` 2>/dev/null || true
    fi

    # Seed the moonshine config (cp -n preserves user edits across restarts).
    mkdir -p "$HOME/.config/moonshine"
    cp -n /opt/moonshine/config.toml "$HOME/.config/moonshine/config.toml" 2>/dev/null || true

    # ---- Pegasus game_dirs.txt: scan the baked Applications metadata ------
    # The emulator-GUI launcher metadata is baked into the image at
    # /opt/cumulus/app (store paths interpolated at build time), so a ROM
    # re-sync cannot wipe it. Point Pegasus at it: game_dirs.txt must lead with
    # the baked app dir; the legacy /ROMs/app entry is dropped. Seed a default
    # list on first boot. Idempotent; custom platform entries survive.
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
      } > "$gd"
    fi
    if ! head -n1 "$gd" 2>/dev/null | grep -qx "$baked_app"; then
      { printf '%s\n' "$baked_app"; cat "$gd"; } > "$gd.tmp"
      cat "$gd.tmp" > "$gd"; rm -f "$gd.tmp"
    fi
    if grep -qx '/ROMs/app' "$gd"; then
      grep -vx '/ROMs/app' "$gd" > "$gd.tmp"
      cat "$gd.tmp" > "$gd"; rm -f "$gd.tmp"
    fi

    # First-boot seeding, mirroring the GOW cont-init chain (40/42/45/50/90).
    # All best-effort: a failure must never block moonshine. CUMULUS_FW_NO_FOOT
    # is set in the image Env so gadget installers skip the Foot window.
    if [ -f /etc/cumulus-emu/overall.sh ]; then
      sh /etc/cumulus-emu/overall.sh || true
    fi
    if [ -f /etc/cumulus-emu/xemu-files.sh ]; then
      sh /etc/cumulus-emu/xemu-files.sh || true
    fi
    ps3_flash="$HOME/.config/rpcs3/dev_flash"
    if [ ! -d "$ps3_flash/vsh" ] && [ ! -d "$ps3_flash/sys" ] && [ -f /etc/cumulus-emu/PS3FirmwareInstall/install-ps3-firmware.sh ]; then
      CUMULUS_FW_NO_PAUSE=1 sh /etc/cumulus-emu/PS3FirmwareInstall/install-ps3-firmware.sh || true
    fi
    eden_reg="$HOME/.local/share/eden/nand/system/Contents/registered"
    if ! ls "$eden_reg"/*.nca "$eden_reg"/*.NCA >/dev/null 2>&1; then
      if ls /ROMs/bios/switch/*.zip /ROMs/bios/switch/*.ZIP /ROMs/bios/switch/*.7z >/dev/null 2>&1 && [ -f /etc/cumulus-emu/EdenFirmwareInstall/install-eden-firmware.sh ]; then
        CUMULUS_FW_NO_PAUSE=1 FIRMWARE_DIR=/ROMs/bios/switch KEYS_DIR=/ROMs/bios/switch sh /etc/cumulus-emu/EdenFirmwareInstall/install-eden-firmware.sh || true
      fi
    fi
    if [ ! -f "$HOME/xbox_hdd.qcow2" ] && [ -f /etc/cumulus-emu/XboxHddRestore/ensure-xbox-hdd.sh ]; then
      sh /etc/cumulus-emu/XboxHddRestore/ensure-xbox-hdd.sh || true
    fi

    # ---- Controller/gamepad device plumbing (devtmpfs + udevd) -----------
    # Docker bakes a static tmpfs at /dev with no hotplug and runs no udevd, so
    # the virtual gamepad node the streamed controller maps to never appears and
    # the CUSE uinput-proxy node is never created: the gamepad reaches moonshine
    # fine, but the sandbox never gets an input node. Best effort (needs
    # root/CAP_SYS_ADMIN, which the privileged runtime provides):
    #   1. Mount devtmpfs over /dev so the kernel creates hotplug nodes, then
    #      re-establish the /dev/pts and /dev/shm mounts it shadows.
    #   2. Expose the /lib udev rules under /etc (udevd reads /etc, not /lib).
    #   3. Start systemd-udevd so uevents are processed and rules applied.
    if ! grep -q '^devtmpfs /dev ' /proc/mounts 2>/dev/null; then
      if mount -t devtmpfs -o mode=0755 devtmpfs /dev 2>/dev/null; then
        mkdir -p /dev/pts /dev/shm 2>/dev/null || true
        mount -t devpts -o gid=5,mode=620 devpts /dev/pts 2>/dev/null || true
        mount -t tmpfs -o mode=1777,nosuid,nodev tmpfs /dev/shm 2>/dev/null || true
      fi
    fi
    if [ -d /lib/udev/rules.d ]; then
      mkdir -p /etc/udev/rules.d /run/udev 2>/dev/null || true
      for r in /lib/udev/rules.d/*.rules; do
        [ -e "$r" ] || continue
        b=$(basename "$r")
        [ -e "/etc/udev/rules.d/$b" ] || ln -s "$r" "/etc/udev/rules.d/$b" 2>/dev/null || true
      done
    fi
    if [ -x ${pkgs.systemdMinimal}/lib/systemd/systemd-udevd ]; then
      ${pkgs.systemdMinimal}/lib/systemd/systemd-udevd 2>/dev/null &
      sleep 1
      ${pkgs.systemdMinimal}/bin/udevadm trigger --action=add 2>/dev/null || true
      ${pkgs.systemdMinimal}/bin/udevadm settle 2>/dev/null || true
    fi

    # ---- X11 auth cookie (fix for Qt/XCB apps like Dolphin) --------------
    # ferriscope spawns `Xwayland` via $PATH and passes no -auth, so the X
    # server loads zero cookies and refuses every X client with
    # "Authorization required, but no authorization protocol specified".
    # Dolphin forces QT_QPA_PLATFORM=xcb internally (dolphin-emu #11807)
    # and dies with SIGABRT. Fix both ends of the auth exchange:
    #   1. Write one MIT-MAGIC-COOKIE-1 entry (family FamilyWild with an
    #      empty address and display number matches any client lookup; the
    #      server compares cookie data only, and re-stats the file per
    #      connection, so no restart is needed after edits).
    #   2. Wrap the Xwayland binary itself with a script that execs the
    #      real binary with `-auth <cookie>`, and export XAUTHORITY so
    #      the emulator children Pegasus launches present the same cookie.
    #      The sandbox binds /, so $HOME/.Xauthority is visible to them.
    xauth_file="$HOME/.Xauthority"
    if [ ! -s "$xauth_file" ]; then
      {
        printf '\377\377\000\000\000\000\000\022MIT-MAGIC-COOKIE-1\000\020'
        ${pkgs.busybox}/bin/busybox head -c 16 /dev/urandom
      } > "$xauth_file"
      chmod 600 "$xauth_file" 2>/dev/null || true
    fi
    export XAUTHORITY="$xauth_file"

    # The moonshine wrapper --prefixes the real xwayland/bin to the FRONT of
    # PATH, so a shim directory added here always loses the race. Wrap the
    # binary in place instead: move the real Xwayland aside and leave a
    # script that appends `-auth <cookie>`. Every launch, whatever the PATH
    # order, then authenticates. The store dir is writable in the container
    # root (overlayfs copy-up); both guards make this idempotent/repairable.
    xw_dir="${pkgs.xwayland}/bin"
    if [ ! -e "$xw_dir/.Xwayland-real" ]; then
      ${pkgs.busybox}/bin/busybox mv "$xw_dir/Xwayland" "$xw_dir/.Xwayland-real" 2>/dev/null || true
    fi
    if [ ! -e "$xw_dir/Xwayland" ] && [ -e "$xw_dir/.Xwayland-real" ]; then
      printf '#!/bin/sh\nexec %s/.Xwayland-real "$@" -auth %s\n' "$xw_dir" "$xauth_file" > "$xw_dir/Xwayland"
      chmod 755 "$xw_dir/Xwayland"
    fi

    # ---- Auto-maximize new windows (the session has no window manager) ---
    # ferriscope/steamcompmgr only composite; nothing manages windows, so
    # every top-level window opens at the size the app requests and can
    # overflow the streamed screen (RPCS3's gamepad dialog is 1064x996 on a
    # 1280x720 stream, hiding its Save button below the screen edge). Poll
    # for new top-level windows and resize them to fill the screen once.
    # Pseudo-windows (compositor, Qt selection owners) and anything under
    # 200px are left alone. Resolution-agnostic: queries the display size.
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

    exec ${pkgs.moonshine}/bin/moonshine "$@"
  '';

  # Moonshine config, generated at evaluation time. The application list
  # points Pegasus at its absolute store-path binary. Qt apps run on the
  # X11/Xwayland platform (QT_QPA_PLATFORM=xcb): the startup script hands
  # every X client a cookie (XAUTHORITY) and launches Xwayland with -auth,
  # so XCB clients authenticate -- needed for Pegasus itself and for
  # Dolphin, which forces QT_QPA_PLATFORM=xcb internally (dolphin-emu
  # #11807). It also matches the "-platform xcb" flag some Pegasus
  # metadata files carry, so a ROM re-sync cannot reintroduce a platform
  # mismatch. The startup script seeds this into
  # $HOME/.config/moonshine/config.toml at boot.
  moonshine-config = pkgs.writeText "moonshine-config.toml" ''
    name = "Cumulus Moonshine"

    [[application]]
    title = "Pegasus"
    command = [ "${pkgs.pegasus-frontend}/bin/pegasus-fe" ]
    # Boxart rendered by Moonlight for this app's tile (the "Pegasus card").
    # Moonlight shows it in a fixed 200x267 area; moonshine fits the image into
    # a 600x801 canvas preserving aspect ratio (see webserver boxart handler).
    boxart = "/opt/moonshine/pegasus-boxart.png"

    [application.env]
    QT_QPA_PLATFORM = "xcb"

    # Direct-launch emulator shortcuts. Each tile boots that emulator's GUI
    # with no ROM argument, mirroring the Pegasus Applications metadata. The
    # X11/audio env (DISPLAY, XAUTHORITY, QT_QPA_PLATFORM, PULSE_SERVER) comes
    # from the image Env plus moonshine's make_envs, so no per-app env is
    # needed. Boxart reuses the baked standalone covers under /opt/cumulus/app.
    [[application]]
    title = "RPCS3"
    command = [ "${pkgs.rpcs3}/bin/rpcs3" ]
    boxart = "/opt/cumulus/app/art/rpcs3.jpg"

    [[application]]
    title = "Dolphin"
    command = [ "${pkgs.dolphin-emu}/bin/dolphin-emu" ]
    boxart = "/opt/cumulus/app/art/dolphin.jpg"

    [[application]]
    title = "Eden"
    command = [ "${pkgs.eden}/bin/eden" ]
    boxart = "/opt/cumulus/app/art/eden.jpg"

    [[application]]
    title = "Xenia"
    command = [ "${pkgs.xenia-edge}/bin/xenia_edge" ]
    boxart = "/opt/cumulus/app/art/xenia.jpg"

    [[application]]
    title = "PCSX2"
    command = [ "${pkgs.pcsx2}/bin/pcsx2-qt" ]
    boxart = "/opt/cumulus/app/art/pcsx2.jpg"

    [[application]]
    title = "Flycast"
    command = [ "${pkgs.flycast}/bin/flycast" ]
    boxart = "/opt/cumulus/app/art/flycast.jpg"

    [[application]]
    title = "RMG"
    command = [ "${pkgs.rmg}/bin/RMG" ]
    boxart = "/opt/cumulus/app/art/rmg.jpg"

    [[application]]
    title = "XEMU"
    command = [ "${pkgs.xemu}/bin/xemu" ]
    boxart = "/opt/cumulus/app/art/xemu.jpg"

    # Audio-test app: boots xemu so SDL/PulseAudio audio can be verified in
    # a real streaming session. The audio path only activates once a client
    # sends RTSP ANNOUNCE, so the test must be run from a Moonlight client,
    # not the HTTP /launch API.
    [[application]]
    title = "xemu-audio-test"
    command = [ "${pkgs.xemu}/bin/xemu", "-dvd_path", "/ROMs/xbox/GoldenEye - Rogue Agent (USA).iso" ]
    stdout = "inherit"
    stderr = "inherit"
  '';

  # Baked Pegasus "Applications" metadata. One entry per emulator: each game's
  # file: points at the emulator's store-path binary and the collection-level
  # launch: runs {file.path}, so selecting an entry boots that emulator's GUI
  # with no ROM argument and no wrapper. Store paths are interpolated at
  # evaluation time (floating nixpkgs), so they track the pinned emulator
  # packages across rebuilds -- unlike a hand-written copy on the ROM share.
  # A game appears in Pegasus when it belongs to a collection and its file:
  # exists, so no collection-level files: block is needed (matches the
  # per-platform metadata convention).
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
in
pkgs.dockerTools.buildLayeredImage {
  name = "ghcr.io/t2thev/cumulus-emulation-project";
  tag = "moonshine";
  contents = [
    # Streaming server + its sandbox (bubblewrap pinned to 0.12.0, matching the
    # upstream moonshine flake) + Xwayland. moonshine's nixpkgs wrapper also
    # puts bwrap/xwayland on PATH.
    pkgs.moonshine
    pkgs.bubblewrap
    pkgs.xwayland

    # The streamable frontend.
    pkgs.pegasus-frontend

    # GPU stack: mesa provides the radeon Vulkan ICD (discovered via the baked
    # /run/opengl-driver symlink); vulkan-loader resolves it.
    pkgs.mesa
    pkgs.vulkan-loader

    # Session bus for launched applications.
    pkgs.dbus

    # systemd-udevd + udevadm: the startup script runs systemd-udevd so kernel
    # hotplug uevents are processed and moonshine's input udev rules apply
    # (virtual gamepad + CUSE uinput-proxy device nodes reach the sandbox).
    pkgs.systemdMinimal

    # Firmware gadgets need 7z; locales/fonts for Qt applications.
    pkgs.p7zip
    pkgs.glibcLocales
    pkgs.fontconfig

    # Busybox: sh + core utilities (replaces coreutils/bash/gnused/etc.).
    pkgs.busybox
    pkgs.dockerTools.usrBinEnv

    # The emulators for this image (same set as gowbase.nix).
    # Package: ./emus/xenia-edge/xenia-edge.nix (overlay: ./overlays/xenia-edge-overlay.nix).
    pkgs.xenia-edge
    pkgs.eden
    pkgs.dolphin-emu
    pkgs.flycast
    pkgs.rpcs3
    pkgs.xemu
    pkgs.rmg
    pkgs.pcsx2

    # Baked filesystem layout: runtime dirs, user/group entries, GPU symlinks,
    # busybox applet symlinks, and the startup script + config.
    (pkgs.runCommand "fs-layout" {} ''
      mkdir -p $out/run/user/1000 $out/home/moonshine $out/tmp $out/bin $out/etc/glvnd/egl_vendor.d $out/opt/moonshine
      # The nix build sandbox cannot chown to uid 1000 (EPERM), so the runtime
      # dirs are world-writable instead of uid-owned; the baked User=1000:1000
      # then writes inside them freely.
      chmod 0777 $out/run $out/run/user $out/run/user/1000 $out/home $out/home/moonshine
      chmod 1777 $out/tmp
      # This Vulkan loader generation searches /run/opengl-driver/share.
      ln -sfn ${pkgs.mesa} $out/run/opengl-driver
      ln -s ${pkgs.mesa}/share/glvnd/egl_vendor.d/50_mesa.json $out/etc/glvnd/egl_vendor.d/50_mesa.json
      printf 'moonshine:x:1000:1000:Cumulus Moonshine:/home/moonshine:/bin/sh\n' > $out/etc/passwd
      # alsa-lib resolves the "audio" group by name (getgrnam) while opening
      # /dev/snd; a missing entry makes SDL audio init fail (xemu: Invalid
      # argument). gid 29 matches the host audio group owning the passed-in nodes.
      printf 'moonshine:x:1000:\naudio:x:29:\n' > $out/etc/group
      ln -s ${pkgs.busybox}/bin/busybox $out/bin/busybox
      for a in sh ln cp mv rm mkdir rmdir chmod chown cat echo id ls sleep ps; do
        ln -s busybox $out/bin/$a
      done
      cp ${startup-script} $out/opt/moonshine/start.sh
      cp ${moonshine-config} $out/opt/moonshine/config.toml
      # Boxart (app icon) shown by Moonlight for the Pegasus card. Sourced from
      # the repo's icons/ folder (user's final icon, 628x888 ~ 200:267 ratio).
      cp ${./supporting_files/icons/Cumulus_Scaled.png} $out/opt/moonshine/pegasus-boxart.png
      # Baked Pegasus "Applications" metadata (eval-time store paths, so it
      # tracks the pinned emulators across rebuilds). The startup script points
      # Pegasus at this dir via game_dirs.txt.
      mkdir -p $out/opt/cumulus/app
      cp ${pegasus-apps-metadata} $out/opt/cumulus/app/metadata.pegasus.txt
      # Per-emulator boxart for the Pegasus Applications cards (from the user's
      # icon-branch uploads: Dolphin, Xenia, RPCS3, Eden, PCSX2, RMG, XEMU).
      # Baked next to the metadata so the assets.box_front: paths resolve
      # inside the image.
      mkdir -p $out/opt/cumulus/app/art
      cp ${./supporting_files/pegasus/art/dolphin.jpg} $out/opt/cumulus/app/art/dolphin.jpg
      cp ${./supporting_files/pegasus/art/xenia.jpg} $out/opt/cumulus/app/art/xenia.jpg
      cp ${./supporting_files/pegasus/art/rpcs3.jpg} $out/opt/cumulus/app/art/rpcs3.jpg
      cp ${./supporting_files/pegasus/art/eden.jpg} $out/opt/cumulus/app/art/eden.jpg
      cp ${./supporting_files/pegasus/art/pcsx2.jpg} $out/opt/cumulus/app/art/pcsx2.jpg
      cp ${./supporting_files/pegasus/art/rmg.jpg} $out/opt/cumulus/app/art/rmg.jpg
      cp ${./supporting_files/pegasus/art/xemu.jpg} $out/opt/cumulus/app/art/xemu.jpg
      cp ${./supporting_files/pegasus/art/flycast.jpg} $out/opt/cumulus/app/art/flycast.jpg
      chmod 755 $out/opt/moonshine/start.sh
    '')

    # Canned emulator defaults + firmware/XEMU gadgets, seeded best-effort by
    # the startup script (mirrors GOW cont-init 40/42/45/50/90).
    (pkgs.runCommand "cumulus-emu-canned" {} ''
      mkdir -p $out/etc/cumulus-emu
      cp -r ${./gadgets/root/config} $out/etc/cumulus-emu/config
      cp -r ${./gadgets/root/local} $out/etc/cumulus-emu/local
      cp ${./gadgets/root/overall.sh} $out/etc/cumulus-emu/overall.sh
      chmod +x $out/etc/cumulus-emu/overall.sh
      cp ${./supporting_files/gow/etc/cont-init.d/42-xemu-files.sh} $out/etc/cumulus-emu/xemu-files.sh
      chmod +x $out/etc/cumulus-emu/xemu-files.sh
      cp -r ${./gadgets/root/PS3FirmwareInstall} $out/etc/cumulus-emu/PS3FirmwareInstall
      chmod +x $out/etc/cumulus-emu/PS3FirmwareInstall/install-ps3-firmware.sh
      cp -r ${./gadgets/root/EdenFirmwareInstall} $out/etc/cumulus-emu/EdenFirmwareInstall
      chmod +x $out/etc/cumulus-emu/EdenFirmwareInstall/install-eden-firmware.sh
      cp -r ${./gadgets/root/XboxHddRestore} $out/etc/cumulus-emu/XboxHddRestore
      chmod +x $out/etc/cumulus-emu/XboxHddRestore/ensure-xbox-hdd.sh
    '')
  ];
  config = {
    Cmd = [ "/opt/moonshine/start.sh" ];
    User = "1000:1000";
    WorkingDir = "/home/moonshine";
    Env = [
      "HOME=/home/moonshine"
      "XDG_RUNTIME_DIR=/run/user/1000"
      "TZ=America/Chicago"
      "LANG=en_US.UTF-8"
      "LOCALE_ARCHIVE=${pkgs.glibcLocales}/lib/locale/locale-archive"
      # Gadget firmware installers skip the Foot window (no foot in image).
      "CUMULUS_FW_NO_FOOT=1"
      # X11/audio environment for GUI processes started OUTSIDE a moonshine
      # session (e.g. `docker exec`-ing a Dolphin GUI into the session's
      # Xwayland). Moonshine sets DISPLAY/PULSE_SERVER for the applications it
      # launches itself (session/application.rs make_envs), but exec'd
      # processes only see the container env, so bake the same values here:
      # - DISPLAY=:0         the session Xwayland display (ferriscope's X0).
      # - XAUTHORITY         the cookie the startup script writes at
      #   $HOME/.Xauthority; the wrapped Xwayland is launched with -auth on it.
      # - QT_QPA_PLATFORM    forces the Qt X11 backend (matches the Pegasus
      #   application env; Dolphin forces xcb internally regardless).
      # - PULSE_SERVER       moonshine's default pulse socket path; the socket
      #   only exists while a session is bound (accept loop after ANNOUNCE).
      "DISPLAY=:0"
      "XAUTHORITY=/home/moonshine/.Xauthority"
      "QT_QPA_PLATFORM=xcb"
      "PULSE_SERVER=unix:/run/user/1000/moonshine/pulse/native"
      # Make emulator/pegasus/moonshine binaries resolvable by bare name.
      "PATH=${pkgs.busybox}/bin:${pkgs.moonshine}/bin:${pkgs.pegasus-frontend}/bin:${pkgs.p7zip}/bin:${pkgs.xenia-edge}/bin:${pkgs.eden}/bin:${pkgs.dolphin-emu}/bin:${pkgs.flycast}/bin:${pkgs.rpcs3}/bin:${pkgs.xemu}/bin:${pkgs.rmg}/bin:${pkgs.pcsx2}/bin:/bin:/usr/bin:/usr/local/bin"
    ];
  };
}