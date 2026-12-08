#!/bin/bash
set -euo pipefail

ffmpeg_version=8.1.4
# SHA-256 of the archive verified with the FFmpeg release signing key.
ffmpeg_sha256=8155bdaf6640bfcec206d543a152832d1737a225eb64edf7d9e4f912f0f04bac
dav1d_version=1.5.5
# SHA-256 published alongside the official VideoLAN source archive.
dav1d_sha256=ca96b1d0ba3f01f55de7231d775892b64994ba061aaeeaaa4f662a390b3abf9e

output="${1:-build/ffmpeg}"
if (( $# > 0 )); then shift; fi
if (( $# == 0 )); then set -- arm64 x86_64; fi
architectures=("$@")
dependencies=(meson ninja pkg-config)
for architecture in "${architectures[@]}"; do
  case "$architecture" in
    arm64) ;;
    x86_64) dependencies+=(nasm) ;;
    *) printf 'Unsupported macOS architecture: %s\n' "$architecture" >&2; exit 1 ;;
  esac
done
for dependency in "${dependencies[@]}"; do
  if ! command -v "$dependency" >/dev/null; then
    printf 'Missing build tool: %s. Install Meson, Ninja, pkgconf, and NASM (for Intel builds).\n' "$dependency" >&2
    exit 1
  fi
done

work=$(mktemp -d "${TMPDIR:-/tmp}/phoenix-ffmpeg.XXXXXX")
trap 'rm -rf "$work"' EXIT
script_dir=$(cd "$(dirname "$0")" && pwd)

fetch_source() {
  local url="$1" sha256="$2" name archive
  name="${url##*/}"
  archive="$work/$name"
  if [[ -f "$script_dir/$name" ]]; then
    cp "$script_dir/$name" "$archive"
  elif [[ -f "$output/Resources/FFmpeg/$name" ]]; then
    cp "$output/Resources/FFmpeg/$name" "$archive"
  else
    curl --proto '=https' --fail --location --silent --show-error --retry 3 \
      --connect-timeout 15 --max-time 180 --output "$archive" "$url"
  fi
  printf '%s  %s\n' "$sha256" "$archive" | shasum -a 256 --check
  tar -xJf "$archive" -C "$work"
}

fetch_source "https://ffmpeg.org/releases/ffmpeg-$ffmpeg_version.tar.xz" "$ffmpeg_sha256"
fetch_source "https://downloads.videolan.org/pub/videolan/dav1d/$dav1d_version/dav1d-$dav1d_version.tar.xz" "$dav1d_sha256"
ffmpeg_source="$work/ffmpeg-$ffmpeg_version"
dav1d_source="$work/dav1d-$dav1d_version"

SDKROOT=$(xcrun --sdk macosx --show-sdk-path)
export SDKROOT
export MACOSX_DEPLOYMENT_TARGET=11.5
workers=$(sysctl -n hw.logicalcpu 2>/dev/null || printf '4\n')
# MPEG program streams can use the raw MPEG video demuxer to identify their video codec.
demuxers=avi,matroska,mov,mpegps,mpegvideo
video_decoders=av1,dnxhd,dvvideo,ffv1,h263,h264,hevc,huffyuv,libdav1d,mjpeg,mpeg1video,mpeg2video,mpeg4,msmpeg4v1,msmpeg4v2,msmpeg4v3,prores,rawvideo,rv10,rv20,rv30,rv40,snow,theora,vc1,vp6,vp6a,vp6f,vp8,vp9,vvc,wmv1,wmv2,wmv3
audio_decoders=aac,ac3,alac,dca,eac3,flac,mp2,mp3,opus,pcm_alaw,pcm_mulaw,pcm_s16be,pcm_s16le,pcm_s24be,pcm_s24le,pcm_s32be,pcm_s32le,pcm_u8,vorbis
parsers=aac,ac3,av1,dca,dnxhd,flac,h264,hevc,mjpeg,mpeg4video,mpegaudio,mpegvideo,opus,vc1,vorbis,vp8,vp9,vvc
filters=aresample,fps,format,hflip,scale,setsar,transpose,vflip
hwaccels=av1_videotoolbox,h263_videotoolbox,h264_videotoolbox,hevc_videotoolbox,mpeg1_videotoolbox,mpeg2_videotoolbox,mpeg4_videotoolbox,prores_videotoolbox,vp9_videotoolbox

for architecture in "${architectures[@]}"; do
  cpu_family="$architecture"
  if [[ "$architecture" == arm64 ]]; then cpu_family=aarch64; fi
  platform="$work/$architecture.ini"
  cat > "$platform" <<EOF
[binaries]
c = ['xcrun', '--sdk', 'macosx', 'clang']
ar = ['xcrun', '--sdk', 'macosx', 'ar']
strip = ['xcrun', '--sdk', 'macosx', 'strip']

[host_machine]
system = 'darwin'
cpu_family = '$cpu_family'
cpu = '$cpu_family'
endian = 'little'

[built-in options]
c_args = ['-arch', '$architecture', '-mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET']
c_link_args = ['-arch', '$architecture', '-mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET']
EOF
  dav1d_build="$work/dav1d-build-$architecture"
  dav1d_prefix="$work/dav1d-install-$architecture"
  meson setup --cross-file "$platform" --buildtype release --default-library static \
    --prefix "$dav1d_prefix" --libdir lib -Denable_tools=false -Denable_tests=false \
    "$dav1d_build" "$dav1d_source"
  meson compile -C "$dav1d_build" -j "$workers"
  meson install -C "$dav1d_build" --no-rebuild

  mkdir "$work/$architecture"
  (
    cd "$work/$architecture"
    flags="-arch $architecture -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET"
    export PKG_CONFIG_PATH= PKG_CONFIG_LIBDIR="$dav1d_prefix/lib/pkgconfig"
    # extract_extradata keeps MPEG sequence headers available after an input seek.
    "$ffmpeg_source/configure" \
      --target-os=darwin --arch="$architecture" --enable-cross-compile \
      --cc='xcrun --sdk macosx clang' \
      --extra-cflags="$flags" --extra-ldflags="$flags" \
      --disable-autodetect --disable-network --disable-everything \
      --disable-debug --disable-doc --disable-ffplay --disable-avdevice \
      --disable-x86asm --disable-shared --enable-static --enable-zlib \
      --pkg-config-flags=--static --enable-libdav1d \
      --enable-videotoolbox --enable-hwaccel="$hwaccels" \
      --enable-protocol=file,pipe --enable-demuxer="$demuxers" \
      --enable-decoder="$video_decoders,$audio_decoders" --enable-parser="$parsers" \
      --enable-bsf=extract_extradata \
      --enable-encoder=pcm_s16le,rawvideo --enable-muxer=pcm_s16le,rawvideo \
      --enable-filter="$filters"
    make -j "$workers" ffmpeg ffprobe
  )
done

mkdir -p "$output/Helpers" "$output/Resources/FFmpeg"
for tool in ffmpeg ffprobe; do
  slices=()
  for architecture in "${architectures[@]}"; do
    slices+=("$work/$architecture/$tool")
  done
  if (( ${#slices[@]} == 1 )); then
    cp "${slices[0]}" "$output/Helpers/$tool"
  else
    lipo -create "${slices[@]}" -output "$output/Helpers/$tool"
  fi
done

cp "$work/ffmpeg-$ffmpeg_version.tar.xz" "$work/dav1d-$dav1d_version.tar.xz" \
  "$ffmpeg_source/COPYING.LGPLv2.1" "$ffmpeg_source/LICENSE.md" \
  "$0" "$output/Resources/FFmpeg/"
cp "$dav1d_source/COPYING" "$output/Resources/FFmpeg/dav1d-COPYING"
