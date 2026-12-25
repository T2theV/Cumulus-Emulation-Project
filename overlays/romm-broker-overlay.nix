# romm-broker-overlay.nix — package romm-broker (the RomM webstation session
# broker) plus its one dependency missing from nixpkgs (pyfatx).
#
# romm-broker: github.com/romm-streaming/romm-broker, pinned rev/hash in
# romm-broker-src.json (v0.18.0, bec95fe — verified 2026-12-25). Setuptools
# build backend, entry webstation_broker.main:run, requires python >= 3.11.
# Deps checked against nixos-unstable (2026-12-25): fastapi 0.162.0,
# httpx 0.28.1, uvicorn 0.54.0, pillow 13.0.0, opentelemetry-api 1.43.0
# (satisfies the <1.46 pin). pyfatx is NOT in nixpkgs → hand-packaged from
# the PyPI sdist (cffi C extension; setup.py distutils build_ext).
final: prev:
let
  pp = prev.python3Packages;
  srcJson = builtins.fromJSON (builtins.readFile ./romm-broker-src.json);
in
{
  pyfatx = pp.buildPythonPackage {
    pname = "pyfatx";
    version = "0.0.8";
    pyproject = true;
    src = prev.fetchurl {
      url = "https://files.pythonhosted.org/packages/8e/6e/55ff48845bf0228df31f2ceb00ca7e8890b862119bd5d62e8751fb45a887/pyfatx-0.0.8.tar.gz";
      hash = "sha256-t/BE/CzFC9hLl3bKXf1bxySo2/KPX2XP9woSRIXAu1M=";
    };
    # pyfatx builds libfatx via CMake (build_cffi.py) before the cffi step.
    nativeBuildInputs = [ pp.cffi pp.setuptools pp.wheel prev.cmake ];
    # The cmake setup hook would otherwise run `cmake ..` in configurePhase
    # and fail: there is no top-level CMakeLists.txt, the cmake build happens
    # inside buildPhase via build_cffi.py.
    dontUseCmakeConfigure = true;
    propagatedBuildInputs = [ pp.cffi ];
  };

  romm-broker = pp.buildPythonApplication {
    # Upstream project name is "webstation-broker" (pyproject.toml); the
    # nixpkgs attribute stays romm-broker, but pname must match the PyPI name
    # or pythonMetadataCheckPhase fails.
    pname = "webstation-broker";
    version = "0.18.0";
    pyproject = true;
    nativeBuildInputs = [ pp.setuptools pp.wheel ];
    src = prev.fetchFromGitHub {
      owner = srcJson.owner;
      repo = srcJson.repo;
      rev = srcJson.rev;
      hash = srcJson.hash;
    };
    postPatch = ''
      # Starlette 1.x flipped StaticFiles.follow_symlink to False (nixpkgs'
      # fastapi pulls starlette 1.10). Every file in the merged Nix image tree
      # is a symlink into the store, so without this the room frontend mounted
      # as static files answers 404 everywhere. Verified 2026-12-25.
      substituteInPlace webstation_broker/app.py \
        --replace-fail \
        'StaticFiles(directory=settings.FRONTEND_DIST, html=True)' \
        'StaticFiles(directory=settings.FRONTEND_DIST, html=True, follow_symlink=True)'
    '';
    propagatedBuildInputs = with pp; [
      fastapi
      uvicorn
      # uvicorn[standard] upstream pulls this in; the nix uvicorn does not.
      # Without it uvicorn logs "No supported WebSocket library detected" and
      # every /ws/room upgrade fails -> the webclient never reaches WebRTC
      # and the stream is a black screen (observed 2026-12-25).
      websockets
      httpx
      pillow
      # Defined in THIS overlay set, so it is not visible through `with pp`;
      # reference it through the overlay's fixed point instead.
      final.pyfatx
      opentelemetry-api
    ];
  };

  # The room frontend (frontend/ in the same pinned tree): a Vite app built
  # with npm ci + npm run build. Installed under usr/share/webstation-broker/www
  # so the merged image tree lands it at the broker's default FRONTEND_DIST
  # (/usr/share/webstation-broker/www). npm needs a writable HOME and the CA
  # bundle (node ignores SSL_CERT_FILE) — same pattern as the selkies webclient
  # build in supporting_files/selkies/default.nix.
  romm-broker-frontend = prev.stdenvNoCC.mkDerivation {
    pname = "webstation-broker-frontend";
    version = "0.18.0";
    src = prev.fetchFromGitHub {
      owner = srcJson.owner;
      repo = srcJson.repo;
      rev = srcJson.rev;
      hash = srcJson.hash;
    };
    nativeBuildInputs = [ prev.nodejs_22 ];
    buildCommand = ''
      export HOME="$TMPDIR/home"
      mkdir -p "$HOME"
      export NODE_EXTRA_CA_CERTS="${prev.cacert}/etc/ssl/certs/ca-bundle.crt"
      cp -r "$src" repo
      chmod -R u+w repo
      cd repo/frontend
      npm ci
      npm run build
      mkdir -p "$out/usr/share/webstation-broker/www"
      cp -r dist/. "$out/usr/share/webstation-broker/www/"
      test -f "$out/usr/share/webstation-broker/www/index.html"
    '';
  };
}