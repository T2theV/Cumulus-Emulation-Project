# eval-probe.nix — sentinel check: is top-level stdenv the replaced one?
let
  nixpkgs = builtins.fetchTarball "https://github.com/NixOS/nixpkgs/tarball/nixos-unstable";
  stripDev = stdenv: stdenv // {
    probeMarker = "stripped-stdenv";
    mkDerivation = attrs: stdenv.mkDerivation (attrs // {
      postInstall = (attrs.postInstall or "") + "STRIP_MARKER_$probe";
    });
  };
  mkPkgs = import nixpkgs {
    allowUnfree = true;
    config = { replaceStdenv = { pkgs }: stripDev pkgs.stdenv; };
  };
in {
  top = mkPkgs.stdenv.probeMarker or "NOT-MINE";
}
