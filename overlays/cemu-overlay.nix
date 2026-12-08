final: prev:
{
  cemu = prev.cemu.overrideAttrs (old:
    # cemu's master requires fmt >= 12 (precompiled.h's _tr calls text.get(),
    # added in fmt 10.x) and wxWidgets >= 3.3 (CMakeLists: find_package(wxWidgets 3.3)),
    # but nixpkgs pins fmt_9 + wxwidgets_3_2 — drop those and use fmt_12 + wxwidgets_3_3.
    # Filter by store-path basename (includes the /nix/store hash prefix,
    # hence the leading ".*-" in each regex). The predicates live in a `let`
    # before the set: sibling attrs of a non-recursive set are not visible
    # inside a lambda passed to another builtin (builtins.filter).
    let
      # NOTE: builtins.match is anchored at BOTH ends, so these need .* on
      # both sides to match the full "<hash>-name-version" basename.
      isFmt9 = d: builtins.match ".*-fmt-9[.].*" (baseNameOf d) != null;
      isWx32 = d: builtins.match ".*-wxwidgets-3[.]2[.].*" (baseNameOf d) != null;
    in
    {
      version = "99.99";
      src = prev.fetchFromGitHub {
        owner = "cemu-project";
        repo = "Cemu";
        rev = "3b5c6f5246e1e94bda623f618f71a37de22578b3";
        hash = "sha256-b/mqd/OwJiyoUG59gZ1+LFVXQP+hwkHNx04Spz+2jn4=";
      };
      buildInputs = builtins.filter
        (d: !isFmt9 d && !isWx32 d)
        old.buildInputs
        ++ [ prev.fmt_12 prev.wxwidgets_3_3 prev.zstd ];
      nativeBuildInputs = builtins.filter
        (d: !isWx32 d)
        old.nativeBuildInputs
        ++ [ prev.wxwidgets_3_3 ];
      # zarchive-zstd.patch: zarchive.pc hides libzstd behind
      # Requires.private, so the static libzarchive.a links without
      # -lzstd and ZSTD_decompress goes unresolved (see build log).
      patches = [
        ./../supporting_files/cemu/imgui.patch
        ./../supporting_files/cemu/zarchive-zstd.patch
      ];
    });
}
