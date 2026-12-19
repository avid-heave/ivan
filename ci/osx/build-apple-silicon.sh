#!/bin/bash
#
# Build IVAN as a native Apple Silicon (arm64) macOS app.
#
# Usage:
#   ./build-apple-silicon.sh [IVAN_SOURCE_DIR]
#
# With no argument the script uses the IVAN tree it lives in (ci/osx/..),
# or, when run on its own, clones IVAN v0.60 from GitHub.
#
# Result: ivan-macos-build/dist/IVAN.app and a .dmg next to it.
#
# Optional environment variables:
#   WIZARD=ON           build with Wizard Mode
#   ARCH=arm64          target CPU(s); "arm64;x86_64" makes a universal app
#   MACOS_MIN=11.0      oldest macOS the app will run on (11.0 = first arm64 release)
#   WORK=<dir>          build directory (default: ./ivan-macos-build)
#   IVAN_REF=v060       IVAN tag/branch to clone when no source dir is given
#   NO_DMG=1            skip the .dmg
#
# Requirements: Xcode Command Line Tools (xcode-select --install), git, cmake.
# Nothing is installed system-wide; all libraries are built inside WORK.
#
# The script is bash 3.2 compatible (the /bin/bash that ships with macOS).

set -euo pipefail

IVAN_REF="${IVAN_REF:-v060}"
IVAN_REPO="https://github.com/attnam/ivan"

# Pinned dependency versions (git tags).
SDL2_REF="release-2.32.10"
MIXER_REF="release-2.8.2"
PNG_REF="v1.6.59"
PCRE2_REF="pcre2-10.50"

ARCH="${ARCH:-arm64}"
MACOS_MIN="${MACOS_MIN:-11.0}"
WIZARD="${WIZARD:-OFF}"
WORK="${WORK:-$PWD/ivan-macos-build}"

