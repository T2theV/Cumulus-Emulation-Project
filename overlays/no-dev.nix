# no-dev.nix — global dev-file strip: applied via config.replaceStdenv.
#
# Strips development files from every package at build time, after the
# fixup phase, before the store path is sealed:
#
#   *.a          static archives       ~227 MB
#   include/     headers (top level)   ~108 MB
#   *.cmake      CMake package configs ~12 MB
#   *.la         libtool files         ~0.4 MB
#
# WHY postFixup, not postInstall: a custom `installPhase` passed as a
# derivation attr overrides the whole installPhase() shell function,
# so `runHook postInstall` inside it is never reached. fixupPhase()
# always runs (unless dontFixup) and `runHook postFixup` is unconditional
# there — that is the only hook guaranteed to see every output.
#
# Intentionally NOT stripped: *.pc (pkg-config, 0.2 MB), *.pri (qmake),
# lib/ wholesale (shared libs live there), share/ wholesale (mesa ships
# functional share/vulkan/icd.d *.json + share/glvnd + share/mesa/dri
# which MUST stay).
#
# THE CATCH: dev files are consumed at BUILD time by downstream derivations
# in the same closure (Qt is the poster child). The first v8 build's
# failures name exactly the packages that need keepDevHeaders/keepCmake.
#
# Flags (declared at the derivation call site):
#   noDevStrip       skip stripping entirely
#   keepDevHeaders   keep include/ + stray *.h* headers
#   keepCmake        keep *.cmake configs
#
# NOTE: stray-header deletion (recursive *.h* find) was dropped: bison
# ships FUNCTIONAL C++ skeleton headers share/bison/skeletons/{stack,variant}.hh
# which its own installcheck needs — the recursive find deleted them and
# broke i686 bison's installcheck (all C++ tests). Only top-level
# include/ is stripped (plus per-output *.a/*.la everywhere).
#
# APPLIED via config.replaceStdenv (see gowbase.nix), NOT a plain
# overlay — a plain overlay re-derives the stdenv builder instead of
# replacing the final package set, so it does not propagate into every
# package.
#
# Wrapper handles BOTH attrs forms used by nixpkgs packages:
#   plain attrset      stdenv.mkDerivation { ... }
#   __structuredAttrs  stdenv.mkDerivation (finalAttrs: { ... })

stdenv: stdenv // {
  mkDerivation = fnOrAttrs:
    let
      inject = attrs:
        if (attrs.noDevStrip or false) then
          attrs
        else
          let
            keepHeaders = attrs.keepDevHeaders or false;
            keepCmake = attrs.keepCmake or false;
            base = builtins.removeAttrs attrs [
              "noDevStrip" "keepDevHeaders" "keepCmake"
            ];
            headerCmd = if keepHeaders then ":" else "rm -rf \\\"$out/include\\\"";
            cmakeCmd = if keepCmake then ":" else "find \"$out\" \\( -name '*.cmake' -o -name '*.cmake.in' \\) -delete";
            stripCmd = ''
              for outputName in $(getAllOutputNames); do
                outputPath=$(printenv "$outputName")
                [ -d "$outputPath" ] || continue
                find "$outputPath" -name '*.a' -delete
                find "$outputPath" -name '*.la' -delete
                find "$outputPath" -mindepth 1 -type d -empty -delete
              done
              ${headerCmd}
              ${cmakeCmd}
              find "$out" -mindepth 1 -type d -empty -delete
            '';
          in
            base // {
              postFixup = (base.postFixup or "") + "\n" + stripCmd;
            };
    in stdenv.mkDerivation (
      if builtins.isFunction fnOrAttrs then
        finalAttrs:
          let base = fnOrAttrs finalAttrs;
          in inject base
      else
        inject fnOrAttrs
    );
}
