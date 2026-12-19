#!/bin/bash
# Draws the website's clips and pictures of the app, without a window.
#   media/record.sh build                      compiles the scenes beside a copy of diri-odin/src
#   media/record.sh shoot <scene> <theme> <wide|narrow>    one scene, as a lossless master and its stills
#   node media/checkout.mjs ../diri-odin/build/media/checkout    the web pages the "computer" scene goes through
#   media/record.sh all                        every scene, three at a time (four minutes)
# Everything but the finished files stays in diri-odin/build/media (not in git).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); odin=$(cd "$here/../../diri-odin" && pwd); out=$odin/build/media
mkdir -p "$out/masters" "$out/stills"
case $1 in
build)
  rm -rf "$out/tree"; mkdir -p "$out/tree"
  for part in src assets sysport move rproto host windows; do cp -cR "$odin/$part" "$out/tree/$part"; done
  cp "$here/scenes.odin" "$out/tree/src/zz_website_scenes_tests.odin"
  swiftc -O "$here/pointers.swift" -o "$out/pointers"; "$out/pointers" "$out/pointers.bin"
  cd "$out/tree"
  odin build src -build-mode:test -o:none -use-separate-modules -minimum-os-version:14.0 -out:"$out/scenes" -define:ODIN_TEST_NAMES=diri.test_website_media -define:ODIN_TEST_THREADS=1 "-extra-linker-flags:-framework Cocoa -framework CoreAudio -framework Metal -framework QuartzCore -framework CoreText -framework CoreGraphics -framework ImageIO -lsqlite3"
  ;;
shoot)
  scene=$2 theme=$3 size=$4; id=$scene-$theme-$size
  case $scene-$size in
    window-*) w=1280 h=800;;
    closing-*) w=1120 h=600;; # about the sidebar: encode.sh keeps the left of it
    *-wide) w=1120 h=700;;
    *) w=440 h=600;;
  esac
  # The camera goes close to the turning pages, so that take has three pixels to a point.
  s=2; [ $scene-$size = pages-wide ] && s=3
  home=$(mktemp -d /tmp/diri-media-XXXX); pipe=$home/frames; mkfifo "$pipe"
  mkdir -p "$home"/{storefront,tidepool,field-notes}
  python3 "$here/day.py" "$home" "$scene"
  ffmpeg -v error -y -f rawvideo -pix_fmt bgra -s $((w * s))x$((h * s)) -framerate 60 -i "$pipe" -c:v libx264rgb -preset ultrafast -qp 0 "$out/masters/$id.mkv" &
  enc=$!
  cd "$out"; code=0
  HOME=$home MEDIA_SCENE=$scene MEDIA_THEME=$theme MEDIA_SCALE=$s MEDIA_W=$w MEDIA_H=$h MEDIA_NARROW=$([ "$size" = narrow ] && echo 1 || true) \
    MEDIA_OUT=$pipe MEDIA_CHECKOUT=$out/checkout MEDIA_STILLS=$home MEDIA_POINTERS=$out/pointers.bin MEDIA_MODELS=$here/models.json "$out/scenes" > "$out/$id.log" 2>&1 || code=$?
  grep MEDIA "$out/$id.log" || { tail -20 "$out/$id.log"; echo "$id: exit $code"; kill $enc 2>/dev/null || true; exit 1; }
  wait $enc
  for f in "$home"/*.bgra; do
    ffmpeg -v error -y -f rawvideo -pix_fmt bgra -s $((w * s))x$((h * s)) -i "$f" -frames:v 1 "$out/stills/$(basename "$f" .bgra)-$theme-$size.png"
  done
  rm -rf "$home"
  ;;
all)
  # A portrait clip stands beside its words; a phone gets one of those for every scene.
  for theme in dark light; do
    for scene in pages panes family window closing; do echo "$scene $theme wide"; done
    for scene in pages panes family model line; do echo "$scene $theme narrow"; done
    for scene in schedule computer; do echo "$scene $theme wide"; done
  done | xargs -P 3 -L 1 "$here/record.sh" shoot
  ;;
esac
