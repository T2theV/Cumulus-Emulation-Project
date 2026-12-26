# webstation.nix — TARGET: the RomM webstation streaming image.
#
# The selkies target image (same emulator set, cumulus init) PLUS the
# romm-broker session broker, so a running RomM instance can drive the
# emulators in this image over the Selkies/WebRTC route. No desktop frontend:
# the session is a keep-alive the broker launches emulators into (2026-12-26).
#
# Topology (mirrors the upstream romm-broker docker image, 2026-12-25):
#   nginx (container port 3000, published by the caller) is the single public
#   origin and proxies:
#     /streaming/stream/ -> 127.0.0.1:8082  selkies session (internal listener:
#                          loopback HTTP, no basic auth; SUBFOLDER=/streaming/stream/)
#     /streaming/api/    -> 127.0.0.1:8000  romm-broker API
#     /streaming/ws/     -> 127.0.0.1:8000  romm-broker websocket
#     /streaming/        -> 127.0.0.1:8000  romm-broker room frontend
#   The room frontend embeds the stream as the RELATIVE iframe src
#   "stream/#token=...", which is why selkies' subfolder must be
#   /streaming/stream/ and everything shares one origin. RomM drives the
#   broker API with X-Broker-Secret (= BROKER_SECRET below); the broker pushes
#   per-seat tokens to selkies' control API with the master token (secure mode).
#
# Build:
#   nix-build webstation.nix
#   # ghcr.io/t2thev/cumulus-emulation-project:webstation
#
# Runtime contract (single public port; adjustments applied 2026-12-25):
#   docker run -d --name cep-webstation --shm-size=2g -p 3010:3000 \
#     --user 1000:1000 --group-add 992 --group-add 44 --group-add 29 \
#     --device /dev/dri/renderD128 --device /dev/dri/card1 \
#     -v /home/tim/storage/games:/ROMs \
#     -v /home/tim/storage/romshare:/romm/library:ro \
#     ghcr.io/t2thev/cumulus-emulation-project:webstation
# (group-add: render/video/audio GIDs on the homelab host; without them the
# non-root session cannot open the GPU or the sound card. card1 is the amdgpu
# card on the homelab host — card0 is the QXL virtual card and is useless.)
#   - Port 3000 (container): the nginx front — room UI, broker API/WS, stream.
#   - /ROMs: firmware install source for the cumulus init (bios/ps3, ...).
#   - /romm/library: mount the RomM library (platform-slug folders) here; the
#     broker activates only paths under this root (ROM_ROOT=/romm/library).
#   - PASSWD: optional in internal-listener mode (basic auth is off); the
#     control plane is protected by SELKIES_MASTER_TOKEN instead.
#   - RomM side (config.yml `streaming.containers`): protocol webstation,
#     host http://<host-ip>:3010, subfolder /streaming, broker_secret =
#     BROKER_SECRET below. See /opt/data/plans/romm-selkies-webstation-plan.md.
let
  # Same nixpkgs revision and overlays as selkies.nix/gowbase.nix, plus the
  # romm-broker overlay (broker + pyfatx + frontend, pinned in
  # overlays/romm-broker-src.json).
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
      (import ./overlays/romm-broker-overlay.nix)
    ];
  };

  # Shared first-boot init (canned defaults + firmware gadgets); the same
  # derivation and script are used by selkies.nix.
  cumulus = import ./supporting_files/cumulus-init.nix { inherit pkgs; root = ./.; };

  # nginx front: the upstream package with our config replacing the default.
  # The package keeps its config under $out/conf (no etc/), so plant the
  # runtime layout here: /etc/nginx/nginx.conf + /etc/nginx/mime.types (the
  # config includes mime.types; the merged image tree lands them at /etc).
  nginxFront = pkgs.symlinkJoin {
    name = "webstation-nginx-front";
    paths = [ pkgs.nginx ];
    postBuild = ''
      mkdir -p $out/etc/nginx $out/etc/nginx/tls
      cp ${./supporting_files/webstation/nginx.conf} $out/etc/nginx/nginx.conf
      cp ${./supporting_files/webstation/tls/cert.pem} $out/etc/nginx/tls/cert.pem
      cp ${./supporting_files/webstation/tls/key.pem} $out/etc/nginx/tls/key.pem
      # The nginx worker runs as uid 1000; a 0600 root-owned key would be
      # unreadable by it.
      chmod 0644 $out/etc/nginx/tls/key.pem
      cp ${pkgs.nginx}/conf/mime.types $out/etc/nginx/mime.types
    '';
  };

  # Build-time secrets (rotate with -e at runtime if desired):
  #   brokerSecret     -> BROKER_SECRET (X-Broker-Secret from RomM)
  #   selkiesMaster    -> SELKIES_MASTER_TOKEN (broker -> selkies control plane)
  brokerSecret = "5ab0539c451e4120f75a30467ff3c913616fc8f2b19ee08e86ae6642c20ebd98";
  selkiesMaster = "4616e5d5498d304c0742cffc06e6ba2b61278be3850b5d23aafcce3efd38ca0c";

  # Target init, appended after the cumulus init. Best-effort and backgrounded:
  # the session starts regardless.
  wsInit = ''
    # 4. nginx front (single origin; supporting_files/webstation/nginx.conf).
    #    -c is explicit: the compiled-in default would read the package's own
    #    conf/nginx.conf from its store path, not ours.
    if command -v nginx >/dev/null 2>&1; then
      nginx -c /etc/nginx/nginx.conf >> /tmp/nginx.log 2>&1 || selkies_log "nginx failed to start"
      selkies_log "nginx front started (container port 3000)"
    else
      selkies_log "nginx not found on PATH (nonfatal)"
    fi

    # 5. romm-broker: session broker for RomM-driven streaming. Backgrounded;
    #    logs to /tmp/romm-broker.log.
    if command -v webstation-broker >/dev/null 2>&1; then
      webstation-broker >> /tmp/romm-broker.log 2>&1 &
      selkies_log "romm-broker started (logs: /tmp/romm-broker.log)"
    else
      selkies_log "romm-broker not found on PATH (nonfatal)"
    fi

    # 6. Expose the selkies session environment where the broker reads it.
    #    Selkies (session mode) writes the session env to a per-session dir,
    #    /run/user/1000/selkies-session-XXXX/selkies-session-env.json, while
    #    the broker reads $XDG_RUNTIME_DIR/selkies-session-env.json. Without
    #    this the broker never learns the session's display and falls back to
    #    wayland-0/:0, so emulators render outside the streamed session
    #    (black screen; observed 2026-12-25). The wayland socket is symlinked
    #    too: the session env names wayland-1 but the broker's own
    #    XDG_RUNTIME_DIR (/run/user/1000) wins in the merged env, so the
    #    socket must resolve there as well.
    (
      i=0
      sd=""
      while [ "$i" -lt 60 ]; do
        sd=$(ls -d /run/user/1000/selkies-session-* 2>/dev/null | head -1)
        [ -n "$sd" ] && break
        i=$((i+1))
        sleep 1
      done
      if [ -n "$sd" ]; then
        ln -sfn "$sd/selkies-session-env.json" /run/user/1000/selkies-session-env.json
        for w in "$sd"/wayland-*; do
          [ -e "$w" ] && ln -sfn "$w" "/run/user/1000/$(basename "$w")"
        done
        selkies_log "session env exposed from $sd"
      else
        selkies_log "no selkies session dir found after 60s (nonfatal)"
      fi
    ) &
  '';
