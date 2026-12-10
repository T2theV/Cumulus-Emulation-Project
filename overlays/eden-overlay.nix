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
      # Use Eden's plain openssl package instead of openssl-ci. The ci entry
      # routes through CPMUtil's AddCIPackage(), which downloads a .sha512sum
      # at configure time and breaks the hermetic build. The plain entry
      # resolves through find_package(OpenSSL) / OpenSSL_CUSTOM_DIR with no
      # in-build network fetch.
      "-DYUZU_USE_BUNDLED_OPENSSL=OFF"
      # nixpkgs OpenSSL 4.1.1 is the system OpenSSL. Since 7a14df1abc (#4855)
      # the source calls SSL_set1_dnsname()/SSL_set1_ipaddr(), which exist only
      # in OpenSSL 4.x — nixpkgs' default openssl (3.5.9) lacks them, and
      # CPMUtil's system branch runs find_package(OpenSSL 3.0.0), which would
      # otherwise resolve to 3.5.9. The ROOT_DIR hint pins it to 4.1.1.
      # nixpkgs splits openssl into two outputs: dev = headers + pkgconfig,
      # out = lib/libssl.so + lib/libcrypto.so. Pointing OPENSSL_ROOT_DIR at
      # dev alone yields 4.1.1 headers but no 4.1.1 libs, so CMake's
      # find_library falls through to the pkg-config dirs (3.5.9, propagated
      # by qtbase/curl) and linking fails on SSL_set1_dnsname / SSL_set1_ipaddr.
      # Merge dev+out into one prefix so find_package resolves BOTH headers
      # and libs to 4.1.1 (ROOT_DIR is the first find_library HINT).
      (let openssl41Prefix = final.symlinkJoin {
        name = "openssl-4.1.1-prefix";
        paths = [ final.openssl_4_1.dev final.openssl_4_1.out ];
      }; in "-DOPENSSL_ROOT_DIR=${openssl41Prefix}")
      # hand CPMUtil the prebuilt 4.0.1 directly (zbic/jacinth/hydrocarbon
      # convention) so it never downloads openssl in the builder (fallback if
      # find_package(OpenSSL) above ever fails)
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
    ];
    # nixpkgs' OpenSSL 3.5.9 dev package injects its include dir via the stdenv
    # setup hook (NIX_CFLAGS_COMPILE), which lands *before* the 4.x imported
    # target includes — so <openssl/ssl.h> would resolve to 3.x, which lacks
    # SSL_set1_dnsname. Drop the default openssl (3.5.9) from the dependency
    # lists, then append openssl_4_1 AFTER the filter (the 3.x strip regex
    # would otherwise remove it too, since its store path matches
    # .*-openssl-[0-9].*). buildInputs thus carry openssl_4_1 instead of openssl.
    buildInputs = (builtins.filter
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
      ]))
    ++ [ final.openssl_4_1 ];
    nativeBuildInputs = builtins.filter
      (d: let n = baseNameOf d; in !(n == "openssl" || builtins.match ".*-openssl-[0-9].*" n != null))
      (old.nativeBuildInputs ++ [
        final.zbicSrc
        prev.sdl3
        prev.curl
      ]);
    patches = [./eden-cmake.patch];
    postConfigure="";
    postInstall="";
    # CPM declares the bundled OpenSSL with FetchContent ... SYSTEM, and under
    # C++20 modules (-fmodules-ts) that imported target's INTERFACE include dir
    # never reaches the module compiles (verified: openssl-ci path appears in
    # the build log ONLY as -DOpenSSL_CUSTOM_DIR, never as an -isystem). So we
    # force the OpenSSL 4.1.1 include dir onto every translation unit here,
    # guaranteeing <openssl/ssl.h> resolves to 4.x (SSL_set1_dnsname) instead
    # of a stale 3.x header.
    NIX_CFLAGS_COMPILE = (old.NIX_CFLAGS_COMPILE or []) ++ [
      "-isystem" "${final.openssl_4_1.dev}/include"
      # spirv-headers is single-output; headers live directly in <pkg>/include.
      "-isystem" "${prev.spirv-headers}/include"
    ];
  });
}
