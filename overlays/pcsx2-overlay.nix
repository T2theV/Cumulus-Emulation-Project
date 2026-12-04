final: prev: 
{
    pcsx2 = prev.pcsx2.overrideAttrs( old: {
        # Salvage: nixpkgs' flags re-set three cmake options. Drop
        # USE_LINKED_FFMPEG (bundled headers + runtime dlopen) so
        # ffmpeg-8.1.3-lib/data leave the image; keep PACKAGE_MODE (off,
        # install goes to the source tree, $out loses resources) and
        # DISABLE_ADVANCE_SIMD (off, -march=native is skipped by
        # NIX_ENFORCE_NO_NATIVE -> build fails, PCSX2 needs SSE4.1).
        cmakeFlags = [
            "-DPACKAGE_MODE=ON"
            "-DDISABLE_ADVANCE_SIMD=ON"
        ];
        postPatch = "";
        src = prev.pcsx2.src.overrideAttrs( old: {
            tag = 0;
            rev =  (builtins.fromJSON(builtins.readFile ./pcsx2-out.json)).rev;
            hash="";
        });
    });
}
