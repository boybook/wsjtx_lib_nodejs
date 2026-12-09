#!/usr/bin/env bash
# Build the macOS native dependencies for a prebuild that runs on every macOS
# at or above MACOSX_DEPLOYMENT_TARGET, independent of the build host's version.
#
# Homebrew bottles are built for the runner's own macOS (26 on current arm64
# runners), and linking them raises the prebuild's minimum to match. Instead:
#   - gfortran comes from the R project's macOS toolchain, whose runtime
#     targets macOS 11; the runtime is linked statically (see CMakeLists.txt).
#   - FFTW is built here from source as static archives for the target version.
#
# Usage: scripts/macos-build-deps.sh <arm64|x64> <deps-dir>
# Prints FC=... and PKG_CONFIG_PATH=... lines for the caller's environment.
set -euo pipefail

ARCH="${1:?arch (arm64|x64) required}"
DEPS_DIR="${2:?deps dir required}"
: "${MACOSX_DEPLOYMENT_TARGET:=14.0}"
export MACOSX_DEPLOYMENT_TARGET

GFORTRAN_URL="https://github.com/R-macos/gcc-14-branch/releases/download/gcc-14.2-darwin-r2.1/gfortran-14.2-darwin20-r2-universal.tar.xz"
GFORTRAN_SHA256="adf14be50fa59e8cdd3d67ee727556e6b7559949101065d8218628c46e896903"
FFTW_VERSION="3.3.10"
FFTW_SHA256="56c932549852cddcfafdab3820b0200c7742675be92179e59e6215b340e26467"

case "$ARCH" in
  arm64) GCC_TRIPLE="aarch64-apple-darwin20.0"; CLANG_ARCH="arm64";  FFTW_SIMD="--enable-neon" ;;
  x64)   GCC_TRIPLE="x86_64-apple-darwin20.0";  CLANG_ARCH="x86_64"; FFTW_SIMD="--enable-sse2 --enable-avx --enable-avx2" ;;
  *) echo "unknown arch: $ARCH" >&2; exit 1 ;;
esac

mkdir -p "$DEPS_DIR"
DEPS_DIR="$(cd "$DEPS_DIR" && pwd)"
SRC_DIR="$DEPS_DIR/src"
PREFIX="$DEPS_DIR/$ARCH"
mkdir -p "$SRC_DIR" "$PREFIX"
export SDKROOT="${SDKROOT:-$(xcrun --show-sdk-path)}"

fetch() { # url sha256 dest
  if [ ! -f "$3" ] || ! echo "$2  $3" | shasum -a 256 -c - >/dev/null 2>&1; then
    curl -fsSL --retry 3 -o "$3.tmp" "$1"
    echo "$2  $3.tmp" | shasum -a 256 -c - >&2
    mv "$3.tmp" "$3"
  fi
}

# gfortran toolchain. The driver wrapper hard-codes /opt/gfortran, but the
# per-target compiler binaries are relocatable and are what we use.
GFORTRAN_ROOT="$DEPS_DIR/gfortran"
FC="$GFORTRAN_ROOT/opt/gfortran/bin/$GCC_TRIPLE-gfortran"
if [ ! -x "$FC" ]; then
  fetch "$GFORTRAN_URL" "$GFORTRAN_SHA256" "$SRC_DIR/gfortran.tar.xz"
  rm -rf "$GFORTRAN_ROOT" && mkdir -p "$GFORTRAN_ROOT"
  tar -xf "$SRC_DIR/gfortran.tar.xz" -C "$GFORTRAN_ROOT"
fi
"$FC" --version | head -1 >&2

# FFTW single precision, threads, Fortran wrappers (wsjtx calls sfftw_*), static.
if [ ! -f "$PREFIX/lib/libfftw3f.a" ]; then
  fetch "https://www.fftw.org/fftw-$FFTW_VERSION.tar.gz" "$FFTW_SHA256" "$SRC_DIR/fftw.tar.gz"
  BUILD="$SRC_DIR/fftw-$ARCH"
  rm -rf "$BUILD" && mkdir -p "$BUILD"
  tar -xzf "$SRC_DIR/fftw.tar.gz" -C "$BUILD" --strip-components=1
  (
    cd "$BUILD"
    # shellcheck disable=SC2086
    ./configure --prefix="$PREFIX" \
      --enable-float --enable-threads $FFTW_SIMD \
      --disable-shared --enable-static --with-pic \
      F77="$FC" CC="clang -arch $CLANG_ARCH" \
      CFLAGS="-O3 -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET" >&2
    make -j"$(sysctl -n hw.ncpu)" >&2
    make install >&2
  )
fi

echo "FC=$FC"
echo "PKG_CONFIG_PATH=$PREFIX/lib/pkgconfig"
