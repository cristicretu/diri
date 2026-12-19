// Draws assets/app/phone-frame.webp: an iPhone 17 Pro to scale (71.9 x 150.0 mm, 402 x 874 pt screen) around the real app capture.
//   PLAYWRIGHT=<a node_modules folder with playwright-core>/ node media/phone.mjs
import {createRequire} from 'node:module'; import {readFileSync,writeFileSync} from 'node:fs';
const pw=createRequire(process.env.PLAYWRIGHT||import.meta.url)('playwright-core'), app=new URL('../assets/app/',import.meta.url).pathname;
const shot='data:image/webp;base64,'+readFileSync(app+'phone-ask-light-852.webp').toString('base64');
const b=await pw.chromium.launch({headless:true,executablePath:'/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'});
try{const p=await b.newPage();p.on('pageerror',e=>console.log('ERR',e.message));
const out=await p.evaluate(async shot=>{
  const S=852/402, PAD=8, BW=434, BH=906, IN=16, c=document.createElement('canvas'); c.width=Math.round((BW+2*PAD)*S); c.height=Math.round((BH+2*PAD)*S); const g=c.getContext('2d'); g.scale(S,S); g.translate(PAD,PAD);
  // Apple's continuous corner: three curves a side rather than an arc.
  const body=(q,r)=>{ const w=BW-2*q,h=BH-2*q,P=new Path2D(),R=r; const C=[[w,0,1,0,0,1],[w,h,0,1,-1,0],[0,h,-1,0,0,-1],[0,0,0,-1,1,0]]; P.moveTo(q+R*1.528665,q); for(const[cx,cy,ax,ay,bx,by]of C){ const f=(a,b)=>[q+cx-ax*a*R+bx*b*R,q+cy-ay*a*R+by*b*R]; P.lineTo(...f(1.528665,0)); P.bezierCurveTo(...f(1.08849296,0),...f(.86840694,0),...f(.63149379,.07491139)); P.bezierCurveTo(...f(.37282383,.16905956),...f(.16905956,.37282383),...f(.07491139,.63149379)); P.bezierCurveTo(...f(0,.86840694),...f(0,1.08849296),...f(0,1.528665)); } P.closePath(); return P; };
  const shade=(rgb,k)=>`rgb(${rgb.map(v=>Math.round(Math.max(0,Math.min(255,k<1?v*k:v+(255-v)*(k-1)))))})`, METAL=[226,112,48];
  // Buttons: action, volume up and down on the left; side button on the right.
  for(const[y,h,side]of[[187,34,0],[247,64,0],[325,64,0],[270,104,1]]){ const x=side?BW-3:-2.6,l=g.createLinearGradient(x,0,x+5.6,0),a=[.42,.95,1.3,.9]; (side?a.reverse():a).forEach((k,i)=>l.addColorStop(i/3,shade(METAL,k))); g.fillStyle=l; g.beginPath(); g.roundRect(x,y,5.6,h,1.8); g.fill(); g.fillStyle='rgb(40 15 5 / .45)'; g.fillRect(x,y,5.6,.7); g.fillRect(x,y+h-.7,5.6,.7); }
  // The rim, drawn from the outside in: dark where it turns away, one bright band, dark where it meets the glass.
  const prof=t=>t<.18?.4+t/.18*.5:t<.42?.9+(t-.18)/.24*.5:t<.6?1.4-(t-.42)/.18*.4:t<.86?1-(t-.6)/.26*.22:.78-(t-.86)/.14*.5;
  for(let q=0;q<5.2;q+=.2){ const k=prof(q/5.2),l=g.createLinearGradient(0,0,BW,BH); [[0,1.12],[.16,.94],[.4,1.06],[.62,.88],[.84,1.04],[1,.84]].forEach(([s,m])=>l.addColorStop(s,shade(METAL,k*m))); g.fillStyle=l; g.fill(body(q,78-q)); }
  g.save(); { const ring=new Path2D(body(0,78)); ring.addPath(body(5.2,72.8)); g.clip(ring,'evenodd'); g.fillStyle='rgb(120 52 20 / .55)'; for(const y of[92,BH-96]) { g.fillRect(0,y,6,3); g.fillRect(BW-6,y,6,3); } } g.restore();
  // Glass, then the screen.
  g.fillStyle='#1b1b1d'; g.fill(body(5.2,72.8)); g.fillStyle='#020203'; g.fill(body(5.9,72.1));
  const i=new Image(); i.src=shot; await i.decode(); g.save(); g.clip(body(IN,62)); g.imageSmoothingQuality='high'; g.drawImage(i,IN,IN,402,874); g.restore();
  // The lens in the island, only just visible.
  const ix=IN+247,iy=IN+32.3,l=g.createRadialGradient(ix-1.2,iy-1.4,.3,ix,iy,5.4); l.addColorStop(0,'#34406a'); l.addColorStop(.35,'#141a33'); l.addColorStop(.8,'#090b14'); l.addColorStop(1,'#000'); g.fillStyle=l; g.beginPath(); g.arc(ix,iy,5.4,0,7); g.fill();
  return c.toDataURL('image/webp',.95); },shot);
writeFileSync(app+'phone-frame.webp',Buffer.from(out.split(',')[1],'base64'));}finally{await b.close()}
