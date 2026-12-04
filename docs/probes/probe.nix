# probe.nix — verify the replaceStdenv postFixup strip actually
# executes in REAL package builds (not just the sentinel eval).
#
# probe-nodev is a dummy with dev files + a keep file; hello is a real
# structured-attrs package — its build log must show the strip lines.
let
  nixpkgs = builtins.fetchTarball "https://github.com/NixOS/nixpkgs/tarball/nixos-unstable";
  stripPatch = stdenv: stdenv // {
    mkDerivation = fnOrAttrs:
      let
        inject = attrs: attrs // {
          postFixup = (attrs.postFixup or "") + ''
            echo "PROBE-STRIP: $out"
            if [ -d "$out" ]; then
              find $out -name '*.a' -delete
              find $out -name '*.la' -delete
              rm -rf $out/include
              find $out -type f \( -name '*.h' -o -name '*.hpp' -o -name '*.hxx' -o -name '*.hh' \) -delete
              find $out \( -name '*.cmake' -o -name '*.cmake.in' \) -delete
              find $out -mindepth 1 -type d -empty -delete
            fi
          '';
        };
      in stdenv.mkDerivation (
        if builtins.isFunction fnOrAttrs then
          finalAttrs:
            let base = fnOrAttrs finalAttrs;
            in inject base
        else
          inject fnOrAttrs
      );
  };
  pkgs = import nixpkgs {
    allowUnfree = true;
    config = {
      replaceStdenv = { pkgs }: stripPatch pkgs.stdenv;
    };
  };
in {
  probe-nodev = pkgs.stdenv.mkDerivation {
    name = "probe-nodev";
    dontUnpack = true;
    installPhase = ''
      mkdir -p $out/include/probe $out/lib/cmake/probe $out/share/doc/probe $out/bin
      touch $out/include/probe/a.h $out/lib/libprobe.a \
            $out/lib/cmake/probe/x.cmake $out/lib/libprobe.la \
            $out/share/doc/probe/keep $out/bin/probe
    '';
  };
  hello = pkgs.hello;
}
