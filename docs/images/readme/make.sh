#!/bin/bash
# Makes every picture in README.md. Needs fontTools, Chrome, cwebp and ffmpeg with SVT-AV1.
#   make.sh draw <InterVariable.ttf>    the ribbon, the numbers and the iPhone
#   make.sh film <folder>               the recordings, from website/media/record.sh
# film takes the folder record.sh writes: masters/<scene>-dark-<wide|narrow>.mkv and stills/.
# draw.py says how the pieces fit together.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); tmp=$(mktemp -d); trap 'rm -rf "$tmp" "$here"/*.tmp.svg' EXIT
chrome=${CHROME:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}
film() { # scene, take, width, still, name
  ffmpeg -v error -y -i "$from/masters/$1-dark-$2.mkv" -an -vf "fps=30,scale=$3:-2:flags=lanczos:out_color_matrix=bt709:out_range=tv,format=yuv420p10le" \
    -c:v libsvtav1 -preset 4 -crf 40 -svtav1-params scm=1:tune=0 -color_primaries bt709 -color_trc iec61966-2-1 -colorspace bt709 -loop 0 -f avif "$here/$5.avif"
  # For reduced motion, and for a browser that can't play the recording.
  ffmpeg -v error -y -i "$from/stills/$1-$4-dark-$2.png" -vf "scale=$3:-2:flags=lanczos" "$tmp/$5.png"; cwebp -quiet -q 80 "$tmp/$5.png" -o "$here/$5.webp"
}
case ${1:-} in
draw)
  python3 "$here/draw.py" "$2" "$here/../../../website/assets/app/phone-frame.webp"
  for p in "phone 838,460 2" "phone-s 324,480 3"; do
    read -r name size scale <<< "$p"
    "$chrome" --headless=new --no-first-run --hide-scrollbars --user-data-dir="$tmp/chrome" --force-device-scale-factor="$scale" --window-size="$size" --screenshot="$tmp/$name.png" "file://$here/$name.tmp.svg" 2> /dev/null
    cwebp -quiet -q 84 -m 6 -sharp_yuv "$tmp/$name.png" -o "$here/$name.webp"
  done
  ;;
film) from=$2; film pages wide 1680 end pages; film pages narrow 880 end pages-s; film family wide 1680 still family; film family narrow 880 still family-s;;
*) sed -n '2,8p' "$0"; exit 1;;
esac
