final: prev:
{
  dolphin-emu = prev.dolphin-emu.overrideAttrs (old: {
      # The new rev FetchContent-clones mGBA over https at configure time.
      # Pre-fetch mGBA (rev pinned by upstream Externals/mGBA/CMakeLists.txt --
      # keep in sync when the dolphin pin moves) and hand it to FetchContent
      # directly, so the build needs no git/SSL setup.
      cmakeFlags = (old.cmakeFlags or [ ]) ++ [
        "-DFETCHCONTENT_SOURCE_DIR_MGBA=${prev.fetchgit {
            url = "https://github.com/mgba-emu/mgba.git";
            rev = "0b40863f64d0940f333fa1c638e75f86f8a26a33";
            hash = "sha256-ZyeLpAXFDGhuAd55hOZSEdaBEI3yuuJgUwgqVS7YkdA=";
        }}"
      ];
      src = prev.dolphin-emu.src.overrideAttrs(old: {
            tag=0; 
            rev=( builtins.fromJSON( builtins.readFile ./dolphin-emu-out.json)).rev;
            hash="";
        });
  });
}
