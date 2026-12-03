# Video preview fixtures

Each clip has a green frame at 10% of its duration and blue frames at 50%. The AV1 WebM is a remux of the synthetic AV1 MKV and retains its silent Opus audio track. The program stream fixtures contain MPEG-2 video (`preview.mpg`) and MPEG-1 video (`preview.mpeg`). The MPEG-1 clip has B-frames and 24-frame GOPs, with a green frame at 30% to check seek accuracy before the color changes.

To recreate the additional fixtures from this directory, use Python 3 and a full FFmpeg build.

```bash
ffmpeg -i av1-preview.mkv -map 0:v:0 -map 0:a:0 -c copy \
  -fflags +bitexact -f webm av1-preview.webm

frames=$(mktemp)
trap 'rm -f "$frames"' EXIT
make_frames() {
  python3 - "$frames" "$@" <<'PY'
import sys

width, height, green_frames, blue_frames = map(int, sys.argv[2:])
with open(sys.argv[1], "wb") as video:
    for color, count in (((0, 255, 0), green_frames), ((0, 0, 255), blue_frames)):
        frame = bytes(color) * width * height
        for _ in range(count):
            video.write(frame)
PY
}

encode() {
  ffmpeg -f rawvideo -pixel_format rgb24 -video_size 64x48 -framerate 24 \
    -i "$frames" -c:v "$1" -pix_fmt yuv420p -g 12 -q:v 3 -threads 1 \
    -fflags +bitexact -flags:v +bitexact -f "$2" "$3"
}
make_frames 64 48 36 60
encode mpeg4 mp4 preview.m4v
encode mpeg4 avi preview.avi
encode mpeg2video vob preview.mpg

make_frames 352 288 80 170
ffmpeg -f rawvideo -pixel_format rgb24 -video_size 352x288 -framerate 25 \
  -i "$frames" -c:v mpeg1video -pix_fmt yuv420p -g 24 -bf 2 -b:v 1150k -threads 1 \
  -fflags +bitexact -flags:v +bitexact -f mpeg preview.mpeg
```
