#!/bin/bash
set -euo pipefail

version=8.1.4
# SHA-256 of the archive verified with the FFmpeg release signing key.
sha256=8155bdaf6640bfcec206d543a152832d1737a225eb64edf7d9e4f912f0f04bac
archive_name="ffmpeg-$version.tar.xz"
source_url="https://ffmpeg.org/releases/$archive_name"

output="${1:-build/ffmpeg}"
if (( $# > 0 )); then shift; fi
if (( $# == 0 )); then set -- arm64 x86_64; fi
architectures=("$@")
for architecture in "${architectures[@]}"; do
  case "$architecture" in
    arm64|x86_64) ;;
    *) printf 'Unsupported macOS architecture: %s\n' "$architecture" >&2; exit 1 ;;
  esac
done

work=$(mktemp -d "${TMPDIR:-/tmp}/phoenix-ffmpeg.XXXXXX")
trap 'rm -rf "$work"' EXIT
archive="$work/$archive_name"
script_dir=$(cd "$(dirname "$0")" && pwd)
if [[ -f "$script_dir/$archive_name" ]]; then
  cp "$script_dir/$archive_name" "$archive"
elif [[ -f "$output/Resources/FFmpeg/$archive_name" ]]; then
  cp "$output/Resources/FFmpeg/$archive_name" "$archive"
else
  curl --proto '=https' --fail --location --silent --show-error --retry 3 \
    --connect-timeout 15 --max-time 180 --output "$archive" "$source_url"
fi
printf '%s  %s\n' "$sha256" "$archive" | shasum -a 256 --check
tar -xJf "$archive" -C "$work"
source_dir="$work/ffmpeg-$version"

SDKROOT=$(xcrun --sdk macosx --show-sdk-path)
export SDKROOT
export MACOSX_DEPLOYMENT_TARGET=11.5
workers=$(sysctl -n hw.logicalcpu 2>/dev/null || printf '4\n')
decoders=av1,dnxhd,dvvideo,ffv1,h264,hevc,huffyuv,mjpeg,mpeg1video,mpeg2video,mpeg4,msmpeg4v1,msmpeg4v2,msmpeg4v3,prores,rawvideo,rv10,rv20,rv30,rv40,snow,theora,vc1,vp6,vp6a,vp6f,vp8,vp9,vvc,wmv1,wmv2,wmv3
parsers=av1,dnxhd,h264,hevc,mjpeg,mpeg4video,mpegvideo,vc1,vp8,vp9,vvc
filters=fps,format,hflip,scale,setsar,transpose,vflip

for architecture in "${architectures[@]}"; do
  mkdir "$work/$architecture"
  (
    cd "$work/$architecture"
    flags="-arch $architecture -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET"
    "$source_dir/configure" \
      --target-os=darwin --arch="$architecture" --enable-cross-compile \
      --cc='xcrun --sdk macosx clang' \
      --extra-cflags="$flags" --extra-ldflags="$flags" \
      --disable-autodetect --disable-network --disable-everything \
      --disable-debug --disable-doc --disable-ffplay --disable-avdevice \
      --disable-x86asm --disable-shared --enable-static --enable-zlib \
      --enable-protocol=file,pipe --enable-demuxer=matroska \
      --enable-decoder="$decoders" --enable-parser="$parsers" \
      --enable-encoder=rawvideo --enable-muxer=rawvideo \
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

cp "$archive" "$source_dir/COPYING.LGPLv2.1" "$source_dir/LICENSE.md" \
  "$0" "$output/Resources/FFmpeg/"
