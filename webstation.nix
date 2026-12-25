# webstation.nix — TARGET: the RomM webstation streaming image.
#
# The selkies target image (same emulator set, Pegasus frontend, cumulus init)
# PLUS the romm-broker session broker, so a running RomM instance can drive
# the emulators in this image over the Selkies/WebRTC route:
#   - everything selkies.nix layers (repo overlays + emulators, pegasus-fe,
#     canned defaults + firmware gadgets) via the shared cumulus-init.nix;
#   - romm-broker (repo overlay, pinned bec95fe / v0.18.0), started in the
#     background from the init script (best-effort; the session starts
#     regardless), logs to /tmp/romm-broker.log.
#
# Build:
#   nix-build webstation.nix
#   # ghcr.io/t2thev/cumulus-emulation-project:webstation
#
# Runtime contract (first-iteration defaults; adjustments deferred until after
# the image is built — see /opt/data/plans/romm-selkies-webstation-plan.md):
#   docker run --rm -it --shm-size=2g -p 3001:3001 -p 8000:8000 \
#     --device /dev/dri/renderD128 --device /dev/dri/card0 \
#     -v /home/tim/storage/games:/ROMs \
#     -e PASSWD=<pw> ghcr.io/t2thev/cumulus-emulation-project:webstation
#   - Port 3001: selkies web client; port 8000: romm-broker (uvicorn).
#   - ROM_ROOT=/ROMs: the broker activates only paths under this root; mount
#     the RomM library (platform-slug folders) here.
#   - RomM side: add a `webstation` container under `streaming.containers`
#     in RomM's config.yml pointing at this image's broker (same SUBFOLDER).
#   - First iteration runs BROKER_DEV_MODE=true (no secret required, no auth);
#     SELKIES_CONTROL_URL is left unset (broker probes 127.0.0.1:8082/8083 —
#     wire it to this image's selkies endpoint after the first build).
let
  # Same nixpkgs revision and overlays as selkies.nix/gowbase.nix, plus the
  # romm-broker overlay (broker + pyfatx, pinned in overlays/romm-broker-src.json).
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

  # Broker launch, appended after the cumulus init. Best-effort and
  # backgrounded: the session starts regardless. Dev mode on the first
  # iteration (BROKER_DEV_MODE=true in extraEnv below) so no secret is needed.
  brokerInit = ''
    # 4. romm-broker: session broker for RomM-driven streaming. Backgrounded;
    #    logs to /tmp/romm-broker.log.
    if command -v webstation-broker >/dev/null 2>&1; then
      webstation-broker >> /tmp/romm-broker.log 2>&1 &
      selkies_log "romm-broker started (logs: /tmp/romm-broker.log)"
    else
      selkies_log "romm-broker not found on PATH (nonfatal)"
    fi
  '';
in
import ./supporting_files/selkies/default.nix {
  inherit pkgs;
  name = "ghcr.io/t2thev/cumulus-emulation-project";
  tag = "webstation";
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
    cumulus.cumulusEmuCanned
    # RomM webstation session broker (+ its pyfatx dependency via closure).
    pkgs.romm-broker
  ];
  extraEnv = [
    # Gadget installers: never open the Foot window (headless mode).
    "CUMULUS_FW_NO_FOOT=1"
    # romm-broker (upstream defaults from webstation_broker/settings.py, read
    # 2026-12-25): bind all interfaces so RomM can reach it; dev mode on the
    # first iteration (no secret); ROM library root; standard subfolder.
    "BROKER_HOST=0.0.0.0"
    "BROKER_PORT=8000"
    "BROKER_DEV_MODE=true"
    "ROM_ROOT=/ROMs"
    "SUBFOLDER=/streaming/"
  ];
  initScript = cumulus.cumulusInit + brokerInit;
}