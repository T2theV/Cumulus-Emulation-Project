final: prev:
{
  cemu = prev.cemu.overrideAttrs (old: {
    version = "99.99";
    src = prev.fetchFromGitHub {
      owner = "cemu-project";
      repo = "Cemu";
      rev = "3b5c6f5246e1e94bda623f618f71a37de22578b3";
      hash = "sha256-b/mqd/OwJiyoUG59gZ1+LFVXQP+hwkHNx04Spz+2jn4=";
    };
    # cemu's master requires fmt >= 12 (precompiled.h's _tr calls text.get(),
    # added in fmt 10.x) and wxWidgets >= 3.3 (CMakeLists: find_package(wxWidgets 3.3)),
    # but nixpkgs pins fmt_9 + wxwidgets_3_2 — drop those and use fmt_12 + wxwidgets_3_3.
    buildInputs = builtins.filter
      (d: let n = baseNameOf d; in
        !(n matches "^fmt-9" || n matches "^wxwidgets-3\.2"))
      old.buildInputs
      ++ [ prev.fmt_12 prev.wxwidgets_3_3 ];
    nativeBuildInputs = builtins.filter
      (d: !(baseNameOf d matches "^wxwidgets-3\.2"))
      old.nativeBuildInputs
      ++ [ prev.wxwidgets_3_3 ];
    patches = [ ./../supporting_files/cemu/imgui.patch ];
  });
}
