#!/usr/bin/env bash
# Validate sources.lock format and versions.env consistency.

set -euo pipefail

_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
. "${_script_dir}/lib/common.sh"
unset _script_dir

for key in MPV_VERSION BUILD_REVISION IOS_MIN_VERSION MACOS_MIN_VERSION ANDROID_MIN_API ANDROID_NDK_VERSION; do
  value="$(eval "printf '%s' \"\${${key}:-}\"")"
  [ -n "$value" ] || die "versions.env is missing ${key}"
done

validate_sources_lock

entry_count=0
mpv_locked_version=""
# shellcheck disable=SC2034
while IFS=$'\t' read -r name version type url revision license platform; do
  entry_count=$((entry_count + 1))
  if [ "$name" = "mpv" ]; then
    mpv_locked_version="$version"
  fi
done < <(lock_entries)

if [ -z "$mpv_locked_version" ]; then
  die "sources.lock has no mpv entry"
fi
if [ "$MPV_VERSION" != "$mpv_locked_version" ]; then
  die "versions.env MPV_VERSION (${MPV_VERSION}) does not match sources.lock mpv version (${mpv_locked_version})"
fi

log_info "sources.lock OK (${entry_count} entries); versions.env OK"
