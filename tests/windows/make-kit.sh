#!/usr/bin/env bash
# Make what tests/windows/run.sh needs besides the package, on the Linux build
# machine: the frame test samples, and ffmpeg.exe and ffprobe.exe of the locked
# FFmpeg for the target. Run after scripts/build-windows.sh.
#
# usage: tests/windows/make-kit.sh <x86_64|arm64> KIT_DIR
# Needs the encoder libraries linux.yml installs for its sample tools.

set -euo pipefail

_test_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${_test_dir}/../.." && pwd)"
unset _test_dir
# shellcheck source=scripts/lib/common.sh
. "${REPO_ROOT}/scripts/lib/common.sh"

case "${1:-}" in
  x86_64) ARCH="$1" TARGET_CPU="x86_64" ;;
  arm64) ARCH="$1" TARGET_CPU="aarch64" ;;
  *) die "usage: make-kit.sh <x86_64|arm64> KIT_DIR" ;;
esac
[ -n "${2:-}" ] || die "usage: make-kit.sh <x86_64|arm64> KIT_DIR"
mkdir -p "$2/bin"
KIT="$(cd "$2" && pwd)"
src="${SRC_DIR}/ffmpeg"

# Native tools with encoders, only to write the samples: they may be GPL.
native="${BUILD_DIR}/windows/sample-tools"
if [ ! -x "${native}/ffmpeg" ] || [ ! -x "${native}/ffprobe" ]; then
  mkdir -p "$native"
  (cd "$native" && "$src/configure" --disable-autodetect --enable-pthreads --enable-zlib \
    --enable-gpl --enable-libx264 --enable-libx265 --enable-libsvtav1 \
    --enable-libvpx --enable-libopus --enable-libmp3lame \
    --disable-doc --disable-ffplay > configure.log && make -j"$(nproc)" ffmpeg ffprobe > make.log)
fi
PATH="${native}:${PATH}" python3 "${REPO_ROOT}/tests/frames/gen_samples.py" "${KIT}/media" \
  > "${BUILD_DIR}/windows/gen-samples.log" 2>&1 \
  || { tail -30 "${BUILD_DIR}/windows/gen-samples.log" >&2; die "sample generation failed"; }

prefix="${BUILD_DIR}/windows/${ARCH}/prefix"
target="${BUILD_DIR}/windows/${ARCH}/test-tools"
tools="${BUILD_DIR}/toolchain/llvm-mingw-${LLVM_MINGW_VERSION}-ucrt-ubuntu-22.04-x86_64/bin"
if [ ! -f "${target}/ffmpeg.exe" ] || [ ! -f "${target}/ffprobe.exe" ]; then
  mkdir -p "$target"
  (cd "$target" && PKG_CONFIG_LIBDIR="${prefix}/lib/pkgconfig" "$src/configure" \
    --enable-cross-compile --target-os=mingw32 "--arch=${TARGET_CPU}" \
    "--cross-prefix=${tools}/${TARGET_CPU}-w64-mingw32-" "--cc=${tools}/${TARGET_CPU}-w64-mingw32-clang" \
    "--ar=${tools}/llvm-ar" "--ranlib=${tools}/llvm-ranlib" "--nm=${tools}/llvm-nm" \
    "--strip=${tools}/llvm-strip" --pkg-config=pkg-config --pkg-config-flags=--static \
    --disable-autodetect --enable-w32threads --disable-pthreads --enable-zlib --enable-libdav1d \
    --disable-doc --disable-ffplay --enable-lto=thin "--extra-cflags=-I${prefix}/include" \
    "--extra-ldflags=-static -L${prefix}/lib" > configure.log \
    && make -j"$(nproc)" ffmpeg.exe ffprobe.exe > make.log) \
    || { tail -30 "${target}/ffbuild/config.log" >&2; die "test tool build failed"; }
fi
cp "${target}/ffmpeg.exe" "${target}/ffprobe.exe" "${KIT}/bin/"
du -sh "$KIT" >&2
