#!/usr/bin/env bash
# Package Apple slices into Libmpv.xcframework.zip, MoltenVK.xcframework.zip,
# dSYMs.zip and SHA256SUMS.
# Compatible with macOS bash 3.2.

set -euo pipefail

_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
. "${_script_dir}/lib/common.sh"
unset _script_dir

usage() {
  cat <<'USAGE'
Usage: scripts/package-apple.sh [--input DIR] [--out DIR]

  --input DIR  directory containing macos-arm64, ios-arm64 and
               ios-arm64-simulator slice stages (default: <repo>/dist)
  --out DIR    output directory for the zip archives and SHA256SUMS
               (default: same as --input)
USAGE
}

INPUT_DIR=""
OUT_DIR=""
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

INPUT_DIR="${INPUT_DIR:-${REPO_ROOT}/dist}"
OUT_DIR="${OUT_DIR:-$INPUT_DIR}"
[ -d "$INPUT_DIR" ] || die "input directory not found: ${INPUT_DIR}"
INPUT_DIR="$(cd "$INPUT_DIR" && pwd)"
mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

HOST_OS="$(uname -s)"
if [ "$HOST_OS" = "Darwin" ]; then
  require_cmd awk codesign cp find lipo mkdir mktemp python3 rm shasum unzip xcrun
  DWARFDUMP_CMD=(xcrun dwarfdump)
else
  require_cmd awk codesign cp find mkdir mktemp python3 rm unzip
  DWARFDUMP_BIN="$(command -v llvm-dwarfdump || command -v llvm-dwarfdump-21 || command -v llvm-dwarfdump-20 || command -v llvm-dwarfdump-19 || command -v llvm-dwarfdump-18 || command -v dwarfdump || true)"
  [ -n "$DWARFDUMP_BIN" ] || die "llvm-dwarfdump not found"
  DWARFDUMP_CMD=("$DWARFDUMP_BIN")
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/velox-package-apple.XXXXXX")"
cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT INT TERM

# Fail unless a framework has a valid signature and, for the versioned macOS
# layout, still uses symlinks instead of copies.
check_framework() {
  local stage="$1"
  local slice="$2"
  local name="$3"
  local fw="$4"
  local entry output
  if [ "$slice" = "macos-arm64" ]; then
    for entry in Versions/Current "$name" Headers Resources Modules; do
      case "$entry" in
        Versions/Current|"$name") ;;
        *)
          if [ ! -e "${fw}/${entry}" ] && [ ! -L "${fw}/${entry}" ]; then
            continue
          fi
          ;;
      esac
      [ -L "${fw}/${entry}" ] || die "${stage}: ${slice}/${name}.framework/${entry} is not a symlink"
    done
  fi
  if ! output="$(codesign --verify --strict "$fw" 2>&1)"; then
    die "${stage}: ${slice}/${name}.framework failed signature verification: ${output}"
  fi
}

_create_xcframework() {
  local name="$1"
  local out="${WORK_DIR}/${name}.xcframework"
  if [ "$HOST_OS" = "Darwin" ]; then
    xcrun xcodebuild -create-xcframework \
      -framework "${INPUT_DIR}/macos-arm64/${name}.framework" \
      -framework "${INPUT_DIR}/ios-arm64/${name}.framework" \
      -framework "${INPUT_DIR}/ios-arm64-simulator/${name}.framework" \
      -output "$out" >/dev/null
    return 0
  fi
  mkdir -p "${out}/macos-arm64" "${out}/ios-arm64" "${out}/ios-arm64-simulator"
  cp -RP "${INPUT_DIR}/macos-arm64/${name}.framework" "${out}/macos-arm64/${name}.framework"
  cp -RP "${INPUT_DIR}/ios-arm64/${name}.framework" "${out}/ios-arm64/${name}.framework"
  cp -RP "${INPUT_DIR}/ios-arm64-simulator/${name}.framework" "${out}/ios-arm64-simulator/${name}.framework"
  python3 - "$out" "$name" <<'PY'
import os, plistlib, sys
out, name = sys.argv[1:3]
fw = f"{name}.framework"
info = {
    "AvailableLibraries": [
        {
            "BinaryPath": f"{fw}/Versions/A/{name}" if os.path.isdir(os.path.join(out, "macos-arm64", fw, "Versions")) else f"{fw}/{name}",
            "LibraryIdentifier": "macos-arm64",
            "LibraryPath": fw,
            "SupportedArchitectures": ["arm64"],
            "SupportedPlatform": "macos",
        },
        {
            "BinaryPath": f"{fw}/{name}",
            "LibraryIdentifier": "ios-arm64",
            "LibraryPath": fw,
            "SupportedArchitectures": ["arm64"],
            "SupportedPlatform": "ios",
        },
        {
            "BinaryPath": f"{fw}/{name}",
            "LibraryIdentifier": "ios-arm64-simulator",
            "LibraryPath": fw,
            "SupportedArchitectures": ["arm64"],
            "SupportedPlatform": "ios",
            "SupportedPlatformVariant": "simulator",
        },
    ],
    "CFBundlePackageType": "XFWK",
    "XCFrameworkFormatVersion": "1.0",
}
with open(os.path.join(out, "Info.plist"), "wb") as handle:
    plistlib.dump(info, handle, fmt=plistlib.FMT_XML, sort_keys=True)
PY
}

