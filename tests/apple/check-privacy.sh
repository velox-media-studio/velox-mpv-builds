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

for name in Libmpv MoltenVK; do
  fw="${dir}/${name}.framework"
  ios=1
  manifest="${fw}/PrivacyInfo.xcprivacy"
  if [ -d "${fw}/Versions" ]; then
    ios=0
    manifest="${fw}/Versions/A/Resources/PrivacyInfo.xcprivacy"
  fi
  [ -f "$manifest" ] || { fail "${name}: no manifest at ${manifest}"; continue; }
  plutil -lint -s "$manifest" || { fail "${name}: manifest is not a property list"; continue; }
  [ "$(plutil -extract NSPrivacyTracking raw "$manifest")" = "false" ] ||
    fail "${name}: NSPrivacyTracking is not false"
  [ "$(plutil -extract NSPrivacyCollectedDataTypes raw "$manifest")" = "0" ] ||
    fail "${name}: collected data types are not empty"

  declared=""
  count="$(plutil -extract NSPrivacyAccessedAPITypes raw "$manifest")"
  i=0
  while [ "$i" -lt "$count" ]; do
    key="NSPrivacyAccessedAPITypes.${i}"
    type="$(plutil -extract "${key}.NSPrivacyAccessedAPIType" raw "$manifest")"
    [ "$(plutil -extract "${key}.NSPrivacyAccessedAPITypeReasons" raw "$manifest")" -gt 0 ] ||
      fail "${name}: ${type} has no reason"
    declared="${declared}${type#NSPrivacyAccessedAPICategory}
"
    i=$((i + 1))
  done
  declared="$(printf '%s' "$declared" | sort)"

  # Imported C functions and classes, then Objective-C selectors.
  symbols="$(xcrun nm -u "${fw}/${name}" | sed 's/\$.*INODE64$//')"
  selectors="$(xcrun otool -v -s __TEXT __objc_methname "${fw}/${name}")"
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
