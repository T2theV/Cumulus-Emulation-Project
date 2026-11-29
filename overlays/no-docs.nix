# no-docs.nix — global doc strip: applied via config.replaceStdenv.
#
# Strips the doc-only share subdirectories from EVERY stdenv package at
# build time, before its store path is sealed, so the files never enter
# the image layers:
#   share/man  (man pages)
#   share/info (info pages)
#   share/lintian / share/gtk-doc  (0 files in the image today, kept so
#                  future nixpkgs revivals are caught)
#
# SAFE by construction: these directories are never read at runtime
# (no RUNPATH, no scripts) — unlike share/vulkan, share/glvnd,
# share/fonts, share/terminfo, share/mime, tzdata's share/zoneinfo,
# or the emulator sys-dirs (dolphin Sys/, PCSX2 resources) — those all
# stay.
#
# Deliberately NOT stripped: share/doc — it exists in ~dozens of packages
# carrying functional data in some pkgs (fonts/ICU-like tables), and the
# audit showed share/doc = 6.9 MB which is not worth the risk. Only the
# three safe subdirs are stripped here. Whole-share stripping is a known,
# deliberately-not-taken shortcut.
#
# Non-stdenv derivations (runCommand: entrypoint, vulkan-icd-etc,
# slim-llvm) are unaffected — postInstall sees $out only for et al.
#
# Cost: redefining stdenv.mkDerivation re-hashes every derivation, so
# the whole image rebuilds — intended to be folded into v8.
#
# Audit (v7): share/man 1.28 MB + share/info 0.15 MB ≈ 1.4 MB uncompressed
# ≈ ~0.5 MB tarball. Tiny but free.
#
# Wrapper handles BOTH attrs forms (see no-dev.nix for the reason —
# structured-attrs packages pass a function, and plain `//` fails on it).

stdenv: stdenv // {
  mkDerivation = fnOrAttrs:
    let
      inject = attrs: attrs // {
        postFixup = (attrs.postFixup or "") + ''
          rm -rf $out/share/man $out/share/info \
                 $out/share/lintian $out/share/gtk-doc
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
}