in
import ./supporting_files/selkies/default.nix {
  inherit pkgs;
  name = "ghcr.io/t2thev/cumulus-emulation-project";
  tag = "webstation";
  # No desktop frontend: the session is a keep-alive the broker launches
  # emulators into (SELKIES_AUTOSTART overrides it per-container).
  defaultSession = "sleep infinity";
  # Loopback-only selkies behind the nginx front (see topology above).
  internalListener = true;
  extraContents = [
    # Audio: for an isolated session selkies starts its own sound server by
    # searching PATH (crates/selkies/src/commands/session.rs, sound()): the
    # first of PipeWire (+ wireplumber + pipewire-pulse) and PulseAudio that
    # comes up. Without any of them the session is silent ("no sound server
    # came up", observed 2026-12-26). dbus is deliberately NOT included:
    # nixpkgs ships an empty /etc/dbus-1/session.conf stub and dbus-daemon
    # 1.16.6 then fails ("needs one or more <listen> elements"), which makes
    # selkies wrap the desktop in dbus-run-session and loop it (exit 127).
    # pipewire serves audio fine without a bus (verified 2026-12-26).
    pkgs.pipewire        # pipewire + pipewire-pulse
    pkgs.wireplumber     # the PipeWire session manager sound() looks for
    pkgs.pulseaudio      # fallback sound server (module-always-sink)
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
    # xdotool: the broker's window-focus helper (dolphin/flycast/ppspp).
    pkgs.xdotool
    # Canned emulator defaults + firmware gadgets (/etc/cumulus-emu).
    cumulus.cumulusEmuCanned
    # RomM webstation session broker (+ pyfatx via closure) and its room
    # frontend (vite dist -> /usr/share/webstation-broker/www).
    pkgs.romm-broker
    pkgs.romm-broker-frontend
    # nginx front.
    nginxFront
  ];
  extraEnv = [
    # Gadget installers: never open the Foot window (headless mode).
    "CUMULUS_FW_NO_FOOT=1"
    # romm-broker (webstation_broker/settings.py, read 2026-12-25): bind all
    # interfaces (the nginx front dials it), secret-protected API (no dev
    # mode), library root = the mounted RomM library, standard subfolder.
    "BROKER_HOST=0.0.0.0"
    "BROKER_PORT=8000"
    "BROKER_SECRET=${brokerSecret}"
    "ROM_ROOT=/romm/library"
    "SUBFOLDER=/streaming/"
    # selkies: internal listener under the front's stream subfolder, control
    # URL the broker dials for token pushes, secure mode via the master token,
    # and the room page (same origin) may frame the stream.
    "SELKIES_SUBFOLDER=/streaming/stream/"
    "SELKIES_CONTROL_URL=http://127.0.0.1:8082/streaming/stream"
    "SELKIES_MASTER_TOKEN=${selkiesMaster}"
    # The broker's room page is framed by RomM's own origin (the streaming UI
    # embeds the room URL in an iframe).
    "BROKER_FRAME_ANCESTORS=http://192.168.1.180:3000"
    # Broker emulator binaries (defaults point at AppRun paths that don't exist
    # in this image; verified binary names on 2026-12-25).
    "RPCS3_BIN=/bin/rpcs3"
    "FLYCAST_BIN=/bin/flycast"
    "XEMU_BIN=/bin/xemu"
    "XENIA_BIN=/bin/xenia_edge"
  ];
  initScript = cumulus.cumulusInit + wsInit;
}