for slice in macos-arm64 ios-arm64 ios-arm64-simulator; do
  [ -d "${INPUT_DIR}/${slice}/Libmpv.framework" ] || die "missing ${INPUT_DIR}/${slice}/Libmpv.framework"
  [ -d "${INPUT_DIR}/${slice}/MoltenVK.framework" ] || die "missing ${INPUT_DIR}/${slice}/MoltenVK.framework"
  [ -d "${INPUT_DIR}/${slice}/dSYMs/Libmpv.framework.dSYM" ] || die "missing ${INPUT_DIR}/${slice}/dSYMs/Libmpv.framework.dSYM"
  for name in Libmpv MoltenVK; do
    check_framework "before packaging" "$slice" "$name" "${INPUT_DIR}/${slice}/${name}.framework"
  done
done
log_info "framework signatures and symlinks OK before packaging"

log_info "creating Libmpv.xcframework"
_create_xcframework Libmpv

log_info "creating MoltenVK.xcframework"
_create_xcframework MoltenVK

mkdir -p "${WORK_DIR}/dSYMs"
for slice in macos-arm64 ios-arm64 ios-arm64-simulator; do
  mkdir -p "${WORK_DIR}/dSYMs/${slice}"
  cp -RP "${INPUT_DIR}/${slice}/dSYMs/Libmpv.framework.dSYM" \
    "${WORK_DIR}/dSYMs/${slice}/Libmpv.framework.dSYM"
done

# Verify the xcframework metadata has exactly the three arm64 slices we ship.
python3 - "${WORK_DIR}" "${INPUT_DIR}" <<'PY'
import os
import plistlib
import subprocess
import sys

work, inputs = sys.argv[1:3]
expected = {
    "Libmpv.xcframework": {
        "macos-arm64": ("macos", "arm64"),
        "ios-arm64": ("ios", "arm64"),
        "ios-arm64-simulator": ("ios-simulator", "arm64"),
    },
    "MoltenVK.xcframework": {
        "macos-arm64": ("macos", "arm64"),
        "ios-arm64": ("ios", "arm64"),
        "ios-arm64-simulator": ("ios-simulator", "arm64"),
    },
}
slices = {
    "macos-arm64": "macos-arm64",
    "ios-arm64": "ios-arm64",
    "ios-arm64-simulator": "ios-arm64-simulator",
}
for name, want in expected.items():
    plist_path = os.path.join(work, name, "Info.plist")
    with open(plist_path, "rb") as handle:
        info = plistlib.load(handle)
    libs = info.get("AvailableLibraries", [])
    got = {}
    for lib in libs:
        ident = lib["LibraryIdentifier"]
        platform = lib["SupportedPlatform"]
        if lib.get("SupportedPlatformVariant") == "simulator":
            platform += "-simulator"
        archs = list(lib["SupportedArchitectures"])
        got[ident] = (platform, archs)
    if set(got) != set(want):
        raise SystemExit(f"{name}: unexpected library identifiers: {sorted(got)}")
    for ident, (platform, arch) in want.items():
        got_platform, got_archs = got[ident]
        if got_platform != platform:
            raise SystemExit(f"{name}/{ident}: platform {got_platform} != {platform}")
        if got_archs != [arch]:
            raise SystemExit(f"{name}/{ident}: architectures {got_archs} != [{arch}]")
    order = ["macos-arm64", "ios-arm64", "ios-arm64-simulator"]
    info["AvailableLibraries"] = sorted(
        info["AvailableLibraries"],
        key=lambda lib: order.index(lib["LibraryIdentifier"]),
    )
    with open(plist_path, "wb") as handle:
        plistlib.dump(info, handle, fmt=plistlib.FMT_XML, sort_keys=True)
    print(f"[info] {name}: slices {sorted(got)}")
PY

# Normalize the absolute binary path dsymutil records in Relocations/*.yml.
python3 - "${WORK_DIR}/dSYMs" <<'PYNORM'
import glob
import os
import re
import sys

root = sys.argv[1]
for path in glob.glob(os.path.join(root, "*", "Libmpv.framework.dSYM",
                                   "Contents", "Resources", "Relocations", "*", "*.yml")):
    with open(path, "r", encoding="utf-8") as handle:
        text = handle.read()
    text = re.sub(r"(?m)^binary-path:.*$",
                  "binary-path:     'Libmpv.framework/Libmpv'", text)
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(text)
PYNORM

