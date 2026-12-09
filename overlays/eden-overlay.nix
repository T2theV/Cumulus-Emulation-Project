final: prev:
{
  # Sources for eden's CPM-resolved deps, fetched at build-planning time
  # (hermetic, no in-build network) and handed to CPM via <NAME>_CUSTOM_DIR
  # so CPMUtil skips its download entirely.
  #
  # fetchgit (not GitHub tarballs): codeload tarballs are
  # regenerated non-deterministically when caches are rebuilt, so byte-pinning
  # them is unstable (verified: same URL, different bytes across fetches).
  # Git commits are content-addressed and stable forever.
  zbicSrc = prev.fetchgit {
      url = "https://github.com/kinnay/zbic.git";
      rev = "11b08f2712264bbed731545085cbd9702096ceb7";
      sha256 = "a47bf16b582452f428ea652098b5ad8f591cbb4d412dd1a6b6d6726fc6408ffa";
  };
  jacinthSrc = prev.fetchgit {
      url = "https://github.com/crueter/jacinth.git";
      rev = "bb91f708c171bdfc76060944c64a816717bde47f";
      sha256 = "f0a9645940a0de339809a92ffb5bd5a0a376ac1dcc538b72bc46a50759d05c6a";
  };
  hydrocarbonSrc = prev.fetchgit {
      url = "https://github.com/crueter/hydrocarbon.git";
      rev = "f4ec2a3754f35e61f271f869955d2cbd4b2778fe";
      sha256 = "cdac96d5691e673fa18b9dc149c7daaa9b2922bdee323e6d3e6c654a89c59362";
  };

  # Prebuilt OpenSSL 4.0.1 from Eden's CI (crueter-ci/OpenSSL) — byte-identical
  # to what Eden's own CI compiles against (sha512 == cpmfile openssl-ci
  # linux-amd64 hash). Since commit 7a14df1abc (#4855, Dec 4 2026) the source
  # calls SSL_set1_dnsname(), which only exists in this 4.0 build (not in any
  # upstream 3.x: nixpkgs' OpenSSL 3.5.9 does not have it). The tarball is a
  # CPM drop-in: CMakeLists.txt defines OpenSSL::SSL/OpenSSL::Crypto against
  # lib/libssl.a + lib/libcrypto.a (static, incl. the bundled-cert cert.h).
  # Unpacked once here so CPM just add_subdirectory()s a store path.
  opensslCi = prev.runCommand "openssl-ci-4.0.1-1789774337" {
    nativeBuildInputs = [ prev.zstd ];
    src = prev.fetchurl {
      url = "https://github.com/crueter-ci/OpenSSL/releases/download/4.0.1-1789774337-b64f68a94e/openssl-linux-amd64-4.0.1-1789774337-b64f68a94e.tar.zst";
      sha512 = "309572b02281c769dc0d8953e7b3768b23fb897d7565dd3c9a2e72615c8f2c7cde5f88265cff5754de45cda3098e318cde0c2c0336b206933825475450de7297";
    };
    dontUnpack = true;
  } ''
    mkdir -p $out
    tar --zstd -xf $src -C $out --strip-components=1
  '';

  eden = prev.eden.overrideAttrs (old: {

    src = prev.eden.src.overrideAttrs(old: {
		tag = 0;
		rev = (builtins.fromJSON( builtins.readFile ./eden-out.json)).rev;
      hash = "sha256-w+GrA3jnO8vdom+t2KgIQXMT/iJOZNFLYXtM3kXt7CI=";
    });
    cmakeFlags = [
      # use the bundled (prebuilt) OpenSSL path in CPMUtil instead of
      # find_package(OpenSSL), which would resolve to nixpkgs' OpenSSL 3.x
      "-DYUZU_USE_BUNDLED_OPENSSL=ON"
      # point CPMUtil's openssl-ci AddPackage at the prebuilt instead of
      # downloading it in the builder
      "-DOpenSSL_CUSTOM_DIR=${final.opensslCi}"
      "-DZBIC_INCLUDE_DIR=${final.zbicSrc}/src"
      # sirit's system CMake config doesn't export the SPIRV-Headers it needs,
      # and nixpkgs' vulkan-headers expects X11 headers from the environment;
      # add all needed include dirs to every compile via CMAKE_CXX_FLAGS
      # (module-safe). libx11 provides Xlib.h, xorgproto provides X.h & friends.
      "-DCMAKE_CXX_FLAGS=-isystem ${prev.spirv-headers}/include -isystem ${prev.libx11.dev}/include -isystem ${prev.xorgproto}/include"
      "-DENABLE_RESHADE=OFF"
    ] ++ old.cmakeFlags ++ [
      "-DCPMUTIL_FORCE_SYSTEM:BOOL=OFF"
      "-Djacinth_CUSTOM_DIR=${final.jacinthSrc}"
      "-Dhydrocarbon_CUSTOM_DIR=${final.hydrocarbonSrc}"
      # Upstream default is OFF; nixpkgs forces ON. The flag only
      # selects the QtWebEngine web-applet UI (440 MB of Chromium),
      # not the emulator core. Last -D on the command line wins.
      "-DYUZU_USE_QT_WEB_ENGINE=OFF"
    ];
    # nixpkgs' OpenSSL 3.5.9 dev package injects its include dir via the stdenv
    # setup hook (NIX_CFLAGS_COMPILE), which lands *before* the bundled 4.0.1's
    # imported-target includes — so <openssl/ssl.h> resolves to 3.x, which lacks
    # SSL_set1_dnsname. Drop it from the dependency lists so only our prebuilt
    # supplies OpenSSL headers/libs (CPM already wires them via OpenSSL::SSL).
    # qt6.qtwebengine is in nixpkgs's buildInputs unconditionally; filter it out
    # so it (and its nss/nspr/pulseaudio stack) leaves the image closure. Match
    # by pname (store paths carry version suffixes; list elements are package
    # sets, not plain store paths), keeping strings/paths/derivation-sets minus
    # qtwebengine. Nested builtins.filter: openssl drop (base) + qtwebengine trim.
    buildInputs = let
      nameOf = p: if builtins.isString p then p else (p.pname or "");
      notQtWebEngine = p:
        if builtins.isString p || builtins.isPath p
        then nameOf p != "qtwebengine"
        else (p.type or null == "derivation") && nameOf p != "qtwebengine";
    in builtins.filter notQtWebEngine (builtins.filter
      (d: let n = baseNameOf d; in !(n == "openssl" || builtins.match ".*-openssl-[0-9].*" n != null))
      (old.buildInputs ++ [
        final.zbicSrc
        final.jacinthSrc
        final.hydrocarbonSrc
        final.opensslCi
        # sirit is built with SIRIT_USE_SYSTEM_SPIRV_HEADERS ON, so it expects
        # SPIRV-Headers to be supplied by the environment; nixpkgs provides it.
        prev.spirv-headers
        prev.sdl3
        prev.cpm-cmake
      ]));
    nativeBuildInputs = builtins.filter
      (d: let n = baseNameOf d; in !(n == "openssl" || builtins.match ".*-openssl-[0-9].*" n != null))
      (old.nativeBuildInputs ++ [
        final.zbicSrc
        prev.sdl3
        prev.curl
        # CPMUtil downloads the openssl-ci .sha512sum via cmake's file(DOWNLOAD)
        # even with OpenSSL_CUSTOM_DIR set; the nix sandbox has no CA bundle
        # (SSL_CERT_FILE=/no-cert-file.crt), so the download fails (curl 77).
        # cacert supplies the bundle cmake's libcurl needs to verify it.
        prev.cacert
      ]);
    patches = [./eden-cmake.patch];
    postConfigure="";
    postInstall="";
    # CPM declares the bundled OpenSSL with FetchContent ... SYSTEM, and under
    # C++20 modules (-fmodules-ts) that imported target's INTERFACE include dir
    # never reaches the module compiles (verified: openssl-ci path appears in
    # the build log ONLY as -DOpenSSL_CUSTOM_DIR, never as an -isystem). So we
    # force the prebuilt's include dir onto every translation unit here, ahead
    # of anything else, guaranteeing <openssl/ssl.h> resolves to 4.0.1 (which
    # has SSL_set1_dnsname) instead of a stale 3.x header.
    NIX_CFLAGS_COMPILE = (old.NIX_CFLAGS_COMPILE or []) ++ [
      "-isystem" "${final.opensslCi}/include"
      # spirv-headers is single-output; headers live directly in <pkg>/include.
      "-isystem" "${prev.spirv-headers}/include"
    ];
  });
}
