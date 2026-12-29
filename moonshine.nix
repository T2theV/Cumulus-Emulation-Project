# Moonshine target: a slim, self-contained headless game-streaming host.
#
# No GOW base reuse: standalone dockerTools image running the moonshine
# GameStream daemon headless. Moonlight clients stream it; the streamable
# apps are Pegasus Frontend (which launches the Roblox/Cordial entry) and
# the direct-launch "Roblox (Cordial)" tile.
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
  # Cordial (Roblox runtime) pulls GTK/WebKitGTK/PipeWire but no unfree
  # packages on current nixos-unstable; allowUnfree stays set so a floating
  # nixpkgs drift cannot kill the tree with a license error (same posture
  # as before, when RPCS3 needed it).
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
	(import ./overlays/cordial-overlay.nix)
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

    # Seed the moonshine config. Overwrite, not cp -n: the app commands carry
    # nix store paths that drift on every rebuild (floating nixpkgs), so a
    # persisted copy points at GC'd paths and apps exit 127 ("command could
    # not be started"). The file is image-generated, so there are no user
    # edits to preserve.
    mkdir -p "$HOME/.config/moonshine"
    cp -f /opt/moonshine/config.toml "$HOME/.config/moonshine/config.toml" 2>/dev/null || true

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
    name = "Roblox"

    [[application]]
    title = "Pegasus"
    command = [ "${pkgs.pegasus-frontend}/bin/pegasus-fe" ]
    # Boxart rendered by Moonlight for this app's tile (the "Pegasus card").
    # Moonlight shows it in a fixed 200x267 area; moonshine fits the image into
    # a 600x801 canvas preserving aspect ratio (see webserver boxart handler).
    boxart = "/opt/moonshine/pegasus-boxart.png"

    [application.env]
    QT_QPA_PLATFORM = "xcb"

    # Roblox via Cordial (open-source Android-APK runtime, runs the official
    # Roblox x86-64 build natively). First run downloads the Roblox Android
    # build into $HOME/.local/share/cordial (the cep-moonshine-home volume,
    # so it persists across restarts).
    [[application]]
    title = "Roblox (Cordial)"
    command = [ "${pkgs.cordial}/bin/cordial" ]
  '';

  # Baked Pegasus "Applications" metadata. One entry per streamable app: the
  # game's file: points at the app's store-path binary and the collection-level
  # launch: runs {file.path}, so selecting an entry boots that app's GUI
  # with no wrapper. Store paths are interpolated at evaluation time
  # (floating nixpkgs), so they track the pinned packages across rebuilds --
  # unlike a hand-written copy on the ROM share. A game appears in Pegasus
  # when it belongs to a collection and its file: exists, so no
  # collection-level files: block is needed (matches the per-platform
  # metadata convention).
  pegasus-apps-metadata = pkgs.writeText "metadata.pegasus.txt" ''
    collection: Applications
    shortname: app
    launch: {file.path}

    game: Roblox
    file: ${pkgs.cordial}/bin/cordial
    description: Roblox, played natively on Linux through Cordial (open-source runtime for Roblox's official Android build).
  '';
in
pkgs.dockerTools.buildLayeredImage {
  name = "ghcr.io/t2thev/cumulus-emulation-project";
  tag = "Roblox";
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

    # CA bundle for outbound TLS verification: the NixOS closure ships no CA
    # store, so every HTTPS handshake (Roblox CDN, website, launcher updates)
    # fails certificate verification. SSL_CERT_FILE below points at this
    # bundle; OpenSSL/Python/curl all honour it.
    pkgs.cacert

    # Busybox: sh + core utilities (replaces coreutils/bash/gnused/etc.).
    pkgs.busybox
    pkgs.dockerTools.usrBinEnv

    # The streamable app: Cordial runs Roblox natively (see the overlay).
    pkgs.cordial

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
      # Outbound TLS verification: OpenSSL/Python/curl honour SSL_CERT_FILE.
      # The closure has no default CA store, so without this every HTTPS
      # connection fails certificate verification (Roblox, github, ...).
      "SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
      # Vulkan ICD selection: the image ships every Mesa ICD (virtio,
      # panfrost, nouveau, intel, ...). The loader probes each one at every
      # device enumeration; the virtio/panfrost ICDs try to connect to the
      # vdrm (virtual DRM) backend, find no virtio-gpu device and no vpipe
      # socket, and spam "MESA: ... failed to connect to vdrm backend" on
      # every probe. Restrict the loader to the ICDs this host actually has:
      # RADV (the AMD GPU) and llvmpipe (software fallback). Update this
      # list if the GPU changes.
      "VK_DRIVER_FILES=/run/opengl-driver/share/vulkan/icd.d/radeon_icd.x86_64.json:/run/opengl-driver/share/vulkan/icd.d/lvp_icd.x86_64.json"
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
      # Make cordial/pegasus/moonshine binaries resolvable by bare name.
      "PATH=${pkgs.busybox}/bin:${pkgs.moonshine}/bin:${pkgs.pegasus-frontend}/bin:${pkgs.p7zip}/bin:${pkgs.cordial}/bin:/bin:/usr/bin:/usr/local/bin"
    ];
  };
}