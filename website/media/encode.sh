#!/bin/bash
# Turns what record.sh drew into the files the website serves.
#   media/encode.sh            everything
#   media/encode.sh <scene>    one scene
# Clips go to assets/clips as <scene>-<theme>-<wide|narrow>: an .mp4, the .webp of its first frame, and a
# -still.webp that stands in for the clip when motion is off. The Changes picture goes to assets/app.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); from=$here/../../diri-odin/build/media; clips=$here/../assets/clips; app=$here/../assets/app
mkdir -p "$clips"
clip() { # master, name, filter before anything else
  local tail; tail=$(basename "$1" .mkv)
  # 4:2:0 and BT.709, which every browser plays in hardware. No sound, so a phone may start it by itself.
  ffmpeg -v error -y -i "$1" -an -vf "${3}scale=out_color_matrix=bt709:out_range=tv:flags=lanczos+accurate_rnd+full_chroma_int,format=yuv420p" \
    -c:v libx264 -profile:v high -preset slower -tune animation -crf ${4:-24} -refs 3 -g 600 \
    -color_primaries bt709 -color_trc bt709 -colorspace bt709 -movflags +faststart "$clips/$2.mp4"
  # The poster is taken from the clip, so nothing shifts when the clip takes its place.
  ffmpeg -v error -y -i "$clips/$2.mp4" -frames:v 1 "/tmp/$2-poster.png"
  cwebp -quiet -q 82 -m 6 -sharp_yuv "/tmp/$2-poster.png" -o "$clips/$2.webp"; rm "/tmp/$2-poster.png"
  local scene=${tail%%-*} rest=${tail#*-}
  ffmpeg -v error -y -i "$from/stills/$scene-still-$rest.png" -vf "${3}null" "/tmp/$2-still.png"
  cwebp -quiet -q 82 -m 6 -sharp_yuv "/tmp/$2-still.png" -o "$clips/$2-still.webp"; rm "/tmp/$2-still.png"
}
picture() { # theme
  local png="$from/stills/window-still-$1-wide.png" w
  for w in 1120 2240 2560; do cwebp -quiet -near_lossless 60 -z 9 -resize $w 0 "$png" -o "$app/changes-$1-$w.webp"; done
  # A phone gets the diff itself, at a size it can read.
  ffmpeg -v error -y -i "$png" -vf "crop=1044:1300:1516:0" "/tmp/changes-$1.png"
  for w in 522 1044; do cwebp -quiet -near_lossless 60 -z 9 -resize $w 0 "/tmp/changes-$1.png" -o "$app/changes-phone-$1-$w.webp"; done
  rm "/tmp/changes-$1.png"
}
if [ "${1:-}" = -one ]; then
  id=$2; scene=${id%%-*}
  case $id in
    window-*) picture "$(cut -d- -f2 <<< "$id")";;
    closing-*) clip "$from/masters/$id.mkv" "${id%-wide}-narrow" "crop=880:1200:0:0,";;
    panes-*-wide) clip "$from/masters/$id.mkv" "$id" "" 29;; # everything in it moves
    *) clip "$from/masters/$id.mkv" "$id" "";;
  esac
  exit
fi
for theme in dark light; do
  for id in pages-$theme-wide pages-$theme-narrow panes-$theme-wide panes-$theme-narrow family-$theme-wide family-$theme-narrow \
    model-$theme-narrow line-$theme-narrow schedule-$theme-wide computer-$theme-wide closing-$theme-wide window-$theme-wide; do
    case $id in ${1:-}*) echo "$id";; esac
  done
done | xargs -P 4 -L 1 "$here/encode.sh" -one
