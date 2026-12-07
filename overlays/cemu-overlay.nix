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
    patches = [ ./../supporting_files/cemu/imgui.patch ];
    buildInputs = old.buildInputs ++ [ prev.wxwidgets_3_3 ];
    nativeBuildInputs = [ prev.wxwidgets_3_3 ] ++ old.nativeBuildInputs;
  });
}
