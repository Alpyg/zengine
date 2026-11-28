{pkgs, ...}: let
  libs = with pkgs; [
    wayland
    vulkan-loader
    vulkan-headers
    stdenv.cc.cc.lib
    libxkbcommon
    libX11
    sdl3
  ];
in {
  packages = with pkgs;
    [
      pkg-config
      vulkan-tools
      stdenv.cc
    ]
    ++ libs;

  languages = {
    zig = {
      enable = true;
      package = pkgs.zig;
    };
    kotlin.enable = true;
  };
  env = {
    LD_LIBRARY_PATH = pkgs.lib.makeLibraryPath libs;
  };

  android = {
    enable = true;
    ndk.enable = true;
    platforms.version = ["37"];
    buildTools.version = ["36.0.0"];
  };

  enterShell = ''
    export ANDROID_NDK_HOME="''${ANDROID_NDK_ROOT:-$ANDROID_HOME/ndk/26.1.10909125}"

    if [ -n "$ANDROID_NDK_ROOT" ]; then
      NDK_BIN="$ANDROID_NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64/bin"
      export CC_aarch64_linux_android="$NDK_BIN/aarch64-linux-android26-clang"
      export CXX_aarch64_linux_android="$NDK_BIN/aarch64-linux-android26-clang++"
      export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$NDK_BIN/aarch64-linux-android26-clang"
    fi
  '';
}
