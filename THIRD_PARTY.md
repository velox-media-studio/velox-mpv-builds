# Third-party licenses

Generated from `sources.lock` by `scripts/gen-third-party.sh`; do not edit by hand.

mpv is built from the upstream source below plus the patches in `config/patches/`.

| Name | Version | License (SPDX) | Platform | Source |
| --- | --- | --- | --- | --- |
| mpv | 0.42.0 | LGPL-2.1-or-later | all | https://github.com/mpv-player/mpv.git |
| ffmpeg | 9.1 | LGPL-2.1-or-later | all | https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz |
| libplacebo | 7.387.0 | LGPL-2.1-or-later | all | https://github.com/haasn/libplacebo.git |
| libass | 0.17.5 | ISC | all | https://github.com/libass/libass/releases/download/0.17.5/libass-0.17.5.tar.xz |
| freetype | 2.15.0 | FTL | all | https://download.savannah.gnu.org/releases/freetype/freetype-2.15.0.tar.xz |
| harfbuzz | 15.2.0 | MIT-Modern-Variant | all | https://github.com/harfbuzz/harfbuzz/releases/download/15.2.0/harfbuzz-15.2.0.tar.xz |
| fribidi | 1.0.18 | LGPL-2.1-or-later | all | https://github.com/fribidi/fribidi/releases/download/v1.0.18/fribidi-1.0.18.tar.xz |
| libunibreak | 8.0 | Zlib | all | https://github.com/adah1972/libunibreak/releases/download/libunibreak_8_0/libunibreak-8.0.tar.gz |
| dav1d | 1.5.5 | BSD-2-Clause | all | https://downloads.videolan.org/pub/videolan/dav1d/1.5.5/dav1d-1.5.5.tar.xz |
| xxhash | 0.8.4 | BSD-2-Clause | all | https://github.com/Cyan4973/xxHash/archive/refs/tags/v0.8.4.tar.gz |
| glslang | 1.4.370.0 | BSD-3-Clause AND BSD-2-Clause AND MIT AND Apache-2.0 AND (GPL-3.0-or-later WITH Bison-exception-2.2) AND AML-glslang AND MIT-Khronos-old | all | https://github.com/KhronosGroup/glslang/archive/refs/tags/vulkan-sdk-1.4.370.0.tar.gz |
| moltenvk-all | 1.4.2 | Apache-2.0 | apple | https://github.com/KhronosGroup/MoltenVK/releases/download/v1.4.2/MoltenVK-all.tar |
| spirv-cross | 1.4.370.0 | MIT | apple,windows | https://github.com/KhronosGroup/SPIRV-Cross/archive/refs/tags/vulkan-sdk-1.4.370.0.tar.gz |
| vulkan-headers | 1.4.370.0 | Apache-2.0 | android,linux | https://github.com/KhronosGroup/Vulkan-Headers/archive/refs/tags/vulkan-sdk-1.4.370.0.tar.gz |
| fontconfig | 2.18.3 | HPND-sell-variant | android | https://gitlab.freedesktop.org/api/v4/projects/890/packages/generic/fontconfig/2.18.3/fontconfig-2.18.3.tar.xz |
| expat | 2.11.0 | MIT | android | https://github.com/libexpat/libexpat/releases/download/R_2_11_0/expat-2.11.0.tar.xz |
| zlib | 1.3.1 | Zlib | linux,windows | https://github.com/madler/zlib/releases/download/v1.3.1/zlib-1.3.1.tar.gz |
| nv-codec-headers | 13.0.19.0 | MIT | linux,windows | https://github.com/FFmpeg/nv-codec-headers/releases/download/n13.0.19.0/nv-codec-headers-13.0.19.0.tar.gz |
| wayland-protocols | 1.45 | MIT | linux | https://gitlab.freedesktop.org/wayland/wayland-protocols/-/releases/1.45/downloads/wayland-protocols-1.45.tar.xz |
| shaderc | 2026.5 | Apache-2.0 | windows | https://github.com/google/shaderc.git |
| spirv-tools | 1.4.370.0 | Apache-2.0 | windows | https://github.com/KhronosGroup/SPIRV-Tools.git |
| spirv-headers | 1.4.370.0 | MIT | windows | https://github.com/KhronosGroup/SPIRV-Headers.git |
| win-iconv | 0.0.11 | LicenseRef-public-domain | windows | https://github.com/win-iconv/win-iconv.git |

The Linux libraries also contain parts of the GCC runtime (libstdc++ and
libgcc) of the Ubuntu toolchain that built them, linked statically, under
GPL-3.0-or-later with the GCC Runtime Library Exception.

The Windows libraries also contain the C++, compiler and mingw-w64
runtimes of the llvm-mingw release named in `versions.env`, linked
statically, under their permissive licenses.
