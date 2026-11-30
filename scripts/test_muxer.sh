#!/usr/bin/env bash
# Verifies the MKV muxer against real ffmpeg/ffprobe (needs ffmpeg with libx264 + a Swift toolchain).
#  - 3 tracks (H.264 + two stereo AAC) with the right names, full decode without errors
#  - seeking works in the finished file
#  - files cut off mid-write (crash / power loss) still open and decode up to the cut
set -euo pipefail
cd "$(dirname "$0")/.."

swift build --product MatroskaSelfTest
BIN="$(swift build --product MatroskaSelfTest --show-bin-path)/MatroskaSelfTest"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
cd "$WORK"

ffmpeg -v error -f lavfi -i testsrc=size=640x360:rate=30 -t 10 -c:v libx264 -bf 0 -g 60 \
  -x264-params aud=1 -pix_fmt yuv420p -f h264 v.h264
ffmpeg -v error -f lavfi -i "sine=frequency=440:sample_rate=48000" -t 10 -ac 2 -c:a aac -b:a 160k -f adts app.aac
ffmpeg -v error -f lavfi -i "sine=frequency=880:sample_rate=48000" -t 10 -ac 2 -c:a aac -b:a 160k -f adts mic.aac

MKV_W=640 MKV_H=360 "$BIN" v.h264 app.aac mic.aac out.mkv 30

echo "--- streams"
STREAMS="$(ffprobe -v error -show_entries stream=codec_name,codec_type:stream_tags=title -of csv=p=0 out.mkv)"
echo "$STREAMS"
test "$(echo "$STREAMS" | wc -l)" -eq 3
echo "$STREAMS" | grep -q "h264,video,Screen"
echo "$STREAMS" | grep -q "aac,audio,Application Audio"
echo "$STREAMS" | grep -q "aac,audio,Microphone"

echo "--- duration"
DURATION="$(ffprobe -v error -show_entries format=duration -of csv=p=0 out.mkv)"
echo "$DURATION"
python3 -c "import sys; d=float(sys.argv[1]); sys.exit(0 if 9.5 < d < 10.6 else 1)" "$DURATION"

echo "--- full decode"
ffmpeg -v error -i out.mkv -f null -

echo "--- seek"
ffmpeg -v error -ss 7 -i out.mkv -t 1 -f null -

echo "--- crash simulation (file cut mid-write)"
SIZE="$(stat -c %s out.mkv 2>/dev/null || stat -f %z out.mkv)"
for pct in 20 50 83; do
  head -c $((SIZE * pct / 100 + 37)) out.mkv > "cut$pct.mkv"
  KINDS="$(ffprobe -v error -show_entries stream=codec_type -of csv=p=0 "cut$pct.mkv" | tr '\n' ' ')"
  FRAMES="$(ffprobe -v error -count_frames -select_streams v -show_entries stream=nb_read_frames -of csv=p=0 "cut$pct.mkv" 2>/dev/null || echo 0)"
  echo "cut at ${pct}%: tracks=[$KINDS] decodable video frames=$FRAMES"
  test "$KINDS" = "video audio audio "
  test "$FRAMES" -gt $((300 * pct / 100 - 90))
done

echo "ALL MUXER CHECKS PASSED"