# Fail if dSYM UUIDs do not match the shipped framework binaries.
for slice in macos-arm64 ios-arm64 ios-arm64-simulator; do
  if [ "$slice" = "macos-arm64" ]; then
    lib="${INPUT_DIR}/${slice}/Libmpv.framework/Versions/A/Libmpv"
  else
    lib="${INPUT_DIR}/${slice}/Libmpv.framework/Libmpv"
  fi
  lib_uuid="$("${DWARFDUMP_CMD[@]}" --uuid "$lib" | awk '{print $2}' | sort -u | tr '\n' ' ')"
  dsym_uuid="$("${DWARFDUMP_CMD[@]}" --uuid "${INPUT_DIR}/${slice}/dSYMs/Libmpv.framework.dSYM" | awk '{print $2}' | sort -u | tr '\n' ' ')"
  if [ -z "$lib_uuid" ] || [ "$lib_uuid" != "$dsym_uuid" ]; then
    die "${slice}: dSYM UUID '${dsym_uuid}' does not match binary UUID '${lib_uuid}'"
  fi
done
log_info "dSYM UUIDs match slice binaries"

_zip_dir() {
  local src_parent="$1"
  local top_name="$2"
  local out="$3"
  python3 - "$src_parent" "$top_name" "$out" <<'PY'
import os
import stat
import sys
import zipfile

parent, top, out = sys.argv[1:4]
root = os.path.join(parent, top)
fixed_date = (2000, 1, 1, 0, 0, 0)

def entries():
    if top != ".":
        yield top, os.lstat(root), b""
    for current, dirs, files in os.walk(root, topdown=True, followlinks=False):
        dirs.sort()
        files.sort()
        names = list(dirs) + list(files)
        names.sort()
        for name in names:
            path = os.path.join(current, name)
            rel = os.path.relpath(path, parent)
            st = os.lstat(path)
            data = b""
            if stat.S_ISLNK(st.st_mode):
                data = os.readlink(path).encode("utf-8")
            yield rel, st, data

with zipfile.ZipFile(out, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
    for rel, st, data in sorted(entries(), key=lambda item: item[0]):
        if rel.startswith(".DS_Store") or rel.endswith("/.DS_Store"):
            continue
        info = zipfile.ZipInfo(rel, date_time=fixed_date)
        info.create_system = 3
        if stat.S_ISLNK(st.st_mode):
            mode = 0o120777
            info.external_attr = (mode & 0xFFFF) << 16
            info.compress_type = zipfile.ZIP_STORED
        elif stat.S_ISDIR(st.st_mode):
            if not info.filename.endswith("/"):
                info.filename += "/"
            mode = 0o40755
            info.external_attr = ((mode & 0xFFFF) << 16) | 0x10
            info.compress_type = zipfile.ZIP_STORED
            data = b""
        else:
            mode = 0o100755 if (st.st_mode & 0o111) else 0o100644
            info.external_attr = (mode & 0xFFFF) << 16
            info.compress_type = zipfile.ZIP_DEFLATED
            with open(os.path.join(parent, rel), "rb") as handle:
                data = handle.read()
        zf.writestr(info, data)
PY
}

mkdir -p "$OUT_DIR"
rm -f "${OUT_DIR}/Libmpv.xcframework.zip" "${OUT_DIR}/MoltenVK.xcframework.zip" "${OUT_DIR}/dSYMs.zip" "${OUT_DIR}/SHA256SUMS"
_zip_dir "$WORK_DIR" "Libmpv.xcframework" "${OUT_DIR}/Libmpv.xcframework.zip"
_zip_dir "$WORK_DIR" "MoltenVK.xcframework" "${OUT_DIR}/MoltenVK.xcframework.zip"
_zip_dir "${WORK_DIR}/dSYMs" "." "${OUT_DIR}/dSYMs.zip"

# The zips are what users get, so check the frameworks as they unpack.
mkdir -p "${WORK_DIR}/unpacked"
for name in Libmpv MoltenVK; do
  unzip -q "${OUT_DIR}/${name}.xcframework.zip" -d "${WORK_DIR}/unpacked"
  for slice in macos-arm64 ios-arm64 ios-arm64-simulator; do
    check_framework "after packaging" "$slice" "$name" "${WORK_DIR}/unpacked/${name}.xcframework/${slice}/${name}.framework"
  done
done
log_info "framework signatures and symlinks OK in the packaged zips"

(
  cd "$OUT_DIR"
  : > SHA256SUMS
  for f in Libmpv.xcframework.zip MoltenVK.xcframework.zip dSYMs.zip; do
    printf '%s  %s\n' "$(sha256_file "$f")" "$f" >> SHA256SUMS
  done
)
log_info "wrote ${OUT_DIR}/Libmpv.xcframework.zip"
log_info "wrote ${OUT_DIR}/MoltenVK.xcframework.zip"
log_info "wrote ${OUT_DIR}/dSYMs.zip"
log_info "wrote ${OUT_DIR}/SHA256SUMS"
cat "${OUT_DIR}/SHA256SUMS"