say()  { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[33mwarning:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------- checks ----

[[ "$(uname -s)" == Darwin ]] || die "This script must run on macOS."

if [[ "$(sysctl -n sysctl.proc_translated 2>/dev/null || echo 0)" == 1 ]]; then
  warn "This terminal is running under Rosetta (x86_64 emulation)."
  warn "The build still targets ${ARCH}, but a native terminal is faster."
fi

xcode-select -p >/dev/null 2>&1 \
  || die "Xcode Command Line Tools are missing. Run: xcode-select --install"
command -v git   >/dev/null || die "git not found (comes with the Command Line Tools)."
command -v cmake >/dev/null \
  || die "cmake not found. Install it with 'brew install cmake' or from https://cmake.org/download/"

JOBS="$(sysctl -n hw.ncpu)"
SRC_DIR="$WORK/src"
DEPS="$WORK/deps"
mkdir -p "$SRC_DIR" "$DEPS"
WORK="$(cd "$WORK" && pwd)"; SRC_DIR="$WORK/src"; DEPS="$WORK/deps"

# Flags shared by every CMake build below.
COMMON_CMAKE=(
  -DCMAKE_BUILD_TYPE=Release
  "-DCMAKE_OSX_ARCHITECTURES=${ARCH}"
  "-DCMAKE_OSX_DEPLOYMENT_TARGET=${MACOS_MIN}"
  "-DCMAKE_INSTALL_PREFIX=${DEPS}"
  "-DCMAKE_PREFIX_PATH=${DEPS}"
  -DCMAKE_FIND_FRAMEWORK=LAST
)

# Keep pkg-config (if installed, e.g. via Homebrew) from picking up
# Homebrew or MacPorts copies of these libraries instead of ours.
export PKG_CONFIG_LIBDIR="$DEPS/lib/pkgconfig"
export PKG_CONFIG_PATH=""

# ----------------------------------------------------------- IVAN source ----

SCRIPT_DIR="$(cd "$(dirname -- "$0")" && pwd)"
if [[ $# -ge 1 ]]; then
  IVAN_SRC="$(cd "$1" && pwd)"
elif [[ -f "$SCRIPT_DIR/../../Main/Source/game.cpp" ]]; then
  IVAN_SRC="$(cd "$SCRIPT_DIR/../.." && pwd)"
else
  IVAN_SRC="$SRC_DIR/ivan"
  if [[ ! -d "$IVAN_SRC/.git" ]]; then
    say "Cloning IVAN ${IVAN_REF}"
    git -c advice.detachedHead=false clone --depth 1 --branch "$IVAN_REF" "$IVAN_REPO" "$IVAN_SRC"
  fi
fi
[[ -f "$IVAN_SRC/Main/Source/game.cpp" ]] || die "$IVAN_SRC does not look like an IVAN source tree."
IVAN_VERSION="$(awk '/set\(VERSION_MAJOR/{gsub(/[^0-9]/,"");a=$0}/set\(VERSION_MINOR/{gsub(/[^0-9]/,"");b=$0}END{print a"."b}' "$IVAN_SRC/CMakeLists.txt")"

# ------------------------------------------------------------ libraries ----

fetch() {  # fetch <github owner/repo> <tag> <dir>
  if [[ ! -d "$SRC_DIR/$3" ]]; then
    git -c advice.detachedHead=false clone --depth 1 --branch "$2" "https://github.com/$1" "$SRC_DIR/$3"
  fi
}

build_dep() {  # build_dep <name> <src dir> [extra cmake args...]
  local name="$1" dir="$2"; shift 2
  local stamp="$DEPS/.built-$name-$(echo "$ARCH-$MACOS_MIN" | tr ';' '+')"
  if [[ -f "$stamp" ]]; then echo "$name already built"; return; fi
  say "Building $name"
  rm -rf "$WORK/build-$name"
  cmake -S "$SRC_DIR/$dir" -B "$WORK/build-$name" "${COMMON_CMAKE[@]}" "$@"
  cmake --build "$WORK/build-$name" --parallel "$JOBS"
  cmake --install "$WORK/build-$name"
  touch "$stamp"
}

say "Fetching library sources"
fetch libsdl-org/SDL       "$SDL2_REF"  SDL2
fetch libsdl-org/SDL_mixer "$MIXER_REF" SDL2_mixer
fetch pnggroup/libpng      "$PNG_REF"   libpng
fetch PCRE2Project/pcre2   "$PCRE2_REF" pcre2

# libpng and PCRE2 are linked statically into the game binary.
build_dep libpng libpng \
  -DPNG_SHARED=OFF -DPNG_STATIC=ON -DPNG_FRAMEWORK=OFF \
  -DPNG_TESTS=OFF -DPNG_TOOLS=OFF -DPNG_HARDWARE_OPTIMIZATIONS=OFF

build_dep pcre2 pcre2 \
  -DBUILD_SHARED_LIBS=OFF -DBUILD_STATIC_LIBS=ON -DPCRE2_BUILD_PCRE2_8=ON \
  -DPCRE2_BUILD_PCRE2GREP=OFF -DPCRE2_BUILD_TESTS=OFF -DPCRE2_SUPPORT_JIT=OFF

# libpng's pkg-config file requires zlib. macOS ships zlib but no zlib.pc,
# and without one pkg-config returns no link flags for libpng at all.
cat > "$DEPS/lib/pkgconfig/zlib.pc" << 'EOF'
Name: zlib
Description: zlib from the macOS SDK
Version: 1.2.12
Libs: -lz
Cflags:
EOF

# SDL2 and SDL2_mixer are shared and go into IVAN.app/Contents/Frameworks.
build_dep SDL2 SDL2 \
  -DSDL_SHARED=ON -DSDL_STATIC=OFF -DSDL_TEST=OFF

# IVAN only plays WAV files through SDL_mixer (music goes through CoreMIDI),
# so every other codec is switched off to avoid extra libraries.
build_dep SDL2_mixer SDL2_mixer \
  -DBUILD_SHARED_LIBS=ON -DSDL2MIXER_VENDORED=OFF -DSDL2MIXER_SAMPLES=OFF \
  -DSDL2MIXER_WAVE=ON -DSDL2MIXER_CMD=OFF -DSDL2MIXER_FLAC=OFF -DSDL2MIXER_GME=OFF \
  -DSDL2MIXER_MOD=OFF -DSDL2MIXER_MP3=OFF -DSDL2MIXER_MIDI=OFF -DSDL2MIXER_OPUS=OFF \
  -DSDL2MIXER_VORBIS=OFF -DSDL2MIXER_WAVPACK=OFF

# ----------------------------------------------------------------- IVAN ----

say "Building IVAN ${IVAN_VERSION} for ${ARCH} (Wizard Mode: ${WIZARD})"
IVAN_BUILD="$WORK/build-ivan"
IVAN_INSTALL="$WORK/install-ivan"
rm -rf "$IVAN_INSTALL"

# -lz: the static libpng needs zlib (from the macOS SDK).
# -headerpad_max_install_names: room to rewrite library paths when bundling.
SDL2DIR="$DEPS" cmake -S "$IVAN_SRC" -B "$IVAN_BUILD" \
  -DCMAKE_BUILD_TYPE=Release \
  "-DCMAKE_OSX_ARCHITECTURES=${ARCH}" \
  "-DCMAKE_OSX_DEPLOYMENT_TARGET=${MACOS_MIN}" \
  "-DCMAKE_PREFIX_PATH=${DEPS}" \
  -DCMAKE_FIND_FRAMEWORK=LAST \
  "-DCMAKE_EXE_LINKER_FLAGS=-lz -Wl,-headerpad_max_install_names" \
  "-DPCRE2_INCLUDE_DIR=${DEPS}/include" \
  "-DPCRE2_LIBRARY=${DEPS}/lib/libpcre2-8.a" \
  -DBUILD_MAC_APP=ON \
  "-DWIZARD=${WIZARD}" \
  "-DCMAKE_INSTALL_PREFIX=${IVAN_INSTALL}"
cmake --build "$IVAN_BUILD" --parallel "$JOBS"
cmake --install "$IVAN_BUILD"

# ------------------------------------------------------------ app bundle ----

say "Assembling IVAN.app"
DIST="$WORK/dist"
APP="$DIST/IVAN.app"
rm -rf "$APP"
mkdir -p "$DIST"
cp -R "$IVAN_SRC/ci/osx/IVAN.app" "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$IVAN_INSTALL/bin/ivan" "$APP/Contents/MacOS/ivan"
cp -R "$IVAN_INSTALL/ivan" "$APP/Contents/Resources/data"
chmod +x "$APP/Contents/MacOS/play"

PLIST="$APP/Contents/Info.plist"
pb() { /usr/libexec/PlistBuddy -c "$1" "$PLIST" >/dev/null 2>&1 || true; }
pb "Delete :CFBundleShortVersionString"; pb "Add :CFBundleShortVersionString string ${IVAN_VERSION}"
pb "Delete :CFBundleVersion";            pb "Add :CFBundleVersion string ${IVAN_VERSION}"
pb "Delete :LSMinimumSystemVersion";     pb "Add :LSMinimumSystemVersion string ${MACOS_MIN}"

# Copy every non-system library the game needs into Contents/Frameworks,
# following dependencies of dependencies, and point all references at
# @rpath (= Contents/Frameworks).
FW="$APP/Contents/Frameworks"
EXE="$APP/Contents/MacOS/ivan"
EXTRA_LIB_DIRS="$DEPS/lib"
ORIG_EXE_DIR="$IVAN_INSTALL/bin"

# install_name_tool, quiet unless it actually fails (it always warns that it
# invalidates the code signature; everything is re-signed further down).
int() {
  local out
  out="$(install_name_tool "$@" 2>&1)" || { echo "$out" >&2; return 1; }
}

# otool needs an explicit -arch for universal files, or it prints every slice.
FIRST_ARCH="${ARCH%%;*}"
deps_of()   { otool -arch "$FIRST_ARCH" -L "$1" | tail -n +2 | awk '{print $1}'; }
own_id_of() { otool -arch "$FIRST_ARCH" -D "$1" | sed -n 2p; }

is_system_lib() {
  case "$1" in /usr/lib/*|/System/*) return 0 ;; esac
  return 1
}

rpaths_of() {
  otool -arch "$FIRST_ARCH" -l "$1" | awk '$1=="cmd" && $2=="LC_RPATH" {getline; getline; print $2}'
}

resolve_ref() {  # resolve_ref <reference> <original file that holds it>
  local ref="$1" holder="$2" holder_dir rest r cand
  holder_dir="$(dirname "$holder")"
  case "$ref" in
    @loader_path/*)     cand="$holder_dir/${ref#@loader_path/}" ;;
    @executable_path/*) cand="$ORIG_EXE_DIR/${ref#@executable_path/}" ;;
    @rpath/*)
      rest="${ref#@rpath/}"
      for r in $(rpaths_of "$holder") $EXTRA_LIB_DIRS "$holder_dir"; do
        r="${r/@loader_path/$holder_dir}"
        r="${r/@executable_path/$ORIG_EXE_DIR}"
        if [[ -e "$r/$rest" ]]; then cand="$r/$rest"; break; fi
      done ;;
    *) cand="$ref" ;;
  esac
  [[ -n "${cand:-}" && -e "$cand" ]] || return 1
  echo "$cand"
}

bundle_deps() {  # bundle_deps <file inside bundle> <original location of that file>
  local file="$1" orig="$2" own_id ref base src new
  own_id="$(own_id_of "$file")"
  for ref in $(deps_of "$file"); do
    [[ "$ref" == "$own_id" ]] && continue
    is_system_lib "$ref" && continue
    base="$(basename "$ref")"
    new="@rpath/$base"
    if [[ ! -e "$FW/$base" ]]; then
      src="$(resolve_ref "$ref" "$orig")" || die "Cannot find '$ref' (needed by $(basename "$orig"))."
      echo "  bundling $base"
      cp -L "$src" "$FW/$base"
      chmod u+w "$FW/$base"
      int -id "$new" "$FW/$base"
      bundle_deps "$FW/$base" "$src"
    fi
    if [[ "$ref" != "$new" ]]; then int -change "$ref" "$new" "$file"; fi
  done
  # Drop build-machine search paths so nothing outside the bundle is used.
  for ref in $(rpaths_of "$file"); do
    case "$ref" in @*) ;; *) int -delete_rpath "$ref" "$file" ;; esac
  done
}

bundle_deps "$EXE" "$IVAN_INSTALL/bin/ivan"
if ! rpaths_of "$EXE" | grep -qx '@executable_path/../Frameworks'; then
  int -add_rpath @executable_path/../Frameworks "$EXE"
fi

say "Checking the bundle"
ok=1
for f in "$EXE" "$FW"/*.dylib; do
  [[ -e "$f" ]] || continue
  archs="$(lipo -archs "$f")"
  for a in $(echo "$ARCH" | tr ';' ' '); do
    case " $archs " in *" $a "*) ;; *) warn "$(basename "$f") lacks $a (has: $archs)"; ok=0 ;; esac
  done
  own="$(own_id_of "$f")"
  for ref in $(deps_of "$f"); do
    [[ "$ref" == "$own" ]] && continue
    case "$ref" in @rpath/*|/usr/lib/*|/System/*) ;; *) warn "$(basename "$f") still refers to $ref"; ok=0 ;; esac
  done
  echo "  $(basename "$f"): $archs"
done
[[ $ok == 1 ]] || die "Bundle check failed (see warnings above)."

# Apple Silicon refuses to run unsigned code, and install_name_tool has just
# invalidated the linker's signatures, so re-sign everything (ad-hoc,
# inside-out: libraries, then the game, then the app).
say "Signing (ad-hoc)"
for f in "$FW"/*.dylib "$EXE"; do
  if [[ -e "$f" ]]; then codesign --force --sign - --timestamp=none "$f"; fi
done
codesign --force --sign - --timestamp=none "$APP" \
  || warn "Signing the app wrapper failed; the game binary itself is signed and will still run."
if codesign --verify --deep --strict "$APP"; then
  echo "  signature OK"
else
  warn "codesign could not verify the app wrapper."
fi

if [[ -z "${NO_DMG:-}" ]]; then
  say "Creating disk image"
  ARCH_TAG="$(echo "$ARCH" | tr ';' '-')"
  if [[ "$ARCH" == *";"* ]]; then ARCH_TAG=universal; fi
  STAGE="$DIST/IVAN-${IVAN_VERSION}-macos-${ARCH_TAG}"
  DMG="$STAGE.dmg"
  rm -rf "$STAGE" "$DMG"
  mkdir -p "$STAGE"
  cp -R "$APP" "$STAGE/"
  ln -s /Applications "$STAGE/Applications"
  for doc in COPYING LICENSING NEWS MANUAL README.md; do
    if [[ -f "$IVAN_SRC/$doc" ]]; then cp "$IVAN_SRC/$doc" "$STAGE/"; fi
  done
  hdiutil create -quiet -volname "IVAN ${IVAN_VERSION}" -srcfolder "$STAGE" \
    -fs HFS+ -format UDZO -ov "$DMG"
  rm -rf "$STAGE"
  echo "  $DMG"
fi

say "Done"
echo "App:   $APP"
echo "Run:   open \"$APP\""
echo "Saves and settings: ~/Library/Application Support/IVAN"
