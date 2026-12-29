#!/usr/bin/env bash
# Assemble libmpv-android.zip and libmpv-android-symbols.zip from per-ABI stages.
# Compatible with bash 3.2.

set -euo pipefail

_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
. "${_script_dir}/lib/common.sh"
unset _script_dir

usage() {
  cat <<'EOF'
Usage: scripts/package-android.sh --input DIR [--out DIR]

  --input DIR   directory containing arm64-v8a, armeabi-v7a and x86_64 stages
  --out DIR     output directory (default: <repo>/dist)
EOF
}

INPUT_DIR=""
OUT_DIR="${REPO_ROOT}/dist"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --input)
      [ "$#" -ge 2 ] || die "--input requires a value"
      INPUT_DIR="$2"
      shift 2
      ;;
    --input=*)
      INPUT_DIR="${1#--input=}"
      shift
      ;;
    --out)
      [ "$#" -ge 2 ] || die "--out requires a value"
      OUT_DIR="$2"
      shift 2
      ;;
    --out=*)
      OUT_DIR="${1#--out=}"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

[ -n "$INPUT_DIR" ] || { usage >&2; die "--input is required"; }
[ -d "$INPUT_DIR" ] || die "input directory not found: ${INPUT_DIR}"
INPUT_DIR="$(cd "$INPUT_DIR" && pwd)"
require_cmd awk cp df find grep head mktemp readelf rm sed wc zip

ABIS="arm64-v8a armeabi-v7a x86_64"
for abi in $ABIS; do
  [ -d "${INPUT_DIR}/${abi}/jniLibs/${abi}" ] || die "missing staged library: ${INPUT_DIR}/${abi}/jniLibs/${abi}"
  [ -f "${INPUT_DIR}/${abi}/jniLibs/${abi}/libmpv.so" ] || die "missing stripped libmpv.so for ${abi}"
  [ -f "${INPUT_DIR}/${abi}/symbols/jniLibs/${abi}/libmpv.so" ] || die "missing unstripped libmpv.so for ${abi}"
  [ -f "${INPUT_DIR}/${abi}/fonts.conf" ] || die "missing fonts.conf for ${abi}"
  [ -f "${INPUT_DIR}/${abi}/licenses/LICENSE" ] || die "missing licenses for ${abi}"
  [ -d "${INPUT_DIR}/${abi}/include/mpv" ] || die "missing headers for ${abi}"
done

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/velox-android-package.XXXXXX")"
cleanup() {
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT INT TERM

STAGE_MAIN="${TMP_ROOT}/main"
STAGE_SYMBOLS="${TMP_ROOT}/symbols"
mkdir -p "$STAGE_MAIN" "$STAGE_SYMBOLS"

_build_id() {
  local out
  out="$(readelf -n "$1")"
  printf '%s\n' "$out" | sed -n 's/.*Build ID: \([0-9a-fA-F][0-9a-fA-F]*\).*/\1/p' | head -n 1
}

for abi in $ABIS; do
  mkdir -p "${STAGE_MAIN}/jniLibs/${abi}" "${STAGE_SYMBOLS}/jniLibs/${abi}"
  main_lib="${INPUT_DIR}/${abi}/jniLibs/${abi}/libmpv.so"
  sym_lib="${INPUT_DIR}/${abi}/symbols/jniLibs/${abi}/libmpv.so"
  main_id="$(_build_id "$main_lib")"
  sym_id="$(_build_id "$sym_lib")"
  if [ -z "$main_id" ] || [ "$main_id" != "$sym_id" ]; then
    die "${abi}: build-id mismatch between stripped ('${main_id}') and unstripped ('${sym_id}') library"
  fi
  cp "$main_lib" "${STAGE_MAIN}/jniLibs/${abi}/libmpv.so"
  cp "$sym_lib" "${STAGE_SYMBOLS}/jniLibs/${abi}/libmpv.so"
  chmod 755 "${STAGE_MAIN}/jniLibs/${abi}/libmpv.so" "${STAGE_SYMBOLS}/jniLibs/${abi}/libmpv.so"
  printf '%s: build-id %s\n' "$abi" "$main_id"
done

FIRST_ABI="arm64-v8a"
cp -R "${INPUT_DIR}/${FIRST_ABI}/include" "${STAGE_MAIN}/include"
cp "${INPUT_DIR}/${FIRST_ABI}/fonts.conf" "${STAGE_MAIN}/fonts.conf"
cp -R "${INPUT_DIR}/${FIRST_ABI}/licenses" "${STAGE_MAIN}/licenses"

{
  printf 'libmpv-android\n'
  printf 'mpv_version=%s\n' "$MPV_VERSION"
  printf 'build_revision=%s\n' "$BUILD_REVISION"
  printf 'android_min_api=%s\n' "$ANDROID_MIN_API"
  printf 'android_ndk_version=%s\n' "$ANDROID_NDK_VERSION"
  printf 'abis=%s\n' "$ABIS"
  if [ -n "${GITHUB_SHA:-}" ]; then
    printf 'source_commit=%s\n' "$GITHUB_SHA"
  elif git -C "$REPO_ROOT" rev-parse HEAD >/dev/null 2>&1; then
    printf 'source_commit=%s\n' "$(git -C "$REPO_ROOT" rev-parse HEAD)"
  fi
  for abi in $ABIS; do
    printf 'build_id_%s=%s\n' "$abi" "$(_build_id "${STAGE_MAIN}/jniLibs/${abi}/libmpv.so")"
  done
} > "${STAGE_MAIN}/VERSION.txt"
cp "${STAGE_MAIN}/VERSION.txt" "${STAGE_SYMBOLS}/VERSION.txt"

mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
rm -f "${OUT_DIR}/libmpv-android.zip" "${OUT_DIR}/libmpv-android-symbols.zip"
( cd "$STAGE_MAIN" && zip -X -qr "${OUT_DIR}/libmpv-android.zip" . )
( cd "$STAGE_SYMBOLS" && zip -X -qr "${OUT_DIR}/libmpv-android-symbols.zip" . )

MAIN_SIZE="$(wc -c < "${OUT_DIR}/libmpv-android.zip" | tr -d ' ')"
SYMBOLS_SIZE="$(wc -c < "${OUT_DIR}/libmpv-android-symbols.zip" | tr -d ' ')"
log_info "wrote ${OUT_DIR}/libmpv-android.zip (${MAIN_SIZE} bytes)"
log_info "wrote ${OUT_DIR}/libmpv-android-symbols.zip (${SYMBOLS_SIZE} bytes)"
