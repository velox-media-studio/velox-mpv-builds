#!/usr/bin/env bash
# Check the privacy manifests of Libmpv and MoltenVK in a framework directory:
# present, readable, and declaring the "required reason" categories that match
# the system functions the library imports.
# usage: check-privacy.sh [--framework-dir] DIR
# Compatible with macOS bash 3.2.

set -euo pipefail

[ "${1:-}" = "--framework-dir" ] && shift
dir="${1:?usage: check-privacy.sh [--framework-dir] DIR}"
failed=0
fail() { echo "privacy: $*" >&2; failed=1; }

HOST_OS="$(uname -s)"
if [ "$HOST_OS" = "Darwin" ]; then
  NM_CMD="xcrun nm"
  OTOOL_CMD="xcrun otool"
else
  NM_CMD="${NM:-$(command -v llvm-nm || command -v llvm-nm-21 || command -v llvm-nm-20 || command -v llvm-nm-19 || command -v llvm-nm-18 || command -v nm)}"
  OTOOL_CMD="${OTOOL:-$(command -v otool || command -v llvm-otool || command -v llvm-otool-21 || command -v llvm-otool-20 || command -v llvm-otool-19 || command -v llvm-otool-18)}"
fi

_read_manifest_declared() {
  local manifest="$1"
  if command -v plutil >/dev/null 2>&1; then
    plutil -lint -s "$manifest" || return 2
    [ "$(plutil -extract NSPrivacyTracking raw "$manifest")" = "false" ] || return 3
    [ "$(plutil -extract NSPrivacyCollectedDataTypes raw "$manifest")" = "0" ] || return 4
    local count i key type out=""
    count="$(plutil -extract NSPrivacyAccessedAPITypes raw "$manifest")"
    i=0
    while [ "$i" -lt "$count" ]; do
      key="NSPrivacyAccessedAPITypes.${i}"
      type="$(plutil -extract "${key}.NSPrivacyAccessedAPIType" raw "$manifest")"
      [ "$(plutil -extract "${key}.NSPrivacyAccessedAPITypeReasons" raw "$manifest")" -gt 0 ] || return 5
      out="${out}${type#NSPrivacyAccessedAPICategory}
"
      i=$((i + 1))
    done
    printf '%s' "$out" | sort
  else
    python3 - "$manifest" <<'PY'
import plistlib, sys
try:
    with open(sys.argv[1], "rb") as f:
        d = plistlib.load(f)
except Exception:
    sys.exit(2)
if d.get("NSPrivacyTracking") is not False:
    sys.exit(3)
if len(d.get("NSPrivacyCollectedDataTypes", [])) != 0:
    sys.exit(4)
out = []
for item in d.get("NSPrivacyAccessedAPITypes", []):
    t = item.get("NSPrivacyAccessedAPIType", "")
    if not item.get("NSPrivacyAccessedAPITypeReasons"):
        sys.exit(5)
    prefix = "NSPrivacyAccessedAPICategory"
    out.append(t[len(prefix):] if t.startswith(prefix) else t)
for line in sorted(out):
    print(line)
PY
  fi
}

for name in Libmpv MoltenVK; do
  fw="${dir}/${name}.framework"
  ios=1
  manifest="${fw}/PrivacyInfo.xcprivacy"
  if [ -d "${fw}/Versions" ]; then
    ios=0
    manifest="${fw}/Versions/A/Resources/PrivacyInfo.xcprivacy"
  fi
  [ -f "$manifest" ] || { fail "${name}: no manifest at ${manifest}"; continue; }
  rc=0
  declared="$(_read_manifest_declared "$manifest")" || rc=$?
  if [ "$rc" -eq 2 ]; then
    fail "${name}: manifest is not a property list"; continue
  elif [ "$rc" -eq 3 ]; then
    fail "${name}: NSPrivacyTracking is not false"
  elif [ "$rc" -eq 4 ]; then
    fail "${name}: collected data types are not empty"
  elif [ "$rc" -eq 5 ]; then
    fail "${name}: accessed API type has no reason"
  elif [ "$rc" -ne 0 ]; then
    fail "${name}: failed reading manifest (rc=${rc})"; continue
  fi

  # Imported C functions and classes, then Objective-C selectors.
  # shellcheck disable=SC2086
  symbols="$($NM_CMD -u "${fw}/${name}" | sed 's/\$.*INODE64$//')"
  # shellcheck disable=SC2086
  selectors="$($OTOOL_CMD -v -s __TEXT __objc_methname "${fw}/${name}")"
  used=""
  uses() { grep -Eq "$2" <<<"$1"; }
  if uses "$symbols" '^_(stat|fstat|fstatat|lstat|getattrlist|getattrlistbulk|fgetattrlist|getattrlistat)$|_NSFile(Creation|Modification)Date$|_NSURL(Creation|ContentModification)DateKey$'; then
    used="${used}FileTimestamp
"
  fi
  if uses "$symbols" '^_mach_absolute_time$' || uses "$selectors" ' systemUptime$'; then
    used="${used}SystemBootTime
"
  fi
  # The macOS library keeps fstatfs(); the rule is about iOS and its relatives.
  if uses "$symbols" '^_f?stat(v)?fs$|_NSFileSystem(Free)?Size$|_NSURLVolume.*CapacityKey$'; then
    if [ "$ios" -eq 1 ]; then
      used="${used}DiskSpace
"
    fi
  fi
  if uses "$symbols" '_OBJC_CLASS_\$_NSUserDefaults$'; then
    used="${used}UserDefaults
"
  fi
  if uses "$selectors" ' activeInputModes$'; then
    used="${used}ActiveKeyboards
"
  fi
  used="$(printf '%s' "$used" | sort)"

  [ "$declared" = "$used" ] ||
    fail "${name}: declares [$(echo $declared)] but imports [$(echo $used)]"
  [ "$failed" -ne 0 ] || echo "privacy: ${name}: $(echo $declared)"
done
exit "$failed"
