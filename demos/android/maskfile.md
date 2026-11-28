# Android demo

## android-build

```sh
set -euo pipefail

DEMO="${MASKFILE_DIR:?MASKFILE_DIR is not set; run through mask}"
ROOT="$(git -C "$DEMO" rev-parse --show-toplevel)"

if [ -z "${ANDROID_NDK_ROOT:-}" ]; then
  echo "ANDROID_NDK_ROOT is not set; run inside the devenv shell." >&2
  exit 1
fi

cd "$ROOT"
zig build -Dtarget=aarch64-linux-android -Doptimize=ReleaseFast android
```

## android-stage

```sh
set -euo pipefail

DEMO="${MASKFILE_DIR:?MASKFILE_DIR is not set; run through mask}"
ROOT="$(git -C "$DEMO" rev-parse --show-toplevel)"

VERSION=3.4.18
AAR="$DEMO/android/app/libs/SDL3-${VERSION}.aar"
URL="https://github.com/libsdl-org/SDL/releases/download/release-${VERSION}/SDL3-devel-${VERSION}-android.zip"

mkdir -p "$DEMO/android/app/libs" "$DEMO/android/sdl3/lib"

if [ ! -f "$AAR" ]; then
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  echo "Downloading SDL3 ${VERSION}..."
  curl -L --fail -o "$tmp/sdl3.zip" "$URL"
  unzip -q "$tmp/sdl3.zip" "SDL3-${VERSION}.aar" -d "$tmp"
  cp "$tmp/SDL3-${VERSION}.aar" "$AAR"
fi

unzip -o -j "$AAR" prefab/modules/SDL3-shared/libs/android.arm64-v8a/libSDL3.so \
  -d "$DEMO/android/sdl3/lib" >/dev/null

mkdir -p "$DEMO/android/app/src/main/jniLibs/arm64-v8a"
cp "$ROOT/zig-out/lib/libandroid.so" "$DEMO/android/app/src/main/jniLibs/arm64-v8a/"
cp "$DEMO/android/sdl3/lib/libSDL3.so" "$DEMO/android/app/src/main/jniLibs/arm64-v8a/"

if [ ! -f "$DEMO/android/local.properties" ]; then
  printf 'sdk.dir=%s\n' "${ANDROID_HOME:-$ANDROID_SDK_ROOT}" > "$DEMO/android/local.properties"
fi
```

## android-apk

```sh
set -euo pipefail

DEMO="${MASKFILE_DIR:?MASKFILE_DIR is not set; run through mask}"

export ANDROID_USER_HOME="$DEMO/.android"
export ANDROID_AVD_HOME="$ANDROID_USER_HOME/avd"
mkdir -p "$ANDROID_USER_HOME"

$MASK android-build
$MASK android-stage

cd "$DEMO/android"

AAPT2="${ANDROID_AAPT2:-$ANDROID_HOME/build-tools/36.0.0/aapt2}"
./gradlew assembleDebug -Pandroid.aapt2FromMavenOverride="$AAPT2"
```

## android

```sh
set -euo pipefail

DEMO="${MASKFILE_DIR:?MASKFILE_DIR is not set; run through mask}"

export ANDROID_USER_HOME="$DEMO/.android"
export ANDROID_AVD_HOME="$ANDROID_USER_HOME/avd"
mkdir -p "$ANDROID_USER_HOME"

$MASK android-build
$MASK android-stage

cd "$DEMO/android"

AAPT2="${ANDROID_AAPT2:-$ANDROID_HOME/build-tools/36.0.0/aapt2}"
./gradlew installDebug -Pandroid.aapt2FromMavenOverride="$AAPT2"

adb shell am start -n dev.zengine.android_demo/.MainActivity 2>/dev/null || echo "(could not launch: no device connected?)"
```
