#!/usr/bin/env node
// Draws the app icon's two layers, the ribbon d, into assets/diri.icon and assets/diri-dev.icon,
// and the website's favicon.svg. build-icons.sh runs this first. Same ribbon and colours as docs/images/readme/draw.py.
//
//   front.svg  the stem and the bowl
//   back.svg   the flick, which passes behind the stem
//
// Icon Composer adds the light, the shadow and the tile; icon.json holds those settings.
import { writeFileSync } from 'node:fs';

const RIBBON = ['#ffb36b', '#ff8f5a', '#f2613d', '#e5455a', '#d93a6a', '#b0549a', '#8a78d8'];
const DEV = ['#b9f3e4', '#7fe3e8', '#4cc6f2', '#389cf2', '#3d74ec', '#5657df', '#8878de'];
const STRAND = 25.5, HALF = STRAND * 3.5; // seven strands that touch
const STEM = 616, TOP = 206, CX = 412, CY = 604, R = 206, END = [838, 762];

// The line down the middle: the stem, round the bowl, and out. 60 points a curve.
const line = [[STEM, TOP]];
const curve = (b, c, d) => {
  const a = line.at(-1);
  for (let i = 1; i <= 60; i++) {
    const t = i / 60, u = 1 - t;
    line.push([0, 1].map(k => u ** 3 * a[k] + 3 * u * u * t * b[k] + 3 * u * t * t * c[k] + t ** 3 * d[k]));
  }
};
const K = .552; // a quarter circle as a curve
curve([STEM, TOP + 80], [STEM, CY - 160], [STEM, CY - 10]);
curve([STEM, CY + R * .6], [CX + R * K, CY + R], [CX, CY + R]);
curve([CX - R * K, CY + R], [CX - R, CY + R * K], [CX - R, CY]);
curve([CX - R, CY - R * K], [CX - R * K, CY - R], [CX, CY - R]);
curve([CX + R * .7, CY - R], [STEM + 30, CY + 20], END);

const beside = (pts, by) => pts.map((p, i) => {
  const a = pts[Math.max(0, i - 1)], b = pts[Math.min(pts.length - 1, i + 1)], n = Math.hypot(b[0] - a[0], b[1] - a[1]);
  return [p[0] + (b[1] - a[1]) / n * by, p[1] - (b[0] - a[0]) / n * by];
});
const path = pts => 'M' + pts.map(p => p.map(v => v.toFixed(1)).join(' ')).join('L');
const round = (end, from) => { // half a circle over an end
  const t = Math.atan2(end[1] - from[1], end[0] - from[0]) - Math.PI / 2;
  return Array.from({ length: 25 }, (_, i) => [end[0] + Math.cos(t + Math.PI * i / 24) * HALF, end[1] + Math.sin(t + Math.PI * i / 24) * HALF]);
};
const past = (end, from) => { const n = Math.hypot(end[0] - from[0], end[1] - from[1]); return end.map((v, k) => v + (v - from[k]) / n * 160); };

let clips = 0;
function piece(pts, colors, { roundStart, roundEnd, onTop } = {}) {
  const n = pts.length, id = `c${clips++}`;
  const edge = [...beside(pts, HALF), ...(roundEnd ? round(pts[n - 1], pts[n - 2]) : []),
    ...beside(pts, -HALF).reverse(), ...(roundStart ? round(pts[0], pts[1]) : [])];
  const long = [...(roundStart ? [past(pts[0], pts[1])] : []), ...pts, ...(roundEnd ? [past(pts[n - 1], pts[n - 2])] : [])];
  // Each colour goes half a strand under the next, so no ground shows between two at small sizes.
  // A piece on top of the same ribbon has those colours under it already.
  const under = i => onTop || i === 6 ? 0 : .5;
  return `<clipPath id="${id}"><path d="${path(edge)}Z"/></clipPath><g clip-path="url(#${id})" fill="none" stroke-linejoin="round">`
    + colors.map((c, i) => `<path stroke="${c}" stroke-width="${STRAND * (1 + under(i)) + 1.2}" d="${path(beside(long, (i - 3 + under(i) / 2) * STRAND))}"/>`).join('') + '</g>';
}

const behind = line.findIndex((p, i) => i > 240 && p[0] > STEM - 6); // where the ribbon has gone under the stem
// Every second point: Apple's SVG renderer leaves a hairline across a stroke of more than 256.
const some = (pts, every) => pts.filter((_, i) => i % every === 0 || i === pts.length - 1);
const front = (colors, every = 2) => piece(some(line.slice(0, behind + 1), every), colors, { roundStart: true })
  + piece(some(line.slice(0, 184), every), colors, { roundStart: true, onTop: true }); // the stem again, over the end of the bowl
const back = (colors, every = 2) => piece(some(line.slice(behind - 4), every), colors, { roundEnd: true });

for (const [name, colors] of [['diri', RIBBON], ['diri-dev', DEV]]) {
  clips = 0;
  const save = (layer, body) => writeFileSync(new URL(`../assets/${name}.icon/Assets/${layer}.svg`, import.meta.url),
    `<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">${body}</svg>\n`);
  save('front', front(colors));
  save('back', back(colors));
}

// The website's icons have no Icon Composer behind them, so they bring their own tile.
// They have fewer points than the layers, for the download.
clips = 0;
const art = `<g opacity=".92">${back(RIBBON, 3)}</g>${front(RIBBON, 3)}`;
const tile = (file, corner, scale) => writeFileSync(file,
  '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024"><linearGradient id="tile" x2="0" y2="1"><stop stop-color="#29262e"/><stop offset="1" stop-color="#08080a"/></linearGradient>'
  + `<rect width="1024" height="1024" rx="${corner}" fill="url(#tile)"/><g transform="translate(512 512) scale(${scale}) translate(-522 -507)">${art}</g></svg>\n`);
tile(new URL('../../website/favicon.svg', import.meta.url), 230, 1.1); // larger than in the app icon, for 16px tabs
if (process.argv[2]) tile(process.argv[2], 0, 1); // square, for apple-touch-icon.png: iOS rounds it
