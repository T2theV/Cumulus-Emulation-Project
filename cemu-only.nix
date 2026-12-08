# Cemu-only build: resolves the same floating nixpkgs as gowbase.nix with the
# cemu overlay applied, and builds only the cemu derivation (no docker image).
let
  nixpkgs = fetchTarball "https://github.com/NixOS/nixpkgs/tarball/nixos-unstable";
  pkgs = import nixpkgs { overlays = [ (import ./overlays/cemu-overlay.nix) ]; };
in pkgs.cemu
