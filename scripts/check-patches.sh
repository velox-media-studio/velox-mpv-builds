#!/usr/bin/env bash
# Fetch the locked sources and apply every patch in config/patches to them.
# The Apple libraries are not built in CI, so this is what catches a patch that
# no longer applies. Compatible with macOS bash 3.2 and Linux bash.

set -euo pipefail

_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
. "${_script_dir}/lib/common.sh"
unset _script_dir

load_versions
"${REPO_ROOT}/scripts/fetch-sources.sh" --platform all

# Both platforms apply moltenvk, vulkan-dynamic-1.1 and ass-full-picture-when-cropped; Android adds android-vulkan-zerocopy; Linux applies ass-full-picture-when-cropped and wayland-1.22; Apple adds the rest.
apply_mpv_patches mpv-moltenvk-context.patch mpv-vulkan-dynamic-1.1.patch mpv-android-vulkan-zerocopy.patch mpv-ass-full-picture-when-cropped.patch mpv-no-subprocess.patch mpv-utils-mac-without-cocoa.patch \
  mpv-metal-context.patch mpv-vt-metal-device.patch mpv-no-fstatfs-on-ios.patch mpv-wayland-1.22.patch mpv-hwdec-map-fallback.patch
apply_source_patches freetype "${CONFIG_DIR}/patches"/freetype-*.patch
apply_source_patches libass "${CONFIG_DIR}/patches"/libass-*.patch
apply_source_patches libplacebo "${CONFIG_DIR}/patches"/libplacebo-*.patch
apply_source_patches ffmpeg "${CONFIG_DIR}/patches"/ffmpeg-*.patch
# Named apart from ffmpeg-*, which the Apple build applies as a whole.
apply_source_patches ffmpeg "${CONFIG_DIR}/patches/linux-ffmpeg-vulkan-headers.patch"

for patch_file in "${CONFIG_DIR}"/patches/*.patch; do
  name="${patch_file##*/}"
  grep -q "^${name} " "${SRC_DIR}"/*/.velox-patches \
    || die "no source tree has ${name} applied; add it to scripts/check-patches.sh"
done
log_info "all patches apply"
