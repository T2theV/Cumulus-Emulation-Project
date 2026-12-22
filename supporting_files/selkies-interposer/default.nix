# selkies-interposer/default.nix — the LD_PRELOAD addon libraries for the
# selkies image, built from the same pinned source tree as the server
# (docs/native.md: "they are small LD_PRELOAD libraries needing only libc").
#
# input-interposer: intercepts open/ioctl/read/close/epoll_ctl on the joystick
# device nodes (js0-3, event1000-1003) and serves them from selkies' unix
# sockets — the browser gamepad reaches applications with no /dev/uinput and
# no kernel module. Its path is named by SELKIES_INTERPOSER; selkies' session
# command preloads it into the app tree (APPLICATION_PRELOADS,
# crates/selkies/src/commands/session.rs), and children inherit LD_PRELOAD.
#
# fake-udev: a libudev.so.1 that reports the four virtual gamepads to apps
# that discover devices through libudev (SDL2 does — Flycast sees the pad
# through it). Everything else passes through to the real libudev, named by
# SELKIES_REAL_LIBUDEV; without it only the virtual gamepads are visible.
# Its path is named by FAKE_UDEV_LIB, also preloaded by the session command.
{ pkgs ? import <nixpkgs> { config.allowUnfree = true; } }:

let
  rev = "d671debc46e0bc513ecfd604a670ccbf2b795b3a"; # the 2.3.1 release commit
  src = pkgs.fetchFromGitHub {
    owner = "selkies-project";
    repo = "selkies";
    inherit rev;
    hash = "sha256-+T54UXIoqd7KVGVVzaxzVeKxzeezEkmE4UqlxOgyhsY=";
  };
in
pkgs.stdenv.mkDerivation {
  pname = "selkies-interposers";
  version = "2.3.1";
  inherit src;

  buildPhase = ''
    runHook preBuild
    # Input interposer (mirrors addons/input-interposer/Makefile).
    $CC -O2 -shared -fPIC -o selkies_input_interposer.so \
      "$src/addons/input-interposer/input_interposer.c" -ldl -pthread
    # fake-udev (mirrors addons/fake-udev/Makefile): the version script and
    # the libudev.so.1 SONAME keep the dynamic linker from mapping the real
    # libudev on its own; the bundled header defines the intercepted API.
    $CC -Wall -O2 -shared -ldl -pthread \
      -I "$src/addons/fake-udev" \
      -Wl,--version-script="$src/addons/fake-udev/libudev.sym" \
      -Wl,-soname,libudev.so.1 \
      -o libudev.so.1.0.0-fake "$src/addons/fake-udev/fake-libudev-core.c"
    ln -sf libudev.so.1.0.0-fake libudev.so.1
    ln -sf libudev.so.1.0.0-fake libudev.so
    ln -sf selkies_input_interposer.so selkies_joystick_interposer.so
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p $out/lib
    cp selkies_input_interposer.so selkies_joystick_interposer.so \
       libudev.so.1.0.0-fake libudev.so.1 libudev.so $out/lib/
    runHook postInstall
  '';
}