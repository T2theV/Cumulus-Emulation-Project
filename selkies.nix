# selkies.nix — Selkies streaming image via dockerTools.buildLayeredImage.
#
# Bundles the upstream self-contained glibc release bundle
# (selkies-<ver>-x86_64-linux-gnu.tar.gz) at /opt/selkies with selkies/
# selkies-desktop symlinked onto /usr/bin, plus the foot terminal, Pegasus
# frontend and the emulator set (xenia-edge, eden, dolphin, flycast, rpcs3,
# xemu, rmg, pcsx2) from the repo overlays. Emulator packages come from the
# same nixpkgs revision + overlays as gowbase.nix, so their store paths are
# shared with the GOW images.
#
# Runtime contract:
#   docker run --rm -it --shm-size=2g -p 3001:3001 \
#     --device /dev/dri/renderD128 --device /dev/dri/card0 \
#     ghcr.io/t2thev/selkies:latest
#   - Port 3001: selkies serves its own HTTPS web client (self-signed cert).
#   - GPU: the bundle opens host driver libs (libgbm + vendor) at runtime;
#     without them the session falls back to software rendering.
#   - The default session is the foot terminal on the selkies WAYLAND
#     backend (foot is Wayland-only). The Wayland backend composites
#     headless and runs Xwayland for X11 apps, so the emulators work too:
#       SELKIES_AUTOSTART=rpcs3      (or pegasus-fe, dolphin-emu, ...)
#       SELKIES_WAYLAND=0            (X11/Xvfb backend instead)
#   - Env overrides:
#       PASSWD=<pw>            login password for the web session (REQUIRED —
#                              the server refuses to start without one)
#       SELKIES_AUTOSTART=<cmd> session command (default: foot)
#       SELKIES_WAYLAND=<0|1>  backend selector (default 1 = Wayland)
#       SELKIES_WM=1           built-in window manager (default on)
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

    # Session command: default is the foot terminal; SELKIES_AUTOSTART overrides.
    session="''${SELKIES_AUTOSTART:-foot}"

    # Backend: Wayland by default. foot is Wayland-only; the selkies Wayland
    # backend runs a headless compositor with the built-in WM and Xwayland for
    # X11 apps (the emulators). SELKIES_WAYLAND=0 selects the X11 backend.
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
  ];

  # Runs under fakeroot before the layer tar; lndir does NOT preserve directory
  # modes from the joined store paths, so /tmp's sticky bit and the root-owned
  # /tmp/.X11-unix (which Xvfb insists on) must be set here, not in rootfs.
  fakeRootCommands = ''
    mkdir -p tmp/.X11-unix
    chmod 1777 tmp tmp/.X11-unix
    chown -R 1000:1000 home run
  '';

  config = {
    User = "1000:1000";
    Entrypoint = [ "${startSelkies}/bin/start-selkies" ];
    ExposedPorts = { "3001/tcp" = { }; };
    Env = [
      "PATH=/usr/bin:/bin"
      "HOME=/home/selkies"
      "XDG_RUNTIME_DIR=/run/user/1000"
    ];
  };
}