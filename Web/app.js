/* Sonoris — Remote-First Apple Music PWA */
(() => {
'use strict';

const $ = s => document.querySelector(s);
const $$ = s => [...document.querySelectorAll(s)];
const on = (el, ev, sel, fn) => el?.addEventListener(ev, e => {
  const t = e.target.closest(sel); if (t && el.contains(t)) fn(e, t);
});
const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const fmtT = s => { s = Math.max(0, Math.round(s || 0)); return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, '0')}`; };
const fmtDur = secs => { const m = Math.max(0, Math.round((secs || 0) / 60)); return m < 60 ? `${m} min` : (m % 60 ? `${Math.floor(m / 60)}h ${m % 60}m` : `${Math.floor(m / 60)}h`); };
const plural = (n, w) => `${n} ${w}${n === 1 ? '' : 's'}`;
const cleanPl = n => (n || '').replace(/[\u200B-\u200D\uFEFF]/g, '').trim() || 'Playlist';
const svgIcon = (id, sz = 20) => `<svg width="${sz}" height="${sz}"><use href="#${id}"/></svg>`;

const qp = new URLSearchParams(location.search);
let KEY = qp.get('key') || localStorage.getItem('sonoris_key') || '';
if (qp.get('key')) localStorage.setItem('sonoris_key', KEY);
let DEVICE_ID = localStorage.getItem('sonoris_dev_id') || '';
if (!DEVICE_ID) {
  DEVICE_ID = crypto.randomUUID ? crypto.randomUUID() : 'd-' + Math.random().toString(36).slice(2) + Date.now().toString(36);
  localStorage.setItem('sonoris_dev_id', DEVICE_ID);
}
const IS_PWA = () => matchMedia('(display-mode: standalone)').matches || navigator.standalone === true;
const authHeaders = () => ({ 'X-Sonoris-Key': KEY, 'X-Device-Id': DEVICE_ID, 'X-Device-PWA': IS_PWA() ? '1' : '0' });
const qs = p => p + (p.includes('?') ? '&' : '?') + 'key=' + encodeURIComponent(KEY);
const artURL = (pl, id, w = 160) => `/art?pl=${encodeURIComponent(pl)}&id=${encodeURIComponent(id)}&w=${w}&key=${encodeURIComponent(KEY)}`;
const api = async (path, opts = {}) => {
  const r = await fetch(qs(path), { ...opts, headers: { ...authHeaders(), ...(opts.headers || {}) } });
  if (r.status === 401) { showAuth('Session expired. Enter your PIN or access key.'); throw new Error('401'); }
  if (!r.ok) throw new Error('http ' + r.status);
  return r.json();
};

const IC = {
  note: svgIcon('i-note'), chev: svgIcon('i-chev', 17), check: svgIcon('i-check', 17),
  dots: svgIcon('i-dots', 18), eqbars: '<span class="eqbars"><i></i><i></i><i></i></span>',
  grip: '<svg viewBox="0 0 24 24" width="18" height="18"><path d="M5 7.5h14M5 12h14M5 16.5h14" stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/></svg>',
  cloud: '<svg class="cloudic" viewBox="0 0 24 24" width="16" height="16"><path d="M6.7 18.5a4.2 4.2 0 01-.5-8.4 5.6 5.6 0 0111-1 3.8 3.8 0 01-.9 9.4z" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linejoin="round"/></svg>',
  heart: f => `<svg viewBox="0 0 24 24" width="18" height="18"><use href="#i-heart" fill="${f ? 'currentColor' : 'none'}"/></svg>`,
  speaker: m => m
    ? '<svg viewBox="0 0 24 24" width="18" height="18"><path d="M4 9v6h4l5 4V5L8 9z" fill="currentColor"/><path d="M16.5 9.5l5 5m0-5-5 5" stroke="currentColor" stroke-width="1.7" stroke-linecap="round"/></svg>'
    : '<svg viewBox="0 0 24 24" width="18" height="18"><path d="M4 9v6h4l5 4V5L8 9z" fill="currentColor"/></svg>',
};
const THUMB = `<span class="thumb">${IC.note}</span>`;
const MOREBTN = `<button type="button" class="more" aria-label="More">${IC.dots}</button>`;
const CATS = [
  { id: 'playlists', label: 'Playlists', ic: 'i-queue' },
  { id: 'artists', label: 'Artists', ic: 'i-person' },
  { id: 'albums', label: 'Albums', ic: 'i-lib' },
  { id: 'songs', label: 'Songs', ic: 'i-note' },
];

let toastT = null;
function toast(msg, ms = 2200, onUndo = null) {
  const t = $('#toast');
  t.innerHTML = `<span>${esc(msg)}</span>${onUndo ? '<button type="button" class="toast-undo">Undo</button>' : ''}`;
  if (onUndo) t.querySelector('.toast-undo').onclick = () => { clearTimeout(toastT); t.style.opacity = 0; setTimeout(() => { t.hidden = true; }, 180); onUndo(); };
  t.hidden = false; t.style.opacity = 1;
  clearTimeout(toastT);
  toastT = setTimeout(() => { t.style.opacity = 0; setTimeout(() => { t.hidden = true; }, 260); }, ms);
}

/* ============ Shared Single-Context WebGL Liquid Glass Engine (uikit.even.how port) ============ */
const LiquidGL = (() => {
  const VS = 'attribute vec2 a;varying vec2 uv;void main(){uv=a*.5+.5;gl_Position=vec4(a,0.,1.);}';
  // Exact Apple / uikit.even.how WGSL optical helpers ported to GLSL ES 1.00
  const COMMON = `precision highp float;varying vec2 uv;
    float rr(vec2 p,vec2 b,float r){vec2 q=abs(p)-b+r;return min(max(q.x,q.y),0.)+length(max(q,0.))-r;}
    vec2 nrm(vec2 l,vec2 hs,float r){float e=.5;return normalize(vec2(rr(l+vec2(e,0.),hs,r)-rr(l-vec2(e,0.),hs,r),rr(l+vec2(0.,e),hs,r)-rr(l-vec2(0.,e),hs,r))+1e-5);}
    float glassProf(float x,float amt,float invH){float s=clamp(invH*x,0.,1.);return amt*(1.-sqrt(max(0.,(2.-s)*s)));}
    float kfLobe(float ins,vec2 g,float h,float sp,float amt,vec2 dir){
      float t=clamp(ins/max(h,1e-3),0.,1.);float band=(1.-t)*(1.-smoothstep(h-.9,h+.9,ins));
      float invS=1./max(1.-sp,1e-4);float c=dot(dir,g);
      float l1=clamp((c-sp)*invS,0.,1.)*band;float l2=clamp((-c-sp)*invS,0.,1.)*band;
      return l1/max(amt*(1.-l1)+1.,1e-4)+l2/max(amt*(1.-l2)+1.,1e-4);}
    vec3 colorBias(vec3 rgb,float k){return clamp((k*(-2.*rgb+3.)+1.)*rgb,0.,1.);}
    vec3 lumaBoost(vec3 c,float comp){float y=dot(vec3(.2126,.7152,.0722),c);float s=clamp(1.-y*comp,0.,1.);return mix(vec3(s*y),s*c,(1.-s)*.3+1.);}
    float ringSh(vec2 l,vec2 hs,float r,vec2 off,float sw,float rad){float d0=rr(l-off,hs,r);return smoothstep(-sw-rad,-sw,d0)*(1.-smoothstep(-rad,rad,d0));}
    vec4 overC(vec4 top,vec4 bot){float a=top.a+bot.a*(1.-top.a);vec3 rgb=(top.rgb*top.a+bot.rgb*bot.a*(1.-top.a))/max(a,1e-5);return vec4(rgb,a);}
    vec4 abTex(sampler2D tx,vec2 c,vec2 off){
      if(dot(off,off)<1e-8){vec4 t=texture2D(tx,clamp(c,0.,1.));return vec4(t.rgb/max(t.a,1e-5),t.a);}
      vec4 sum=vec4(0.);
      for(int i=0;i<3;i++){float w=1.-float(i)*.33333334;vec4 t=texture2D(tx,clamp(c+w*off,0.,1.));vec2 rg=t.rg/max(t.a,1e-5);sum.r+=w*rg.x;sum.g+=(1.-w)*rg.y;sum.a+=t.a;}
      for(int i=0;i<4;i++){float t0=float(i)*.33333334;vec4 t=texture2D(tx,clamp(c-t0*off,0.,1.));vec2 gb=t.gb/max(t.a,1e-5);sum.g+=(1.-t0)*gb.x;sum.b+=t0*gb.y;sum.a+=t.a;}
      float a=sum.a*.14285715;vec3 rgb=clamp(sum.rgb*vec3(.5,.33333334,.5),0.,1.);return vec4(rgb,a);}`;

  const FS = {
    slider: COMMON + `uniform vec2 size;uniform float pos,zero,press,dark,ticks,vel,pad;uniform vec3 accent;
      vec4 sc(vec2 q,float trv){float rd=length(vec2(max(abs(q.x)-trv*.5,0.),q.y));float tr=1.-smoothstep(1.9,2.9,rd);
        float px=(pos-.5)*trv,zx=(zero-.5)*trv;
        float fm;
        if(zero<.01){float capD=length(vec2(max(q.x-px,0.),q.y));fm=1.-smoothstep(2.0,3.0,capD);}
        else{float lo=min(px,zx),hi=max(px,zx);float segD=length(vec2(max(lo-q.x,max(q.x-hi,0.)),q.y));fm=(1.-smoothstep(2.0,3.0,segD))*smoothstep(lo-1.,lo,q.x)*(1.-smoothstep(hi,hi+1.,q.x));}
        vec3 rail=mix(vec3(.65,.65,.70),vec3(.30,.31,.35),dark);
        vec3 rc=mix(rail,accent,fm);float ra=tr*mix(mix(.64,.60,dark),.98,fm);
        if(ticks>1.5){float sp=trv/max(1.,ticks-1.);float idx=clamp(floor((q.x+trv*.5)/sp+.5),0.,ticks-1.);float td=length(q-vec2(-trv*.5+idx*sp,0.));float ta=(1.-smoothstep(.9,1.7,td))*mix(.28,.34,dark)*(1.-fm*.45);rc=mix(rc,mix(vec3(.18),vec3(.92),dark),ta*(1.-ra*.4));ra=max(ra,ta);}
        if(zero>.25){float nd=rr(q-vec2(zx,0.),vec2(.85,5.5),.85);float na=(1.-smoothstep(-.3,.7,nd))*mix(.30,.32,dark);if(na>0.){rc=mix(mix(vec3(.22),vec3(.90),dark),rc,ra);ra=max(ra,na);}}
        return vec4(rc,ra);}
      vec4 abSc(vec2 c,vec2 off,float trv){
        if(dot(off,off)<1e-6)return sc(c,trv);
        vec4 sum=vec4(0.);
        for(int i=0;i<3;i++){float w=1.-float(i)*.33333334;vec4 t=sc(c+w*off,trv);sum.r+=w*t.r*t.a;sum.g+=(1.-w)*t.g*t.a;sum.a+=t.a;}
        for(int i=0;i<4;i++){float t0=float(i)*.33333334;vec4 t=sc(c-t0*off,trv);sum.g+=(1.-t0)*t.g*t.a;sum.b+=t0*t.b*t.a;sum.a+=t.a;}
        float a=sum.a*.14285715;vec3 rgb=clamp(sum.rgb*vec3(.5,.33333334,.5)/max(a,1e-4),0.,1.);return vec4(rgb,a);}
      void main(){vec2 p=(uv-.5)*size;float trv=max(10.,size.x-pad*2.);float px=(pos-.5)*trv;
        vec2 hs=mix(vec2(10.5,6.5),vec2(21.5,13.5),press);float st=min(abs(vel)*3.2,4.4)*press;hs+=vec2(st,-st*.25);float rad=min(hs.x,hs.y);
        vec2 l=p-vec2(px,0.);float d=rr(l,hs,rad);vec4 b=sc(p,trv);
        float sh=exp(-max(rr(l-vec2(0.,-1.8),hs,rad),0.)*.30)*(1.-smoothstep(0.,1.,-d))*(1.-smoothstep(10.,18.,d));
        b=overC(b,vec4(0.,0.,0.,sh*mix(mix(.09,.20,press),mix(.24,.38,press),dark)));
        if(d<1.2){float ins=max(-d,0.);vec2 n=nrm(l,hs,rad);
          vec2 ln=l/max(hs,vec2(1.));float r2=clamp(dot(ln,ln),0.,1.2);
          float dirSign=zero<.01?1.:(pos>=zero?1.:-1.);
          // Optical convex dome + fluid meniscus bends the colored fill boundary inside the glass pill
          vec2 barrel=l*(.12+.20*r2)*press;
          vec2 menis=vec2((ln.y*ln.y-.38)*(4.8*dirSign-vel*2.6),0.)*press;
          float inR=glassProf(ins,6.6,1./10.5);float outR=glassProf(ins,-3.6,1./4.5);
          vec2 off=n*glassProf(ins,4.8,1./9.5)*press;
          vec4 ri=abSc(p-n*inR*press-barrel-menis,off,trv);
          vec4 ro=sc(p-n*outR*press-menis*.45,trv);
          float rimBlend=smoothstep(3.4,0.,ins)*press;
          vec4 ref=mix(ri,ro,rimBlend*.42);
          ref.rgb=lumaBoost(ref.rgb,.28*press);
          float bleed=smoothstep(5.8,0.,ins)*press*.22;
          ref.rgb=mix(ref.rgb,lumaBoost(accent,.25),bleed*(.35+ref.a*.65));
          vec3 gt=mix(vec3(.99,.995,1.),vec3(.88,.93,1.),dark);
          vec3 glass=mix(gt,ref.rgb,ref.a);
          float rs=ringSh(l,hs,rad,vec2(0.,-1.1),1.2,1.6)*press;
          glass=mix(glass,vec3(0.),rs*mix(.14,.26,dark));
          float kf=kfLobe(ins,n,4.4,.18,.64,normalize(vec2(-.7,.7)))*press;
          float rim=1.-smoothstep(.2,1.4,ins);
          glass=colorBias(glass,kf*.44)+vec3(rim*mix(mix(-.06,.04,dark),.18,press));
          vec3 col=mix(vec3(1.),glass,press*.96);
          float ga=mix(.99,clamp(mix(.14,.84,ref.a)+rim*.38+kf*.28+rs*.14,0.,1.),press);
          float cv=1.-smoothstep(-.7,.7,d);
          b=overC(vec4(col,cv*ga),b);}
        gl_FragColor=vec4(clamp(b.rgb,0.,1.)*clamp(b.a,0.,1.),clamp(b.a,0.,1.));}`,

    switch: COMMON + `uniform vec2 size;uniform float val,press,dark,vel;uniform vec3 accent;
      vec4 sc(vec2 q){vec2 tb=vec2(30.,14.);float td=rr(q,tb,14.);float tm=1.-smoothstep(-.6,.6,td);
        if(tm<=0.)return vec4(0.);
        vec3 offC=mix(vec3(.78,.78,.81),vec3(.30,.30,.34),dark);
        vec3 tc=mix(offC,accent,val);float ta=tm*mix(mix(.56,.74,dark),1.,val);
        float rim=tm*(1.-smoothstep(0.,1.2,abs(td)));tc=mix(tc,vec3(1.),rim*mix(.28,.16,dark));
        return vec4(tc,ta);}
      vec4 abSc(vec2 q,vec2 off){
        if(dot(off,off)<1e-6)return sc(q);
        vec4 sum=vec4(0.);
        for(int i=0;i<3;i++){float w=1.-float(i)*.33333334;vec4 t=sc(q+w*off);sum.r+=w*t.r*t.a;sum.g+=(1.-w)*t.g*t.a;sum.a+=t.a;}
        for(int i=0;i<4;i++){float t0=float(i)*.33333334;vec4 t=sc(q-t0*off);sum.g+=(1.-t0)*t.g*t.a;sum.b+=t0*t.b*t.a;sum.a+=t.a;}
        float a=sum.a*.14285715;vec3 rgb=clamp(sum.rgb*vec3(.5,.33333334,.5)/max(a,1e-4),0.,1.);return vec4(rgb,a);}
      void main(){vec2 p=(uv-.5)*size;float tx=mix(-10.,10.,val);vec2 l=p-vec2(tx,0.);
        vec2 hs=mix(vec2(18.,12.),vec2(22.,16.),press);float st=min(abs(vel)*3.,3.8)*press;hs+=vec2(st,-st*.24);float rad=min(hs.x,hs.y);
        float d=rr(l,hs,rad);vec4 b=sc(p);
        float sh=exp(-max(rr(l-vec2(0.,-1.4),hs,rad),0.)*.34)*(1.-smoothstep(0.,1.,-d));
        b=overC(b,vec4(0.,0.,0.,sh*mix(.12,.26,dark)));
        if(d<1.2){float ins=max(-d,0.);vec2 n=nrm(l,hs,rad);
          float inR=glassProf(ins,6.5,1./10.5);float outR=glassProf(ins,-3.5,1./4.5);
          vec2 off=n*glassProf(ins,4.6,1./9.5)*press;
          vec4 ri=abSc(p-n*inR*press-l*.055*press,off);
          vec4 ro=sc(p-n*outR*press);
          vec4 ref=mix(ri,ro,smoothstep(3.4,0.,ins)*press*.42);
          ref.rgb=lumaBoost(ref.rgb,.28*press);
          vec3 gt=mix(vec3(.99,.995,1.),vec3(.88,.93,1.),dark);
          vec3 glass=mix(gt,ref.rgb,ref.a);
          float rs=ringSh(l,hs,rad,vec2(0.,-1.1),1.2,1.6)*press;
          glass=mix(glass,vec3(0.),rs*mix(.14,.26,dark));
          float kf=kfLobe(ins,n,4.4,.18,.62,normalize(vec2(-.7,.7)))*press;
          float rim=1.-smoothstep(.2,1.5,ins);
          glass=colorBias(glass,kf*.46)+vec3(rim*mix(.04,.18,press));
          vec3 col=mix(vec3(1.),glass,press*.97);
          float ga=mix(.99,clamp(mix(.14,.86,ref.a)+rim*.38+kf*.30+rs*.14,0.,1.),press);
          float cv=1.-smoothstep(-.7,.7,d);
          b=overC(vec4(col,cv*ga),b);}
        gl_FragColor=vec4(clamp(b.rgb,0.,1.)*clamp(b.a,0.,1.),clamp(b.a,0.,1.));}`,

    seg: COMMON + `uniform sampler2D fg;uniform vec2 size,box;uniform float thumbX,thumbW,press,dark,vel;
      vec4 track(vec2 q){vec2 tb=box*.5;float td=rr(q,tb,tb.y);float tm=1.-smoothstep(-.6,.6,td);
        if(tm<=0.)return vec4(0.);
        vec3 tc=mix(vec3(.46,.46,.50),vec3(1.),dark);float ta=tm*mix(.12,.11,dark);
        float rim=tm*(1.-smoothstep(0.,1.2,-td));
        return overC(vec4(mix(vec3(.2),vec3(1.),dark),rim*mix(.14,.16,dark)),vec4(tc,ta));}
      void main(){vec2 p=(uv-.5)*size;vec2 tb=box*.5;float cx=-tb.x+thumbX+thumbW*.5;
        vec2 l=p-vec2(cx,0.);vec2 hs=vec2(thumbW*.5+press*2.5,tb.y-2.+press*4.);
        float st=min(abs(vel)*3.2,4.2)*press;hs+=vec2(st,-st*.20);float rad=min(hs.x,hs.y);
        float d=rr(l,hs,rad);
        vec4 trk=track(p);vec4 fgc=texture2D(fg,uv);fgc.rgb/=max(fgc.a,1e-5);
        float sh=exp(-max(rr(l-vec2(0.,-1.8),hs,rad),0.)*.30)*(1.-smoothstep(0.,1.,-d));
        vec4 under=overC(vec4(0.,0.,0.,sh*mix(mix(.12,.24,press),mix(.24,.40,press),dark)),trk);
        float cv=1.-smoothstep(-.7,.7,d);
        vec4 pill=vec4(vec3(1.),mix(.98,.20,dark)*cv);
        vec4 surf=overC(pill,under);
        vec4 fgOut=fgc;
        if(d<1.2&&press>.01){float ins=max(-d,0.);vec2 n=nrm(l,hs,rad);
          float inR=glassProf(ins,3.8,1./9.5);float outR=glassProf(ins,-2.2,1./4.2);
          vec2 off=(n*glassProf(ins,1.6,1./8.5)*press)/size;
          vec2 uvIn=uv-(n*inR*press+l*.045*press)/size;
          vec4 fgRef=abTex(fg,uvIn,off);
          vec4 trIn=track(p-n*inR*press-l*.045*press);
          vec4 trOut=track(p-n*outR*press);
          vec4 trRef=mix(trIn,trOut,smoothstep(3.2,0.,ins)*press*.45);
          vec3 gt=mix(vec3(.99,.995,1.),vec3(.88,.93,1.),dark);
          vec4 gSurf=vec4(mix(gt,trRef.rgb,trRef.a),mix(.12,.58,trRef.a));
          float rs=ringSh(l,hs,rad,vec2(0.,-1.2),1.3,1.7)*press;
          gSurf.rgb=mix(gSurf.rgb,vec3(0.),rs*mix(.12,.25,dark));
          float kf=kfLobe(ins,n,4.8,.16,.60,normalize(vec2(-.7,.7)))*press;
          float rim=1.-smoothstep(.2,1.5,ins);
          gSurf.rgb=colorBias(gSurf.rgb,kf*.44)+vec3(rim*.18);
          gSurf.a=clamp(gSurf.a+rim*.38+kf*.28+rs*.14,0.,1.);
          surf=mix(surf,overC(gSurf,under),cv*press);
          fgOut=mix(fgc,fgRef,cv);}
        vec4 b=overC(fgOut,surf);
        gl_FragColor=vec4(clamp(b.rgb,0.,1.)*clamp(b.a,0.,1.),clamp(b.a,0.,1.));}`,

    tabbar: COMMON + `uniform sampler2D fg;uniform vec2 size,box;uniform float thumbX,thumbW,press,dark,vel;uniform vec3 art;
      vec4 outerRim(vec2 q){vec2 tb=box*.5;float td=rr(q,tb,tb.y);float tm=1.-smoothstep(-.6,.6,td);
        float ins=max(-td,0.);vec2 n=nrm(q,tb,tb.y);
        float kf=kfLobe(ins,n,4.2,.18,.65,normalize(vec2(-.7,.7)));
        float edge=1.-smoothstep(.1,1.15,ins);
        float ca=smoothstep(.15,.85,-n.y)*(1.-smoothstep(1.2,5.,ins));
        float outE=1.-smoothstep(0.,.9,abs(td));
        vec3 col=mix(vec3(1.),lumaBoost(art,.2),.16*ca);
        float a=tm*clamp(edge*mix(.24,.14,dark)+kf*mix(.68,.36,dark)+ca*mix(.18,.10,dark),0.,1.);
        float ea=outE*mix(.12,.15,dark);
        return overC(vec4(col,a),vec4(mix(vec3(0.),vec3(1.),dark),ea));}
      void main(){vec2 p=(uv-.5)*size;vec2 tb=box*.5;float od=rr(p,tb,tb.y);
        float osh=exp(-max(rr(p-vec2(0.,-6.),tb,tb.y),0.)*.14)*(1.-smoothstep(0.,1.5,-od));
        vec4 bar=overC(outerRim(p),vec4(0.,0.,0.,osh*mix(.11,.48,dark)));
        float cx=-tb.x+thumbX+thumbW*.5;vec2 l=p-vec2(cx,0.);
        vec2 hs=vec2(thumbW*.5+press*3.5,tb.y-4.+press*7.5);
        float st=min(abs(vel)*4.2,5.5)*press;hs+=vec2(st,-st*.18);float rad=min(hs.x,hs.y);
        float d=rr(l,hs,rad);
        vec4 fgc=texture2D(fg,uv);fgc.rgb/=max(fgc.a,1e-5);
        float sh=exp(-max(rr(l-vec2(0.,-2.5),hs,rad),0.)*.25)*(1.-smoothstep(0.,1.,-d));
        vec4 under=overC(vec4(0.,0.,0.,sh*mix(mix(.09,.24,press),mix(.22,.42,press),dark)),bar);
        float pillCv=1.-smoothstep(-.7,.7,d);
        vec4 restPill=vec4(vec3(1.),pillCv*mix(.92,.17,dark));
        vec4 surf=overC(restPill,under);
        vec4 fgOut=fgc;
        if(d<1.2&&press>.01){float ins=max(-d,0.);vec2 n=nrm(l,hs,rad);
          float rimSmooth=smoothstep(0.,3.6,ins);
          float inR=glassProf(ins,mix(2.2,3.4,dark),1./11.5)*rimSmooth;float outR=glassProf(ins,-1.8,1./4.8);
          vec2 off=(n*glassProf(ins,1.1,1./9.5)*press*rimSmooth)/size;
          vec2 uvIn=uv-(n*inR*press+l*.032*press*rimSmooth)/size;
          vec4 fgRef=abTex(fg,uvIn,off);
          vec4 oIn=outerRim(p-n*inR*press-l*.032*press);
          vec4 oOut=outerRim(p-n*outR*press);
          vec4 oRef=mix(oIn,oOut,smoothstep(3.8,0.,ins)*press*.45);
          vec3 gt=mix(vec3(.98,.99,1.),vec3(.88,.93,1.),dark);
          float bleed=smoothstep(7.,0.,ins)*press*.22;
          vec3 baseG=mix(gt,lumaBoost(art,.22),bleed);
          vec4 gSurf=overC(oRef,vec4(baseG,mix(.12,.38,oRef.a)));
          float rs=ringSh(l,hs,rad,vec2(0.,-1.4),1.4,1.9)*press;
          gSurf.rgb=mix(gSurf.rgb,vec3(0.),rs*mix(.14,.28,dark));
          float kf=kfLobe(ins,n,5.2,.15,.58,normalize(vec2(-.7,.7)))*press;
          float rim=1.-smoothstep(.2,1.6,ins);
          gSurf.rgb=colorBias(gSurf.rgb,kf*.48)+vec3(rim*.20);
          gSurf.a=clamp(gSurf.a+rim*.42+kf*.32+rs*.16,0.,1.);
          surf=mix(surf,overC(gSurf,under),pillCv*press);
          fgOut=mix(fgc,fgRef,pillCv);}
        vec4 b=overC(fgOut,surf);
        gl_FragColor=vec4(clamp(b.rgb,0.,1.)*clamp(b.a,0.,1.),clamp(b.a,0.,1.));}`,

    orb: COMMON + `uniform sampler2D fg;uniform vec2 size;uniform float radius,press,dark;uniform vec3 art;
      void main(){vec2 p=(uv-.5)*size;float r=radius*mix(1.,.93,press);float d=length(p)-r;
        float shFade=1.-smoothstep(8.,15.,d);
        float sh=exp(-max(length(p-vec2(0.,-3.0))-r,0.)*.28)*(1.-smoothstep(0.,1.,-d))*shFade;
        vec4 b=vec4(0.,0.,0.,sh*mix(mix(.11,.18,press),mix(.15,.22,press),dark));
        if(d<1.2){float ins=max(-d,0.);vec2 n=normalize(p+1e-5);
          float inR=glassProf(ins,6.5,1./11.)*(.25+press*.75);
          vec2 off=(n*glassProf(ins,2.4,1./9.5)*(.20+press*.80))/size;
          vec4 fgRef=abTex(fg,uv-(n*inR+p*.045*press)/size,off);
          vec3 gt=mix(vec3(.97,.98,1.),vec3(.20,.21,.25),dark);
          float bleed=smoothstep(9.,0.,ins)*mix(.16,.28,press);
          vec3 baseG=mix(gt,lumaBoost(art,.24),bleed);
          float rs=ringSh(p,vec2(r),r,vec2(0.,-1.3),1.3,1.8)*(.45+press*.55);
          baseG=mix(baseG,vec3(0.),rs*mix(.09,.24,dark));
          float kf=kfLobe(ins,n,5.6,.16,.58,normalize(vec2(-.7,.7)));
          float rim=1.-smoothstep(.2,1.5,ins);
          float outEdge=1.-smoothstep(0.,1.0,abs(d));
          baseG=colorBias(baseG,kf*mix(.40,.54,press))+vec3(rim*mix(.24,.34,press));
          float ga=clamp(mix(.36,.42,dark)+rim*.36+kf*.32+rs*.10+outEdge*mix(.14,.18,dark),0.,1.);
          vec4 glass=overC(fgRef,vec4(baseG,ga));
          float cv=1.-smoothstep(-.7,.7,d);
          b=overC(vec4(glass.rgb,cv*glass.a),b);}
        gl_FragColor=vec4(clamp(b.rgb,0.,1.)*clamp(b.a,0.,1.),clamp(b.a,0.,1.));}`,
  };
  let glCanvas = null, gl = null, glVS = null, glLost = false, glArmed = false, lastTickT = 0;
  const progs = {}, widgets = new Set(), dirty = new Set();
  let raf = 0;
  // Defer WebGL context creation past first paint so cold FCP is instant (< 120 ms),
  // then pre-warm GPU pipelines with a tiny 2x2 draw (1 shader per idle slice) so first tab switches never stall.
  const warmQueue = ['slider', 'orb', 'switch', 'seg'];
  let warmIdx = 0;
  let warmTex = null, warmDst = null;
  function warmPipeline(name) {
    const prog = getProgram(name);
    if (!gl || !prog || glLost || gl.isContextLost()) return;
    const { p, u, a } = prog;
    gl.viewport(0, 0, 2, 2);
    gl.scissor(0, 0, 2, 2);
    gl.useProgram(p);
    gl.enableVertexAttribArray(a);
    gl.vertexAttribPointer(a, 2, gl.FLOAT, false, 0, 0);
    if (u.fg != null) {
      if (!warmTex) {
        warmTex = makeTex();
        if (warmTex) gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, 1, 1, 0, gl.RGBA, gl.UNSIGNED_BYTE, new Uint8Array([0, 0, 0, 0]));
      }
      if (warmTex) { gl.activeTexture(gl.TEXTURE0); gl.bindTexture(gl.TEXTURE_2D, warmTex); gl.uniform1i(u.fg, 0); }
    }
    if (u.size != null) gl.uniform2f(u.size, 2, 2);
    if (u.box != null) gl.uniform2f(u.box, 2, 2);
    gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
    if (!warmDst) { warmDst = document.createElement('canvas'); warmDst.width = warmDst.height = 2; }
    warmDst.getContext('2d')?.drawImage(glCanvas, 0, glCanvas.height - 2, 2, 2, 0, 0, 2, 2);
  }
  const warmNext = () => {
    if (glLost || warmIdx >= warmQueue.length) return;
    const k = warmQueue[warmIdx++];
    if (!progs[k]) warmPipeline(k);
    if (warmIdx < warmQueue.length) {
      if (window.requestIdleCallback) requestIdleCallback(() => setTimeout(warmNext, 16), { timeout: 120 });
      else setTimeout(warmNext, 40);
    }
  };
  const armGL = () => {
    if (glArmed) return; glArmed = true;
    for (const w of widgets) { if (sizeCanvas(w)) { w.onResize?.(); kick(w); } else if (isVis(w)) kick(w); }
    setTimeout(warmNext, 80);
  };
  const scheduleArm = () => requestAnimationFrame(() => requestAnimationFrame(armGL));
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', scheduleArm, { once: true });
  else scheduleArm();

  // Second-order damped spring solver (SwiftUI interactive spring feel)
  function stepSpring(st, target, stiffness = 420, damping = 28, dt = 1 / 60) {
    const a = (target - st.v) * stiffness - st.vel * damping;
    st.vel += a * dt;
    st.v += st.vel * dt;
    if (Math.abs(target - st.v) < 0.0005 && Math.abs(st.vel) < 0.0025) {
      st.v = target; st.vel = 0; return false;
    }
    return true;
  }

  function initGLState() {
    if (!gl || gl.isContextLost()) return false;
    gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, true);
    gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, true);
    const v = gl.createShader(gl.VERTEX_SHADER); gl.shaderSource(v, VS); gl.compileShader(v);
    if (!gl.getShaderParameter(v, gl.COMPILE_STATUS)) return false;
    glVS = v;
    const buf = gl.createBuffer(); gl.bindBuffer(gl.ARRAY_BUFFER, buf);
    gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1,-1,1,-1,-1,1,1,1]), gl.STATIC_DRAW);
    gl.enable(gl.SCISSOR_TEST);
    return true;
  }

  // Lazy per-shader compilation: never blocks boot compiling shaders for hidden tabs
  function getProgram(name) {
    if (progs[name]) return progs[name];
    if (!ensureGL() || !glVS || !FS[name]) return null;
    const f = gl.createShader(gl.FRAGMENT_SHADER); gl.shaderSource(f, FS[name]); gl.compileShader(f);
    if (!gl.getShaderParameter(f, gl.COMPILE_STATUS)) { console.error(`LiquidGL ${name} shader error:`, gl.getShaderInfoLog(f)); return null; }
    const p = gl.createProgram(); gl.attachShader(p, glVS); gl.attachShader(p, f); gl.linkProgram(p);
    if (!gl.getProgramParameter(p, gl.LINK_STATUS)) { console.error(`LiquidGL ${name} link error:`, gl.getProgramInfoLog(p)); return null; }
    const u = {};
    const n = gl.getProgramParameter(p, gl.ACTIVE_UNIFORMS);
    for (let i = 0; i < n; i++) { const info = gl.getActiveUniform(p, i); u[info.name] = gl.getUniformLocation(p, info.name); }
    return (progs[name] = { p, u, a: gl.getAttribLocation(p, 'a') });
  }

  function ensureGL() {
    if (gl && !glLost && !gl.isContextLost()) return gl;
    if (glCanvas) return null;
    glCanvas = document.createElement('canvas');
    glCanvas.width = 512; glCanvas.height = 256;
    glCanvas.addEventListener('webglcontextlost', e => {
      e.preventDefault(); glLost = true;
      for (const k of Object.keys(progs)) delete progs[k];
      for (const w of widgets) delete w.el.dataset.gl;
    });
    glCanvas.addEventListener('webglcontextrestored', () => {
      glLost = false;
      if (initGLState()) {
        for (const w of widgets) {
          if (w.onContextRestored) w.onContextRestored();
          if (w.el.isConnected) { if (w.markDirty) w.markDirty(); kick(w); }
        }
      }
    });
    gl = glCanvas.getContext('webgl', { alpha: true, premultipliedAlpha: true, antialias: false, preserveDrawingBuffer: true, powerPreference: 'low-power' });
    if (!gl || !initGLState()) { gl = null; return null; }
    return gl;
  }

  function makeTex() {
    if (!ensureGL()) return null;
    const t = gl.createTexture(); gl.bindTexture(gl.TEXTURE_2D, t);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
    return t;
  }
  function uploadTex(tex, srcCanvas) {
    if (!gl || !tex || !srcCanvas || srcCanvas.width < 2 || srcCanvas.height < 2) return;
    gl.bindTexture(gl.TEXTURE_2D, tex);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, srcCanvas);
  }

  function render(target, progName, uniforms, fgTex = null) {
    const prog = getProgram(progName);
    if (!gl || !prog) return false;
    const pw = target.width, ph = target.height;
    if (pw < 2 || ph < 2) return false;
    if (glCanvas.width < pw || glCanvas.height < ph) {
      glCanvas.width = Math.min(1800, Math.max(glCanvas.width, pw));
      glCanvas.height = Math.min(900, Math.max(glCanvas.height, ph));
    }
    const cw = Math.min(pw, glCanvas.width), ch = Math.min(ph, glCanvas.height);
    gl.viewport(0, 0, cw, ch);
    gl.scissor(0, 0, cw, ch);
    gl.clearColor(0, 0, 0, 0);
    gl.clear(gl.COLOR_BUFFER_BIT);
    const { p, u, a } = prog;
    gl.useProgram(p);
    gl.enableVertexAttribArray(a);
    gl.vertexAttribPointer(a, 2, gl.FLOAT, false, 0, 0);
    if (fgTex && u.fg) { gl.activeTexture(gl.TEXTURE0); gl.bindTexture(gl.TEXTURE_2D, fgTex); gl.uniform1i(u.fg, 0); }
    for (const [k, v] of Object.entries(uniforms)) {
      const loc = u[k] || u[k + '[0]'];
      if (loc == null) continue;
      if (v instanceof Float32Array) gl.uniform1fv(loc, v);
      else if (Array.isArray(v)) { if (v.length === 2) gl.uniform2f(loc, v[0], v[1]); else if (v.length === 3) gl.uniform3f(loc, v[0], v[1], v[2]); }
      else gl.uniform1f(loc, v);
    }
    gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
    const ctx = target.getContext('2d');
    if (ctx) { ctx.clearRect(0, 0, pw, ph); ctx.drawImage(glCanvas, 0, glCanvas.height - ch, cw, ch, 0, 0, pw, ph); return true; }
    return false;
  }

  // Cached visibility updated asynchronously by ResizeObserver + zero-layout hidden-ancestor cull
  const isVis = w => !!(w?.el?.isConnected && w._vis && !w.el.closest('[hidden]'));
  function prune() {
    for (const w of widgets) if (!w.el.isConnected) { w.ro?.disconnect(); w.tex && gl?.deleteTexture(w.tex); widgets.delete(w); dirty.delete(w); }
  }
  function tick(now) {
    raf = 0; prune();
    if (!glArmed || !gl || glLost || gl.isContextLost()) return;
    const dt = lastTickT ? Math.min(0.033, Math.max(0.004, (now - lastTickT) / 1000)) : 1 / 60;
    lastTickT = now;
    const list = [...dirty]; dirty.clear();
    const frameStart = performance.now();
    for (let i = 0; i < list.length; i++) {
      const w = list[i];
      if (!isVis(w)) continue;
      if (i > 0 && performance.now() - frameStart > 12) {
        for (let j = i; j < list.length; j++) if (isVis(list[j])) dirty.add(list[j]);
        break;
      }
      const more = w.draw(dt);
      if (!w.el.dataset.gl && w.width >= 2 && w.height >= 2 && w._sized && !glLost && gl) w.el.dataset.gl = 'true';
      if (more) dirty.add(w);
    }
    if (dirty.size) raf = requestAnimationFrame(tick);
    else lastTickT = 0;
  }
  function kick(w) { if (!glArmed || !w || glLost || !isVis(w)) return; if (!gl && !ensureGL()) return; dirty.add(w); if (!raf) raf = requestAnimationFrame(tick); }
  function applySize(w, rw, rh) {
    const dpr = Math.min(devicePixelRatio || 1, 2);
    w._vis = rw >= 2 && rh >= 2;
    if (!w._vis) return false;
    w.width = rw; w.height = rh; w.dpr = dpr;
    const pw = Math.max(2, Math.round(rw * dpr)), ph = Math.max(2, Math.round(rh * dpr));
    const changed = w.canvas.width !== pw || w.canvas.height !== ph || !w._sized;
    if (changed) { w.canvas.width = pw; w.canvas.height = ph; w._sized = true; }
    return changed;
  }
  function sizeCanvas(w) {
    if (!w?.el?.isConnected) return false;
    // Prefer untransformed layout box (offsetWidth/offsetHeight) so CSS transform: scale(1.10) never triggers WebGL buffer realloc!
    const ew = w.el.offsetWidth || w.el.getBoundingClientRect().width;
    const eh = w.el.offsetHeight || w.el.getBoundingClientRect().height;
    if (ew < 2 || eh < 2) { w._vis = false; return false; }
    w._vis = true;
    const rw = w.pad ? (ew + w.pad[0]) : w.canvas.getBoundingClientRect().width;
    const rh = w.fixedH ? w.fixedH : (w.pad ? (eh + w.pad[1]) : w.canvas.getBoundingClientRect().height);
    if (rw < 2 || rh < 2) return false;
    return applySize(w, rw, rh);
  }
  // Dedicated direct WebGL context for high-frequency widgets (e.g. tab bar) — eliminates 2D drawImage GPU readback
  function makeDirect(canvas, progName) {
    if (!FS[progName]) return null;
    const dgl = canvas.getContext('webgl', { alpha: true, premultipliedAlpha: true, antialias: false, powerPreference: 'low-power' });
    if (!dgl) return null;
    canvas.addEventListener('webglcontextlost', e => {
      e.preventDefault();
      if (canvas.parentElement) delete canvas.parentElement.dataset.gl;
    }, false);
    dgl.pixelStorei(dgl.UNPACK_FLIP_Y_WEBGL, true);
    dgl.pixelStorei(dgl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, true);
    const vs = dgl.createShader(dgl.VERTEX_SHADER); dgl.shaderSource(vs, VS); dgl.compileShader(vs);
    const fs = dgl.createShader(dgl.FRAGMENT_SHADER); dgl.shaderSource(fs, FS[progName]); dgl.compileShader(fs);
    if (!dgl.getShaderParameter(vs, dgl.COMPILE_STATUS) || !dgl.getShaderParameter(fs, dgl.COMPILE_STATUS)) return null;
    const p = dgl.createProgram(); dgl.attachShader(p, vs); dgl.attachShader(p, fs); dgl.linkProgram(p);
    if (!dgl.getProgramParameter(p, dgl.LINK_STATUS)) return null;
    const u = {};
    const n = dgl.getProgramParameter(p, dgl.ACTIVE_UNIFORMS);
    for (let i = 0; i < n; i++) { const info = dgl.getActiveUniform(p, i); u[info.name] = dgl.getUniformLocation(p, info.name); }
    const a = dgl.getAttribLocation(p, 'a');
    const buf = dgl.createBuffer(); dgl.bindBuffer(dgl.ARRAY_BUFFER, buf);
    dgl.bufferData(dgl.ARRAY_BUFFER, new Float32Array([-1,-1,1,-1,-1,1,1,1]), dgl.STATIC_DRAW);
    const tex = dgl.createTexture(); dgl.bindTexture(dgl.TEXTURE_2D, tex);
    dgl.texParameteri(dgl.TEXTURE_2D, dgl.TEXTURE_WRAP_S, dgl.CLAMP_TO_EDGE);
    dgl.texParameteri(dgl.TEXTURE_2D, dgl.TEXTURE_WRAP_T, dgl.CLAMP_TO_EDGE);
    dgl.texParameteri(dgl.TEXTURE_2D, dgl.TEXTURE_MIN_FILTER, dgl.LINEAR);
    dgl.texParameteri(dgl.TEXTURE_2D, dgl.TEXTURE_MAG_FILTER, dgl.LINEAR);
    return {
      gl: dgl, tex,
      upload(src) {
        if (dgl.isContextLost() || !src || src.width < 2 || src.height < 2) return;
        dgl.bindTexture(dgl.TEXTURE_2D, tex);
        dgl.texImage2D(dgl.TEXTURE_2D, 0, dgl.RGBA, dgl.RGBA, dgl.UNSIGNED_BYTE, src);
      },
      render(uniforms) {
        if (dgl.isContextLost()) return;
        const pw = canvas.width, ph = canvas.height;
        if (pw < 2 || ph < 2) return;
        dgl.viewport(0, 0, pw, ph);
        dgl.clearColor(0, 0, 0, 0);
        dgl.clear(dgl.COLOR_BUFFER_BIT);
        dgl.useProgram(p);
        dgl.bindBuffer(dgl.ARRAY_BUFFER, buf);
        dgl.enableVertexAttribArray(a);
        dgl.vertexAttribPointer(a, 2, dgl.FLOAT, false, 0, 0);
        if (u.fg != null) { dgl.activeTexture(dgl.TEXTURE0); dgl.bindTexture(dgl.TEXTURE_2D, tex); dgl.uniform1i(u.fg, 0); }
        for (const [k, v] of Object.entries(uniforms)) {
          const loc = u[k] || u[k + '[0]'];
          if (loc == null) continue;
          if (v instanceof Float32Array) dgl.uniform1fv(loc, v);
          else if (Array.isArray(v)) { if (v.length === 2) dgl.uniform2f(loc, v[0], v[1]); else if (v.length === 3) dgl.uniform3f(loc, v[0], v[1], v[2]); }
          else dgl.uniform1f(loc, v);
        }
        dgl.drawArrays(dgl.TRIANGLE_STRIP, 0, 4);
      }
    };
  }
  function register(w) {
    if (!FS[w.prog]) return null;
    w._vis = false;
    w.ro = new ResizeObserver(entries => {
      for (const en of entries) {
        if (en.target !== w.el) continue;
        const cr = en.contentRect;
        if (cr.width < 2 || cr.height < 2) { w._vis = false; return; }
        w._vis = true;
        if (glArmed) {
          const ch = sizeCanvas(w);
          if (ch || !w._sized) { w.onResize?.(); if (w.markDirty) w.markDirty(); }
          kick(w);
        }
      }
    });
    w.ro.observe(w.el);
    widgets.add(w);
    if (glArmed) requestAnimationFrame(() => { if (sizeCanvas(w)) { w.onResize?.(); kick(w); } });
    return w;
  }
  return {
    register, render, kick, makeTex, uploadTex, makeDirect, stepSpring,
    ensureHealthy() {
      if (glLost || (gl && gl.isContextLost())) { for (const w of widgets) delete w.el.dataset.gl; return; }
      for (const w of widgets) if (w.el.isConnected) { if (sizeCanvas(w)) { w.onResize?.(); if (w.markDirty) w.markDirty(); } if (isVis(w)) kick(w); }
    },
    kickAll(dirtyTex = false) { prune(); for (const w of widgets) { if (dirtyTex && w.markDirty) w.markDirty(); if (isVis(w)) kick(w); } },
    resizeUninit() { prune(); for (const w of widgets) if (!w._sized && w.el.isConnected) { if (sizeCanvas(w)) { w.onResize?.(); if (w.markDirty) w.markDirty(); kick(w); } } },
    resizeAll() { prune(); for (const w of widgets) if (w.el.isConnected) { if (sizeCanvas(w)) { w.onResize?.(); if (w.markDirty) w.markDirty(); } if (isVis(w)) kick(w); } },
  };
})();

const sliderWidgets = new WeakMap();
function mountSlider(shell, input, opts = {}) {
  const canvas = shell?.querySelector('canvas.liquid-gl'); if (!canvas || !input) return null;
  const mn = () => +input.min || 0, mx = () => +input.max || 100;
  const norm = () => mx() > mn() ? (+input.value - mn()) / (mx() - mn()) : 0;
  const w = {
    el: shell, canvas, prog: 'slider', pad: [32, 24], width: 1, height: 34,
    stVal: { v: norm(), vel: 0 }, stPr: { v: 0, vel: 0 }, target: norm(), dragging: false,
    sync(snap = false) {
      this.target = norm();
      if (snap && !this.dragging && this.stPr.v < 0.01) { this.stVal.v = this.target; this.stVal.vel = 0; }
      LiquidGL.kick(this);
    },
    draw(dt = 1 / 60) {
      if (this.width < 2 || this.height < 2) return false;
      const m1 = LiquidGL.stepSpring(this.stVal, this.target, this.dragging ? 640 : 380, this.dragging ? 38 : 29, dt);
      const m2 = LiquidGL.stepSpring(this.stPr, this.dragging ? 1 : 0, 480, 28, dt);
      LiquidGL.render(this.canvas, 'slider', {
        size: [this.width, this.height], pos: Math.max(0, Math.min(1, this.stVal.v)), zero: opts.bipolar ? 0.5 : 0,
        press: Math.max(0, Math.min(1.15, this.stPr.v)), dark: isDark() ? 1 : 0, ticks: opts.ticks || 0,
        vel: Math.max(-1.5, Math.min(1.5, this.stVal.vel * 0.25)), pad: 29.5,
        accent: opts.neutral ? (isDark() ? [0.92, 0.92, 0.96] : [0.16, 0.16, 0.19]) : accentNorm,
      });
      return m1 || m2;
    },
  };
  input.addEventListener('pointerdown', () => { w.dragging = true; LiquidGL.kick(w); });
  const end = () => { if (!w.dragging) return; w.dragging = false; LiquidGL.kick(w); };
  addEventListener('pointerup', end); addEventListener('pointercancel', end);
  input.addEventListener('input', () => w.sync());
  const reg = LiquidGL.register(w);
  if (reg) sliderWidgets.set(input, reg);
  return reg;
}

const switchWidgets = new WeakMap();
function mountSwitch(labelEl) {
  const input = labelEl?.querySelector('input[type=checkbox]'), canvas = labelEl?.querySelector('canvas.ui-switch-gl');
  if (!input || !canvas) return null;
  const w = {
    el: labelEl, canvas, prog: 'switch', pad: [20, 20], width: 80, height: 48,
    stVal: { v: input.checked ? 1 : 0, vel: 0 }, stPr: { v: 0, vel: 0 }, target: input.checked ? 1 : 0, dragging: false, pulse: 0,
    sync() { this.target = input.checked ? 1 : 0; LiquidGL.kick(this); },
    draw(dt = 1 / 60) {
      if (this.width < 2 || this.height < 2) return false;
      const goalP = this.dragging ? 1 : this.pulse;
      const m1 = LiquidGL.stepSpring(this.stVal, this.target, this.dragging ? 620 : 460, this.dragging ? 36 : 25, dt);
      const m2 = LiquidGL.stepSpring(this.stPr, goalP, 500, 26, dt);
      this.pulse *= Math.pow(0.06, dt * 6);
      if (this.pulse < 0.01) this.pulse = 0;
      LiquidGL.render(this.canvas, 'switch', {
        size: [this.width, this.height], val: Math.max(-0.04, Math.min(1.04, this.stVal.v)), press: Math.max(0, Math.min(1.15, this.stPr.v)),
        dark: isDark() ? 1 : 0, vel: Math.max(-1.5, Math.min(1.5, this.stVal.vel * 0.22)), accent: accentNorm,
      });
      return m1 || m2 || this.pulse > 0.01;
    },
  };
  let active = false, moved = false, suppressClick = false, sx = 0, sv = 0;
  const mv = e => {
    if (!active) return;
    const dx = e.clientX - sx;
    if (Math.abs(dx) > 5) moved = true;
    if (moved) { w.target = Math.max(0, Math.min(1, sv + dx / 24)); LiquidGL.kick(w); }
  };
  const end = () => {
    if (!active) return; active = false; w.dragging = false;
    removeEventListener('pointermove', mv); removeEventListener('pointerup', end); removeEventListener('pointercancel', end);
    if (moved) {
      const next = w.target >= 0.5; suppressClick = true; setTimeout(() => { suppressClick = false; }, 140);
      w.target = next ? 1 : 0;
      if (input.checked !== next) { input.checked = next; input.dispatchEvent(new Event('change', { bubbles: true })); }
    } else w.pulse = 0.82;
    LiquidGL.kick(w);
  };
  labelEl.addEventListener('pointerdown', e => {
    active = true; moved = false; sx = e.clientX; sv = input.checked ? 1 : 0; w.dragging = true;
    addEventListener('pointermove', mv); addEventListener('pointerup', end); addEventListener('pointercancel', end);
    LiquidGL.kick(w);
  });
  labelEl.addEventListener('click', e => { if (suppressClick) { e.preventDefault(); e.stopPropagation(); } }, true);
  input.addEventListener('change', () => { w.pulse = Math.max(w.pulse, 0.72); w.sync(); });
  const reg = LiquidGL.register(w);
  if (reg) switchWidgets.set(input, reg);
  return reg;
}

const FONT_UI = '-apple-system, BlinkMacSystemFont, "SF Pro Text", "Helvetica Neue", sans-serif';
const segWidgets = new WeakMap();
function mountSeg(segEl, onSelect) {
  const canvas = segEl?.querySelector('canvas.seg-gl'); if (!canvas) return null;
  const fgCanvas = document.createElement('canvas');
  let tex = null;
  const btns = () => [...segEl.querySelectorAll('button')];
  const rectOf = b => b && b.offsetWidth ? [b.offsetLeft, b.offsetWidth] : null;
  const activeRect = () => rectOf(btns().find(b => b.classList.contains('on')) || btns()[0]);
  const w = {
    el: segEl, canvas, prog: 'seg', pad: [24, 24], tex: null, width: 1, height: 1, dpr: 2, texDirty: true,
    tx: 2, tw: 48, stX: { v: 2, vel: 0 }, stW: { v: 48, vel: 0 }, stPr: { v: 0, vel: 0 }, dragging: false, inited: false,
    markDirty() { this.texDirty = true; },
    onContextRestored() { tex = null; this.tex = null; this.texDirty = true; },
    paintFG() {
      const pw = this.canvas.width, ph = this.canvas.height, dpr = this.dpr || 2;
      if (pw < 2 || ph < 2) return;
      if (!tex) { tex = LiquidGL.makeTex(); this.tex = tex; }
      if (!tex) return;
      if (fgCanvas.width !== pw || fgCanvas.height !== ph) { fgCanvas.width = pw; fgCanvas.height = ph; }
      const c = fgCanvas.getContext('2d'); c.setTransform(dpr, 0, 0, dpr, 0, 0); c.clearRect(0, 0, this.width, this.height);
      const dark = isDark(), subC = dark ? 'rgba(245,245,247,.74)' : 'rgba(17,17,20,.64)', lblC = dark ? '#f5f5f7' : '#111114';
      c.textAlign = 'center'; c.textBaseline = 'middle';
      btns().forEach(b => {
        const on = b.classList.contains('on');
        c.font = `${on ? 600 : 500} 13px ${FONT_UI}`; c.fillStyle = on ? lblC : subC;
        c.fillText(b.textContent.trim(), 12 + b.offsetLeft + b.offsetWidth * 0.5, 12 + b.offsetTop + b.offsetHeight * 0.5 + 0.5);
      });
      LiquidGL.uploadTex(tex, fgCanvas); this.texDirty = false;
    },
    onResize() { this.texDirty = true; const r = activeRect(); if (r) { this.tx = r[0]; this.tw = r[1]; if (!this.inited) { this.stX.v = r[0]; this.stW.v = r[1]; this.inited = true; } } },
    sync(anim = true) { this.texDirty = true; const r = activeRect(); if (!r) return; this.tx = r[0]; this.tw = r[1]; if (!anim || !this.inited) { this.stX.v = r[0]; this.stX.vel = 0; this.stW.v = r[1]; this.stW.vel = 0; this.inited = true; } LiquidGL.kick(this); },
    draw(dt = 1 / 60) {
      if (this.width < 26 || this.height < 26) return false;
      if (this.texDirty) this.paintFG();
      const k = this.dragging ? 600 : 390, dp = this.dragging ? 38 : 27;
      const m1 = LiquidGL.stepSpring(this.stX, this.tx, k, dp, dt);
      const m2 = LiquidGL.stepSpring(this.stW, this.tw, k, dp, dt);
      const m3 = LiquidGL.stepSpring(this.stPr, this.dragging ? 1 : 0, 480, 27, dt);
      LiquidGL.render(this.canvas, 'seg', {
        size: [this.width, this.height], box: [this.width - 24, this.height - 24],
        thumbX: this.stX.v, thumbW: this.stW.v, press: Math.max(0, Math.min(1.15, this.stPr.v)), dark: isDark() ? 1 : 0,
        vel: Math.max(-1.5, Math.min(1.5, (this.stX.vel / Math.max(10, this.width - 24)) * 0.35)),
      }, tex);
      return m1 || m2 || m3;
    },
  };
  let dr = false, moved = false, suppressClick = false, sx = 0, lastHit = null;
  const hitBtn = cx => {
    const r = segEl.getBoundingClientRect(), bs = btns();
    const x = Math.max(0, Math.min(r.width - 1, cx - r.left));
    return bs.find(b => x >= b.offsetLeft && x <= b.offsetLeft + b.offsetWidth) || bs[Math.min(bs.length - 1, Math.floor((x / Math.max(1, r.width)) * bs.length))];
  };
  const mv = e => {
    if (!dr) return;
    if (Math.abs(e.clientX - sx) > 5) moved = true;
    const h = hitBtn(e.clientX);
    if (moved && h) {
      const r = segEl.getBoundingClientRect(), bw = h.offsetWidth || 48;
      w.tx = Math.max(2, Math.min(r.width - bw - 2, e.clientX - r.left - bw / 2)); w.tw = bw;
      if (h !== lastHit) { lastHit = h; btns().forEach(b => b.classList.toggle('on', b === h)); w.texDirty = true; }
      LiquidGL.kick(w);
    }
  };
  const end = () => {
    if (!dr) return; dr = false; w.dragging = false;
    removeEventListener('pointermove', mv); removeEventListener('pointerup', end); removeEventListener('pointercancel', cancel);
    if (moved && lastHit) {
      suppressClick = true; setTimeout(() => { suppressClick = false; }, 140);
      w.sync(true); onSelect?.(lastHit);
    } else LiquidGL.kick(w);
  };
  const cancel = () => {
    if (!dr) return; dr = false; w.dragging = false;
    removeEventListener('pointermove', mv); removeEventListener('pointerup', end); removeEventListener('pointercancel', cancel);
    w.sync(true);
  };
  segEl.addEventListener('pointerdown', e => {
    if (!e.target.closest('button')) return;
    dr = true; moved = false; sx = e.clientX; w.dragging = true; lastHit = hitBtn(e.clientX);
    addEventListener('pointermove', mv); addEventListener('pointerup', end); addEventListener('pointercancel', cancel);
    LiquidGL.kick(w);
  });
  segEl.addEventListener('keydown', e => {
    if (e.key !== 'ArrowLeft' && e.key !== 'ArrowRight') return;
    const bs = btns(), cur = bs.findIndex(b => b.classList.contains('on'));
    if (cur < 0) return;
    e.preventDefault();
    const nx = bs[(cur + (e.key === 'ArrowRight' ? 1 : bs.length - 1)) % bs.length];
    nx.focus(); onSelect?.(nx);
  });
  segEl.addEventListener('click', e => { if (suppressClick) { e.preventDefault(); e.stopPropagation(); } }, true);
  const reg = LiquidGL.register(w);
  if (reg) segWidgets.set(segEl, reg);
  return reg;
}

const TAB_PATHS = {
  now: c => { c.beginPath(); c.arc(12, 12, 8.2, 0, Math.PI * 2); c.lineWidth = 1.8; c.stroke(); c.beginPath(); c.moveTo(10.2, 8.7); c.lineTo(15.6, 12); c.lineTo(10.2, 15.3); c.closePath(); c.fill(); },
  library: c => { c.lineWidth = 1.7; c.lineCap = 'round'; c.beginPath(); c.roundRect(4, 4, 12, 12, 2.5); c.stroke(); c.beginPath(); c.moveTo(8.5, 20); c.lineTo(17.5, 20); c.arcTo(20, 20, 20, 17.5, 2.5); c.lineTo(20, 8.5); c.stroke(); },
  eq: c => { c.lineWidth = 1.8; c.lineCap = 'round'; c.beginPath(); c.moveTo(5,4); c.lineTo(5,9.4); c.moveTo(5,13.4); c.lineTo(5,20); c.moveTo(12,4); c.lineTo(12,5.4); c.moveTo(12,9.4); c.lineTo(12,20); c.moveTo(19,4); c.lineTo(19,13.4); c.moveTo(19,17.4); c.lineTo(19,20); c.stroke(); [[5,11.4],[12,7.4],[19,15.4]].forEach(([x,y]) => { c.beginPath(); c.arc(x,y,2.1,0,Math.PI*2); c.fill(); }); },
  settings: c => { const p = new Path2D('M19.14 12.94a7 7 0 0 0 0-1.88l2.03-1.58a.5.5 0 0 0 .12-.61l-1.92-3.32a.5.5 0 0 0-.59-.22l-2.39.96a7 7 0 0 0-1.62-.94l-.36-2.54a.49.49 0 0 0-.48-.41h-3.84a.49.49 0 0 0-.48.41l-.36 2.54a7 7 0 0 0-1.62.94l-2.39-.96a.5.5 0 0 0-.59.22L2.74 8.87a.5.5 0 0 0 .12.61l2.03 1.58a7 7 0 0 0 0 1.88l-2.03 1.58a.5.5 0 0 0-.12.61l1.92 3.32a.5.5 0 0 0 .59.22l2.39-.96c.5.38 1.04.7 1.62.94l.36 2.54c.05.24.24.41.48.41h3.84c.24 0 .44-.17.48-.41l.36-2.54a7 7 0 0 0 1.62-.94l2.39.96a.5.5 0 0 0 .59-.22l1.92-3.32a.5.5 0 0 0-.12-.61l-2.03-1.58ZM12 15.6A3.6 3.6 0 1 1 12 8.4a3.6 3.6 0 0 1 0 7.2Z'); c.lineWidth = 1.6; c.lineJoin = 'round'; c.stroke(p); },
};

let tabBarGL = null;
function mountTabBar(barEl) {
  const canvas = barEl?.querySelector('#tabbar-gl'); if (!canvas) return null;
  const fgCanvas = document.createElement('canvas');
  let direct = null, tex = null;
  const w = {
    el: barEl, canvas, prog: 'tabbar', pad: [28, 36], tex: null, width: 1, height: 1, dpr: 2, texDirty: true,
    tx: 4, tw: 85, stX: { v: 4, vel: 0 }, stW: { v: 85, vel: 0 }, stPr: { v: 0, vel: 0 }, dragging: false, inited: false,
    markDirty() { this.texDirty = true; },
    onContextRestored() { direct = null; tex = null; this.tex = null; this.texDirty = true; },
    paintFG() {
      const pw = this.canvas.width, ph = this.canvas.height, dpr = this.dpr || 2;
      if (pw < 2 || ph < 2) return;
      if (!direct) direct = LiquidGL.makeDirect(this.canvas, 'tabbar');
      if (!direct && !tex) { tex = LiquidGL.makeTex(); this.tex = tex; }
      if (!direct && !tex) return;
      if (fgCanvas.width !== pw || fgCanvas.height !== ph) { fgCanvas.width = pw; fgCanvas.height = ph; }
      const c = fgCanvas.getContext('2d'); c.setTransform(dpr, 0, 0, dpr, 0, 0); c.clearRect(0, 0, this.width, this.height);
      const dark = isDark(), offC = dark ? 'rgba(245,245,247,.76)' : 'rgba(17,17,20,.68)';
      const onC = getComputedStyle(document.documentElement).getPropertyValue('--accent-ui').trim() || normHex(accentPref) || '#E83B4A';
      barEl.querySelectorAll('button[data-tab]').forEach(b => {
        const on = b.classList.contains('on'), id = b.dataset.tab, lab = b.querySelector('span')?.textContent || '';
        const bx = 14 + b.offsetLeft + b.offsetWidth * 0.5, by = 18 + b.offsetTop + b.offsetHeight * 0.5;
        const sc = this.dragging && on ? 1.07 : 1;
        c.save(); c.translate(bx, by); c.scale(sc, sc);
        c.fillStyle = c.strokeStyle = on ? onC : offC;
        c.save(); c.translate(-10.5, -17.5); c.scale(21 / 24, 21 / 24);
        TAB_PATHS[id]?.(c); c.restore();
        c.font = `600 10px ${FONT_UI}`; c.textAlign = 'center'; c.textBaseline = 'middle';
        c.fillText(lab, 0, 12.5);
        c.restore();
      });
      if (direct) direct.upload(fgCanvas); else LiquidGL.uploadTex(tex, fgCanvas);
      this.texDirty = false;
    },
    onResize() { this.texDirty = true; const b = barEl.querySelectorAll('button')[TABS.indexOf(activeTab)]; if (b?.offsetWidth) { this.tx = b.offsetLeft; this.tw = b.offsetWidth; if (!this.inited) { this.stX.v = b.offsetLeft; this.stW.v = b.offsetWidth; this.inited = true; } } },
    setTarget(x, wd, anim = true, dirtyFG = false) { if (dirtyFG) this.texDirty = true; this.tx = x; this.tw = wd; if (!anim || !this.inited) { this.stX.v = x; this.stX.vel = 0; this.stW.v = wd; this.stW.vel = 0; this.inited = true; } LiquidGL.kick(this); },
    draw(dt = 1 / 60) {
      if (this.width < 30 || this.height < 38) return false;
      if (this.texDirty) this.paintFG();
      const k = this.dragging ? 560 : 340, dp = this.dragging ? 38 : 28;
      const m1 = LiquidGL.stepSpring(this.stX, this.tx, k, dp, dt);
      const m2 = LiquidGL.stepSpring(this.stW, this.tw, k, dp, dt);
      const m3 = LiquidGL.stepSpring(this.stPr, this.dragging ? 1 : 0, 480, 26, dt);
      const unif = {
        size: [this.width, this.height], box: [this.width - 28, this.height - 36],
        thumbX: this.stX.v, thumbW: this.stW.v, press: Math.max(0, Math.min(1.15, this.stPr.v)), dark: isDark() ? 1 : 0,
        vel: Math.max(-1.5, Math.min(1.5, (this.stX.vel / Math.max(10, this.width - 28)) * 0.40)), art: artRGB,
      };
      if (direct) direct.render(unif); else LiquidGL.render(this.canvas, 'tabbar', unif, tex);
      return m1 || m2 || m3;
    },
  };
  return (tabBarGL = LiquidGL.register(w));
}

const orbGLs = [];
function mountOrb(btnEl) {
  const canvas = btnEl?.querySelector('canvas.np-play-gl'); if (!canvas) return null;
  const fgCanvas = document.createElement('canvas');
  let tex = null;
  const w = {
    el: btnEl, canvas, prog: 'orb', pad: [32, 32], tex: null, width: 92, height: 92, dpr: 2, texDirty: true, stPr: { v: 0, vel: 0 }, dragging: false,
    markDirty() { this.texDirty = true; },
    onContextRestored() { tex = null; this.tex = null; this.texDirty = true; },
    paintFG() {
      const pw = this.canvas.width, ph = this.canvas.height, dpr = this.dpr || 2;
      if (pw < 2 || ph < 2) return;
      if (!tex) { tex = LiquidGL.makeTex(); this.tex = tex; }
      if (!tex) return;
      if (fgCanvas.width !== pw || fgCanvas.height !== ph) { fgCanvas.width = pw; fgCanvas.height = ph; }
      const c = fgCanvas.getContext('2d'); c.setTransform(dpr, 0, 0, dpr, 0, 0); c.clearRect(0, 0, this.width, this.height);
      const pl = S.s.state === 'playing';
      const lyrOn = btnEl.id === 'lyrpp' || $('#view-now')?.classList.contains('lyrics-open');
      c.fillStyle = (isDark() || lyrOn) ? '#f5f5f7' : '#111114';
      c.save(); c.translate(this.width * 0.5 - 13, this.height * 0.5 - 13); c.scale(26 / 24, 26 / 24);
      if (pl) { c.fillRect(6.5, 4.5, 3.8, 15); c.fillRect(13.7, 4.5, 3.8, 15); }
      else { c.beginPath(); c.moveTo(8, 4.5); c.lineTo(8, 19.5); c.lineTo(21, 12); c.closePath(); c.fill(); }
      c.restore();
      LiquidGL.uploadTex(tex, fgCanvas); this.texDirty = false;
    },
    onResize() { this.texDirty = true; },
    draw(dt = 1 / 60) {
      if (this.width < 28 || this.height < 28) return false;
      if (this.texDirty) this.paintFG();
      const m = LiquidGL.stepSpring(this.stPr, this.dragging ? 1 : 0, 520, 24, dt);
      const lyrOn = btnEl.id === 'lyrpp' || $('#view-now')?.classList.contains('lyrics-open');
      LiquidGL.render(this.canvas, 'orb', {
        size: [this.width, this.height], radius: Math.max(16, (Math.min(this.width, this.height) - 32) * 0.5),
        press: Math.max(0, Math.min(1.15, this.stPr.v)), dark: (isDark() || lyrOn) ? 1 : 0, art: artRGB,
      }, tex);
      return m;
    },
  };
  btnEl.addEventListener('pointerdown', () => { w.dragging = true; LiquidGL.kick(w); });
  const end = () => { if (!w.dragging) return; w.dragging = false; LiquidGL.kick(w); };
  addEventListener('pointerup', end); addEventListener('pointercancel', end);
  const reg = LiquidGL.register(w);
  if (reg) orbGLs.push(reg);
  return reg;
}
let seekGL = null, lyrSeekGL = null, volGL = null, preampGL = null, crossfadeGL = null;

/* ============ Theme & Accent Color ============ */
const ACCENTS = [
  { id: 'vermilion', hex: '#E83B4A' }, { id: 'indigo', hex: '#4F46E5' }, { id: 'amber', hex: '#D97706' },
  { id: 'cobalt', hex: '#0A7AFF' }, { id: 'teal', hex: '#0D9488' }, { id: 'iris', hex: '#9333EA' },
];
let themePref = localStorage.getItem('sonoris_theme') || 'system';
let accentPref = localStorage.getItem('sonoris_accent') || '#E83B4A';
let accentNorm = [232 / 255, 59 / 255, 74 / 255];
let artRGB = [232 / 255, 59 / 255, 74 / 255];

const normHex = v => {
  const s = String(v || '').trim().replace(/^#/, '');
  if (/^[0-9a-fA-F]{6}$/.test(s)) return '#' + s.toUpperCase();
  if (/^[0-9a-fA-F]{3}$/.test(s)) return '#' + s.split('').map(c => c + c).join('').toUpperCase();
  return null;
};
const isDark = () => themePref === 'dark' || (themePref === 'system' && matchMedia('(prefers-color-scheme: dark)').matches);
function applyAppearance() {
  const r = document.documentElement, dark = isDark(), hex = normHex(accentPref) || '#E83B4A';
  const [R, G, B] = [1, 3, 5].map(i => parseInt(hex.slice(i, i + 2), 16));
  r.setAttribute('data-theme', dark ? 'dark' : 'light');
  accentNorm = [R / 255, G / 255, B / 255];
  const lin = c => { c /= 255; return c <= 0.03928 ? c / 12.92 : Math.pow((c + 0.055) / 1.055, 2.4); };
  const lumOf = ([a, b, c]) => 0.2126 * lin(a) + 0.7152 * lin(b) + 0.0722 * lin(c);
  const crOf = (c1, c2) => { const l1 = lumOf(c1), l2 = lumOf(c2); return (Math.max(l1, l2) + 0.05) / (Math.min(l1, l2) + 0.05); };
  const rgbToHsl = (r, g, b) => {
    r /= 255; g /= 255; b /= 255;
    const mx = Math.max(r, g, b), mn = Math.min(r, g, b), d = mx - mn;
    let h = 0, s = 0; const l = (mx + mn) * 0.5;
    if (d) {
      s = d / (1 - Math.abs(2 * l - 1));
      h = mx === r ? ((g - b) / d + (g < b ? 6 : 0)) : (mx === g ? (b - r) / d + 2 : (r - g) / d + 4);
      h *= 60;
    }
    return [h, s, l];
  };
  const hslToRgb = (h, s, l) => {
    const c = (1 - Math.abs(2 * l - 1)) * s, x = c * (1 - Math.abs((h / 60) % 2 - 1)), m = l - c / 2;
    let r = 0, g = 0, b = 0;
    if (h < 60) [r, g, b] = [c, x, 0];
    else if (h < 120) [r, g, b] = [x, c, 0];
    else if (h < 180) [r, g, b] = [0, c, x];
    else if (h < 240) [r, g, b] = [0, x, c];
    else if (h < 300) [r, g, b] = [x, 0, c];
    else [r, g, b] = [c, 0, x];
    return [Math.round((r + m) * 255), Math.round((g + m) * 255), Math.round((b + m) * 255)];
  };
  // Hue/chroma-preserving contrast tuning: keeps pastel accents warm & true instead of muddying toward black
  const tuneHSL = (rgb, bg, minCR, dir) => {
    if (crOf(rgb, bg) >= minCR) return `rgb(${rgb[0]},${rgb[1]},${rgb[2]})`;
    const [h, s0, l0] = rgbToHsl(rgb[0], rgb[1], rgb[2]);
    const sBoost = s0 > 0.08 ? Math.min(0.96, s0 * 1.18 + 0.08) : s0;
    let best = rgb;
    for (let i = 1; i <= 40; i++) {
      const t = i / 40;
      const l = dir > 0 ? l0 + (0.94 - l0) * t : l0 * (1 - t * 0.82);
      const s = s0 + (sBoost - s0) * Math.min(1, t * 2.2);
      const cur = hslToRgb(h, s, Math.max(0.06, Math.min(0.96, l)));
      best = cur;
      if (crOf(cur, bg) >= minCR) break;
    }
    return `rgb(${best[0]},${best[1]},${best[2]})`;
  };
  const relLum = lumOf([R, G, B]);
  const inkIsDark = relLum > 0.36;
  const inkRgb = inkIsDark ? [17, 17, 20] : [255, 255, 255];
  const bgRef = dark ? [20, 20, 23] : [245, 245, 247];
  const softA = 0.14;
  const bgSoft = [0, 1, 2].map(i => Math.round([R, G, B][i] * softA + bgRef[i] * (1 - softA)));
  const accUI = tuneHSL([R, G, B], bgRef, 3.05, dark ? 1 : -1);
  const accText = tuneHSL([R, G, B], bgSoft, 4.75, dark ? 1 : -1);
  const accFill = crOf([R, G, B], inkRgb) >= 4.5
    ? hex
    : tuneHSL([R, G, B], inkRgb, 4.55, inkIsDark ? 1 : -1);
  r.style.setProperty('--accent', hex);
  r.style.setProperty('--accent-fill', accFill);
  r.style.setProperty('--accent-ui', accUI);
  r.style.setProperty('--accent-text', accText);
  r.style.setProperty('--accent-rgb', `${R},${G},${B}`);
  r.style.setProperty('--accentsoft', `rgba(${R},${G},${B},.14)`);
  r.style.setProperty('--accent-ink', inkIsDark ? '#111114' : '#ffffff');
  $('meta[name="apple-mobile-web-app-status-bar-style"]').content = 'black-translucent';
  syncThemeColor();
  syncSeg($('#themeseg'), themePref, 'theme');
  $$('#accentswatches .swatch').forEach(sw => sw.classList.toggle('on', sw.dataset.hex === hex));
  if ($('#accentpicker')) $('#accentpicker').value = hex.toLowerCase();
  if ($('#accenthex') && document.activeElement !== $('#accenthex')) $('#accenthex').value = hex.slice(1);
  if ($('#accentwheelring')) $('#accentwheelring').style.boxShadow = `inset 0 0 0 2px ${hex}`;
  wsCmd('theme', { theme: themePref, accent: hex });
  LiquidGL.kickAll(true);
  if (eqState) renderEQCanvas();
  if (djOpen && typeof drawDJXY === 'function') drawDJXY(djState?.filterX || 0, djState?.filterY || 0, !!djState?.filterActive, true);
}
let activeViewEl = null;
function syncThemeColor() {
  const dark = isDark();
  const grouped = (activeViewEl === $('#view-settings') || activeViewEl === $('#view-libcat') || activeViewEl === $('#view-eq'));
  const col = dark ? '#000000' : (grouped ? '#f2f2f7' : '#ffffff');
  $$('meta[name="theme-color"]').forEach(m => { m.content = col; });
}
matchMedia('(prefers-color-scheme: dark)').addEventListener('change', applyAppearance);

function syncSeg(seg, val, attr, anim = true) {
  if (!seg) return;
  const btns = [...seg.querySelectorAll('button')], t = btns.find(b => b.dataset[attr] === val) || btns[0];
  btns.forEach(b => { const on = b === t; b.classList.toggle('on', on); if (b.getAttribute('role') === 'radio') b.setAttribute('aria-checked', on ? 'true' : 'false'); });
  const th = seg.querySelector('.seg-thumb');
  if (th && t?.offsetWidth) { th.style.width = t.offsetWidth + 'px'; th.style.transform = `translateX(${t.offsetLeft - 2}px)`; }
  segWidgets.get(seg)?.sync(anim);
}
const bindDialog = dlg => {
  if (!dlg || 'closedBy' in HTMLDialogElement.prototype) return;
  dlg.addEventListener('click', e => {
    if (e.target !== dlg) return;
    const r = dlg.getBoundingClientRect();
    if (e.clientY < r.top || e.clientY > r.bottom || e.clientX < r.left || e.clientX > r.right) dlg.close();
  });
};

/* ============ Auth Gate ============ */
const IS_IOS = () => /iPhone|iPad|iPod/.test(navigator.userAgent);
let authMode = 'pin', wsTimer = null;
function setAuthErr(msg = '') { const el = $('#autherr'); if (el) { el.textContent = msg; el.hidden = !msg; } }
function showAuth(msg) {
  clearTimeout(wsTimer); clearInterval(pingT); wsOpen = false;
  if (ws) { ws.onclose = ws.onerror = null; try { ws.close(); } catch {} ws = null; }
  stopStream(false); $('#app').hidden = true; $('#auth').hidden = false;
  const tip = $('.auth-tip'); if (tip) tip.hidden = IS_PWA() || !IS_IOS();
  setAuthErr('');
  $('#authkey').classList.toggle('mode-key', authMode === 'key');
  $('#authmsg').textContent = msg || (authMode === 'pin' ? 'Enter the 6-digit PIN from the Sonoris menu bar app on your Mac.' : 'Paste the access key from the Sonoris menu bar app.');
  requestAnimationFrame(() => { syncSeg($('#authmode'), authMode, 'mode', false); LiquidGL.resizeAll(); });
}
function setAuthMode(mode) {
  authMode = mode; syncSeg($('#authmode'), authMode, 'mode'); setAuthErr('');
  $('#authmsg').textContent = authMode === 'pin' ? 'Enter the 6-digit PIN from the Sonoris menu bar app on your Mac.' : 'Paste the access key from the Sonoris menu bar app.';
  const inp = $('#authkey'); inp.value = '';
  inp.classList.toggle('mode-key', authMode === 'key');
  inp.inputMode = authMode === 'pin' ? 'numeric' : 'text';
  inp.placeholder = authMode === 'pin' ? '6-digit PIN' : 'Paste access key';
  inp.focus();
}
on($('#authmode'), 'click', 'button[data-mode]', (_, b) => setAuthMode(b.dataset.mode));
$('#authkey').addEventListener('input', () => setAuthErr(''));
$('#authform').addEventListener('submit', async e => {
  e.preventDefault(); const val = $('#authkey').value.trim(); if (!val) return;
  setAuthErr('');
  const btn = $('#authform button[type=submit]');
  btn.disabled = true; btn.textContent = 'Connecting…';
  try {
    if (authMode === 'pin') {
      const r = await fetch('/api/pair', { method: 'POST', headers: { 'Content-Type': 'application/json', ...authHeaders() }, body: JSON.stringify({ code: val, deviceId: DEVICE_ID, pwa: IS_PWA() }) });
      if (!r.ok) return setAuthErr('Invalid pairing PIN. Check your Mac menu bar.');
      const d = await r.json(); if (d.key) { KEY = d.key; localStorage.setItem('sonoris_key', KEY); boot(); }
    } else {
      const testID = crypto.randomUUID ? crypto.randomUUID() : 'd-' + Math.random().toString(36).slice(2) + Date.now().toString(36);
      const r = await fetch(`/api/ping?key=${encodeURIComponent(val)}`, { headers: { 'X-Sonoris-Key': val, 'X-Device-Id': testID } });
      if (!r.ok) return setAuthErr('Invalid access key. Check your Mac menu bar.');
      DEVICE_ID = testID;
      localStorage.setItem('sonoris_dev_id', DEVICE_ID);
      KEY = val; localStorage.setItem('sonoris_key', KEY); boot();
    }
  } catch { setAuthErr('Could not reach your Mac.'); }
  finally { btn.disabled = false; btn.textContent = 'Connect'; }
});

/* ============ State & Library Model ============ */
const S = { s: { connected: false, state: 'stopped', pos: 0, vol: 50, mute: false, shuffle: false, repeat: 'off', eq: false, autoEQ: true, eqProfile: 'harman-warmth', eqProfileName: 'Harman Balanced', eqReason: '', autoMix: 'off', crossfadeSec: 6 }, tr: null, q: null };
const lib = { tracks: {}, library: [], playlists: [], ver: '', loaded: false };
let libIdx = { all: [], lib: [], albumsAll: [], albumsLib: [], artistsAll: [], artistsLib: [], recent: [], byNameArtist: new Map(), byName: new Map() };
let libScope = localStorage.getItem('sonoris_lib_scope') || 'library';
let eqState = null, eqCatFilter = 'All';
let djOpen = false, djManual = false, djState = null;
let lastCat = [], lastAlbums = [], lastArtists = [];

const splitK = k => { const i = (k || '').indexOf('|'); return i > 0 ? [k.slice(0, i), k.slice(i + 1)] : ['library', k || '']; };
const tkeyOf = t => t ? `${t.pl}|${t.id}` : null;
const meta = key => key ? (key.startsWith('cat|') ? (S.q?.cat?.[key] || null) : (lib.tracks[splitK(key)[1]] || null)) : null;
const ghost = m => !m || !(m.n || '').trim() || /^mzaf_\d+/i.test(m.n || '') || (!m.a && !m.al && /^\d+$/.test(m.n || ''));
const normStr = s => (s || '').toLowerCase().replace(/\(.*?\)|\[.*?\]/g, '').normalize('NFD').replace(/[\u0300-\u036f]/g, '').replace(/&/g, ' and ').replace(/[^\p{L}\p{N} ]/gu, '').replace(/\s+/g, ' ').trim();
const normArtist = s => normStr(s).replace(/ (feat|ft|featuring|with) .*/, '');

function resetImg(img) { img.style.visibility = ''; img.style.display = ''; delete img.dataset.fb; img.parentElement.querySelector('.art-ph')?.remove(); }
document.addEventListener('error', e => {
  const t = e.target; if (t.tagName !== 'IMG' || t.dataset.fb) return; t.dataset.fb = '1';
  if (t.closest('.np-artwrap')) { t.style.visibility = 'hidden'; return; }
  if (t.closest('.album-cell,.hero-art,.mini-art,.sheet-art,.h-card')) {
    t.style.display = 'none';
    if (!t.parentElement.querySelector('.art-ph')) { const p = document.createElement('span'); p.className = 'art-ph'; p.innerHTML = IC.note; t.parentElement.insertBefore(p, t); }
    return;
  }
  const s = document.createElement('span'); s.className = 'thumb'; s.innerHTML = IC.note; t.replaceWith(s);
}, true);

/* ============ WebSocket Transport ============ */
let ws = null, backoff = 450, wsOpen = false, pingT = null, wsFailCount = 0;
let clockOffsetMs = 0, bestPingRTT = Infinity, lastPingRTT = 0, clockSynced = false;
function sendClockPing() {
  if (wsOpen && ws?.readyState === 1) {
    try { ws.send(JSON.stringify({ t: 'ping', c: Date.now() })); } catch {}
  }
}
function wsCmd(kind, payload) {
  if (wsOpen && ws?.readyState === 1) {
    try { ws.send(JSON.stringify({ t: 'cmd', kind, ...payload })); return true; } catch {}
  }
  return false;
}
function connect() {
  if (!KEY) return;
  clearTimeout(wsTimer);
  if (ws) { ws.onclose = ws.onerror = null; try { ws.close(); } catch {} ws = null; }
  const proto = location.protocol === 'https:' ? 'wss' : 'ws';
  ws = new WebSocket(`${proto}://${location.host}/ws?key=${encodeURIComponent(KEY)}&did=${encodeURIComponent(DEVICE_ID)}&pwa=${IS_PWA() ? '1' : '0'}`);
  ws.onopen = () => {
    wsOpen = true; backoff = 450; wsFailCount = 0; bestPingRTT = Infinity;
    $('#connbar').hidden = true; $('#sbstatus').textContent = 'Connected';
    wsCmd('theme', { theme: themePref, accent: normHex(accentPref) || '#E83B4A' });
    sendClockPing();
    setTimeout(sendClockPing, 450);
    clearInterval(pingT);
    pingT = setInterval(sendClockPing, 15000);
  };
  ws.onmessage = e => {
    if (typeof e.data !== 'string') return;
    let m; try { m = JSON.parse(e.data); } catch { return; }
    if (m.t === 'init') {
      if (m.stream) streamMeta = m.stream;
      if (Array.isArray(m.airplay)) { lastAirPlayAt = Date.now(); renderAP(m.airplay); }
      if (m.eq) {
        const cachedProfs = loadCachedEQProfiles('v42p');
        eqState = { ...m.eq, profiles: eqState?.profiles?.length ? eqState.profiles : (cachedProfs || []) };
        if (m.eqVer) eqState.eqVer = m.eqVer;
        if (!$('#view-eq').hidden) renderEQ();
      }
      if (m.dj) { onDJStatePush(m.dj); }
      if (m.dacp) updateDACPUI(m.dacp);
      if (m.state) onState(m.state, true);
      if (m.lyrics) onLyricsPayload(m.lyrics);
      if (!lib.loaded || (m.libVer && m.libVer !== lib.ver)) loadLibrary(false, m.libVer);
      saveBootSnapshot();
    } else if (m.t === 'hello') { if (!lib.loaded || m.libVer !== lib.ver) loadLibrary(false, m.libVer); }
    else if (m.t === 'pong' && m.ts && m.c) {
      const now = Date.now(), rtt = Math.max(0, now - m.c);
      lastPingRTT = rtt;
      const sample = m.ts - (m.c + rtt * 0.5);
      if (!clockSynced || rtt <= bestPingRTT * 1.15) {
        clockOffsetMs = clockSynced ? (clockOffsetMs * 0.65 + sample * 0.35) : sample;
        bestPingRTT = Math.min(bestPingRTT, rtt);
        clockSynced = true;
      } else {
        bestPingRTT = bestPingRTT * 1.08 + 2;
      }
    }
    else if (m.t === 'state') { onState(m); saveBootSnapshot(); }
    else if (m.t === 'dj' && m.dj) { onDJStatePush(m.dj); }
    else if (m.t === 'djm') { onDJMeterFrame(m); }
    else if (m.t === 'lyrics' && m.lyrics) { onLyricsPayload(m.lyrics); }
    else if (m.t === 'library') { if (m.ver !== lib.ver) loadLibrary(false, m.ver); }
    else if (m.t === 'fav' && m.id) { applyFavLocal(m.id, !!m.fav, m.libVer || ''); }
    else if (m.t === 'eq' && m.eq) {
      if (eqBusy()) {
        const { bands, preamp, preset, profileName, ...rest } = m.eq;
        eqState = eqState ? { ...eqState, ...rest, profiles: eqState.profiles || m.eq.profiles || [] } : m.eq;
      } else {
        eqState = eqState ? { ...eqState, ...m.eq, profiles: eqState.profiles || m.eq.profiles || [] } : m.eq;
        if (!$('#view-eq').hidden) renderEQ();
        saveBootSnapshot();
      }
    } else if (m.t === 'devices') {
      if (!$('#view-settings').hidden) loadDevices();
    } else if (m.t === 'revoked') {
      localStorage.removeItem('sonoris_key'); localStorage.removeItem('sonoris_boot_v1'); KEY = '';
      history.replaceState(null, '', location.pathname);
      showAuth('This device was removed from Sonoris.');
    }
  };
  ws.onclose = () => {
    const wasOpen = wsOpen;
    wsOpen = false; clearInterval(pingT);
    if (!KEY) return;
    wsFailCount = wasOpen ? 0 : (wsFailCount + 1);
    if (wsFailCount >= 2) { api('/api/ping').catch(() => {}); }
    $('#connbar').hidden = false; $('#conntext').textContent = 'Reconnecting… Tap to retry'; $('#sbstatus').textContent = 'Reconnecting…';
    wsTimer = setTimeout(connect, backoff); backoff = Math.min(backoff * 1.7, 8000);
  };
  ws.onerror = () => ws?.close();
}
document.addEventListener('visibilitychange', () => {
  dragging.clear();
  if (document.hidden) return;
  if (streamOn && streamCtx && streamCtx.state !== 'running') streamCtx.resume?.().catch(() => {});
  if (streamOn && streamMS) {
    const au = $('#liveaudio');
    if (au && au.paused) au.play().catch(() => {});
  }
  LiquidGL.ensureHealthy();
  if (KEY && !wsOpen && (!ws || ws.readyState > 1)) { backoff = 300; connect(); }
});
addEventListener('online', () => { if (KEY && !wsOpen) { backoff = 300; connect(); } });
addEventListener('blur', () => dragging.clear());
addEventListener('pagehide', () => { if (ws) { ws.onclose = ws.onerror = null; try { ws.close(); } catch {} } });
$('#connbar').onclick = () => { if (!wsOpen && (!ws || ws.readyState > 1)) { backoff = 450; $('#conntext').textContent = 'Connecting…'; connect(); } };

/* ============ State Rendering ============ */
let lastTrackKey = '', lastQVer = 0, playLock = 0, trackLock = 0, seekLock = 0, volLock = 0, qLock = 0, scrubbing = false, posT = null, lastTitleSig = '';
let posAnchorPos = 0, posAnchorAt = performance.now();
let activeRows = [];
const currentPosMs = () => {
  const rate = (S.s.state === 'playing' && !scrubbing) ? (S.s.rate ?? 1) : 0;
  const base = posAnchorPos + (rate > 0 ? Math.max(0, (performance.now() - posAnchorAt) / 1000) * rate : 0);
  if (streamOn) {
    const leadSec = window.__sonorisStreamStats?.leadMs > 0 ? Math.min(2.2, window.__sonorisStreamStats.leadMs / 1000) : 0.25;
    return Math.max(0, Math.min((S.tr?.d || 9999), base - leadSec - 0.04)) * 1000;
  }
  const perceptual = rate > 0 ? 0.06 : 0;
  return Math.max(0, Math.min((S.tr?.d || 9999), base + perceptual)) * 1000;
};
window.__sonorisClock = () => ({ clockOffsetMs: Math.round(clockOffsetMs), bestPingRTT, lastPingRTT, clockSynced, posMs: Math.round(currentPosMs()) });

function onState(m, isInit = false) {
  const prevState = S.s.state, inc = m.s || S.s;
  const prevKey = lastTrackKey;
  if (Date.now() < playLock) inc.state = S.s.state;

  let nextTrack = m.tr;
  if (Date.now() < trackLock && S.tr) {
    if (m.tr && (m.tr.id === S.tr.id || m.tr.n === S.tr.n)) { trackLock = 0; nextTrack = m.tr; }
    else { nextTrack = S.tr; }
  }
  const nextKey = tkeyOf(nextTrack) || '';
  const trackChanged = nextKey !== prevKey;

  // Never let an old song's seekLock pin a newly started song's position to the old song's timestamp!
  if (trackChanged) { seekLock = 0; }
  else if (Date.now() < seekLock) { inc.pos = S.s.pos; }

  S.s = inc;
  S.tr = nextTrack;
  const rate = inc.state === 'playing' ? (inc.rate ?? 1) : 0;
  let syncedPos = inc.pos || 0;
  if (trackChanged && !isInit && prevKey && syncedPos > 15) {
    // Guard 1-frame Music.app crossfade/AutoMix bleed where the new track briefly reports the outgoing song's end position.
    syncedPos = 0;
  } else if (rate > 0 && inc.posTs && Date.now() >= seekLock) {
    const serverNow = clockSynced ? (Date.now() + clockOffsetMs) : (m.serverTs || Date.now());
    const ageSec = Math.max(0, Math.min(1.5, (serverNow - inc.posTs) / 1000));
    syncedPos = Math.min(S.tr?.d || 9999, syncedPos + ageSec * rate);
  }
  posAnchorPos = syncedPos; posAnchorAt = performance.now(); S.s.pos = syncedPos;

  let qUpdated = false;
  if (m.q !== undefined) {
    const ver = m.qVer || 0;
    if (isInit || Date.now() >= qLock || ver > lastQVer) {
      if (ver) lastQVer = Math.max(lastQVer, ver);
      S.q = m.q;
      qUpdated = true;
    }
  }
  if (trackChanged) { lastTrackKey = nextKey; onTrackChange(); }
  if (S.s.lastTransition === 'crossfade' || S.s.lastTransition === 'automix') {
    lastTransPref = S.s.lastTransition;
    try { localStorage.setItem('sonoris_last_trans', lastTransPref); } catch {}
  } else if (S.s.autoMix === 'crossfade' || S.s.autoMix === 'automix') {
    lastTransPref = S.s.autoMix;
    try { localStorage.setItem('sonoris_last_trans', lastTransPref); } catch {}
  }
  if (S.s.dacpPaired !== undefined || S.s.dacpConnected !== undefined) {
    updateDACPUI({ ...dacpState, paired: !!S.s.dacpPaired, connected: !!S.s.dacpConnected, pin: S.s.dacpPaired ? null : dacpState.pin });
  }
  renderPlayer();
  if (djOpen) syncDJTrackHeader();
  if (prevState !== S.s.state) renderPlayIcons();
  if (qUpdated) renderQueue();
  markPlayingRows();
  if (eqState && !eqBusy()) {
    Object.assign(eqState, { enabled: !!S.s.eq, autoEQ: !!S.s.autoEQ });
    if (S.s.eqProfile) eqState.preset = S.s.eqProfile;
    if (S.s.eqProfileName) eqState.profileName = S.s.eqProfileName;
    if (S.s.eqReason !== undefined) eqState.autoReason = S.s.eqReason;
    if (!$('#view-eq').hidden) renderEQ();
  }
}

function extractChroma(img) {
  try {
    const c = document.createElement('canvas'); c.width = c.height = 16;
    const ctx = c.getContext('2d'); ctx.drawImage(img, 0, 0, 16, 16);
    const d = ctx.getImageData(0, 0, 16, 16).data; let r = 0, g = 0, b = 0, ws = 0;
    let r2 = 0, g2 = 0, b2 = 0, ws2 = 0;
    for (let i = 0; i < d.length; i += 4) {
      const mx = Math.max(d[i], d[i + 1], d[i + 2]), mn = Math.min(d[i], d[i + 1], d[i + 2]), sat = mx ? (mx - mn) / mx : 0;
      const w = (sat > 0.16 && mx > 38 && mn < 235) ? (0.3 + sat * sat * 3) : 0;
      if (i < d.length / 2) { r += d[i] * w; g += d[i + 1] * w; b += d[i + 2] * w; ws += w; }
      else { r2 += d[i] * w; g2 += d[i + 1] * w; b2 += d[i + 2] * w; ws2 += w; }
    }
    const rs = document.documentElement.style;
    const totW = ws + ws2;
    if (totW > 0.5) {
      const cr = Math.round((r + r2) / totW), cg = Math.round((g + g2) / totW), cb = Math.round((b + b2) / totW);
      rs.setProperty('--art-rgb', `${cr},${cg},${cb}`);
      artRGB = [cr / 255, cg / 255, cb / 255];
      if (ws2 > 0.4) rs.setProperty('--art-rgb-2', `${Math.round(r2 / ws2)},${Math.round(g2 / ws2)},${Math.round(b2 / ws2)}`);
      else rs.setProperty('--art-rgb-2', `${Math.min(255, cr + 34)},${Math.max(0, cg - 18)},${Math.min(255, cb + 24)}`);
    } else { rs.removeProperty('--art-rgb'); rs.removeProperty('--art-rgb-2'); artRGB = accentNorm.slice(); }
    orbGLs.forEach(o => LiquidGL.kick(o));
    if (tabBarGL) LiquidGL.kick(tabBarGL);
  } catch { document.documentElement.style.removeProperty('--art-rgb'); document.documentElement.style.removeProperty('--art-rgb-2'); artRGB = accentNorm.slice(); }
}

let prewarmedArt = new Set();
function prewarmNextCovers() {
  if (!S.q?.active || !S.q.ids?.length) return;
  for (let off = 1; off <= 2; off++) {
    const k = S.q.ids[S.q.index + off];
    if (!k || k.startsWith('cat|')) continue;
    const [pl, id] = splitK(k);
    const url = artURL(pl, id, 600);
    if (prewarmedArt.has(url)) continue;
    if (prewarmedArt.size > 40) prewarmedArt.clear();
    prewarmedArt.add(url);
    const im = new Image(); im.decoding = 'async'; im.src = url;
  }
}

function onTrackChange() {
  const t = S.tr; $('#mininote').classList.toggle('show', !t);
  const art = $('#npart');
  const sc = $('#lyrscroll');
  lyricsUserScrollUntil = 0;
  lyricsLastIdx = -2;
  if (sc) { sc.classList.remove('user-scrolling'); sc.scrollTop = 0; }
  if (!t) {
    art.removeAttribute('src'); art.style.visibility = 'hidden'; $('#miniart').removeAttribute('src'); $('#miniart').style.display = 'none';
    document.documentElement.style.removeProperty('--art-rgb'); document.documentElement.style.removeProperty('--art-rgb-2');
    artRGB = accentNorm.slice();
    orbGLs.forEach(o => LiquidGL.kick(o));
    if (tabBarGL) LiquidGL.kick(tabBarGL);
    lyricsData = null; lyricsItems = []; lyricsEls = []; lyricsWordSets = [];
    if (lyricsRAF) { cancelAnimationFrame(lyricsRAF); lyricsRAF = 0; }
    posAnchorPos = 0; posAnchorAt = performance.now(); S.s.pos = 0;
    updateLyricsHeader(null);
    const box = $('#lyrlines');
    if (box) box.innerHTML = '<div class="lyr-empty">Nothing playing.</div>';
    return updateMediaSession(null);
  }
  const url = artURL(t.pl, t.id, 600), key = tkeyOf(t);
  // Keep previous artwork visible until the new cover finishes decoding (zero blank grey flicker)
  const im = new Image();
  im.decoding = 'async';
  im.onload = () => {
    if (tkeyOf(S.tr) !== key) return;
    resetImg(art); art.src = url; art.style.visibility = 'visible'; extractChroma(im);
  };
  im.onerror = () => { if (tkeyOf(S.tr) === key) art.style.visibility = 'hidden'; };
  im.src = url;
  if (im.complete && im.naturalWidth > 0) { resetImg(art); art.src = url; art.style.visibility = 'visible'; extractChroma(im); }
  resetImg($('#miniart')); $('#miniart').src = artURL(t.pl, t.id, 96);
  updateLyricsHeader(t);
  if (!lyricsData || lyricsData.trackId !== t.id) {
    lyricsData = null; lyricsItems = []; lyricsEls = []; lyricsWordSets = [];
    if (lyricsOpen) fetchLyricsNow();
    else { const box = $('#lyrlines'); if (box) box.innerHTML = ''; }
  }
  updateMediaSession(t);
  prewarmNextCovers();
}

function updateMediaSession(t) {
  if (!('mediaSession' in navigator)) return;
  try {
    if (t) navigator.mediaSession.metadata = new MediaMetadata({ title: t.n, artist: t.a, album: t.al, artwork: [{ src: artURL(t.pl, t.id, 600), sizes: '600x600', type: 'image/jpeg' }] });
    navigator.mediaSession.playbackState = S.s.state === 'playing' ? 'playing' : (S.s.state === 'paused' ? 'paused' : 'none');
    if (t?.d > 0 && navigator.mediaSession.setPositionState) navigator.mediaSession.setPositionState({ duration: Math.max(0.1, t.d), playbackRate: S.s.state === 'playing' ? 1 : 0, position: Math.max(0, Math.min(t.d, S.s.pos || 0)) });
    [['play', () => control('play')], ['pause', () => control('pause')], ['previoustrack', () => control('previous')], ['nexttrack', () => control('next')], ['seekto', e => e.seekTime != null && control('seek', e.seekTime)]].forEach(([a, fn]) => navigator.mediaSession.setActionHandler(a, fn));
  } catch {}
}

function syncMiniBar() {
  const show = activeTab !== 'now';
  $('#minibar').hidden = !show;
  $('#bottomscrim').hidden = !show;
}

function renderPlayer() {
  const t = S.tr, s = S.s;
  syncMiniBar();
  $('#minititle').textContent = t ? t.n : (s.connected ? 'Not playing' : 'Music not running');
  $('#minisub').textContent = t ? t.a : 'Tap to open Now';
  const npn = $('#npname'), tt = t ? t.n : 'Not playing', sig = `${t?.id || ''}|${tt}`;
  if (sig !== lastTitleSig) {
    lastTitleSig = sig;
    npn.classList.remove('marquee');
    npn.scrollLeft = 0;
    npn.innerHTML = `<span>${esc(tt)}</span>`;
    requestAnimationFrame(() => {
      if (lastTitleSig !== sig) return;
      const sp = npn.firstElementChild;
      if (sp && sp.scrollWidth > npn.clientWidth + 6) {
        npn.innerHTML = `<span>${esc(tt)} &nbsp;&nbsp;&nbsp;&nbsp;&nbsp; ${esc(tt)} &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;</span>`;
        npn.classList.add('marquee');
      }
    });
  }
  $('#npsub').textContent = t ? `${t.a} · ${t.al}` : 'Pick a song in Library';
  const ep = $('#npeqpill');
  ep.hidden = !(s.eq && s.eqProfileName);
  if (!ep.hidden) {
    const lab = $('#npeqlabel');
    if (lab && lab.dataset.raw !== s.eqProfileName) {
      lab.dataset.raw = s.eqProfileName;
      lab.className = 'eq-tick-wrap';
      lab.innerHTML = `<span>${esc(s.eqProfileName)}</span>`;
      requestAnimationFrame(() => {
        if (lab.dataset.raw !== s.eqProfileName) return;
        const inner = lab.firstElementChild;
        if (inner && inner.scrollWidth > lab.clientWidth + 2) {
          lab.innerHTML = `<span>${esc(s.eqProfileName)} &nbsp;&nbsp;&nbsp;&nbsp; ${esc(s.eqProfileName)} &nbsp;&nbsp;&nbsp;&nbsp;</span>`;
          lab.classList.add('marquee');
        }
      });
    }
  }
  renderPlayIcons();
  const sh = !!s.shuffle, rp = s.repeat !== 'off', one = s.repeat === 'one';
  $('#npshuffle').classList.toggle('on', sh);
  $('#nprepeat').classList.toggle('on', rp);
  $('#nprepeatbadge').hidden = !one;
  const fb = $('#npfav'); fb.innerHTML = IC.heart(!!t?.fav); fb.classList.toggle('on', !!t?.fav); fb.hidden = !t; fb.style.visibility = '';
  if ($('#npmore')) $('#npmore').hidden = !t;
  const dispMute = streamOn ? (localMute || localVol === 0) : (s.mute || s.vol === 0);
  const dispVol = streamOn ? (localMute ? 0 : localVol) : (s.mute ? 0 : s.vol);
  const iosNativeAudio = streamOn && IS_IOS() && !streamGain;
  const volRow = $('#npvolrow'), strip = $('#npstreamstrip');
  if (volRow && strip) {
    volRow.classList.toggle('is-ios-stream', iosNativeAudio);
    strip.hidden = !iosNativeAudio;
    if (iosNativeAudio) {
      const sm = $('#npstreammute');
      if (sm) {
        sm.innerHTML = `${IC.speaker(localMute)}<span>${localMute ? 'Unmute' : 'Mute'}</span>`;
        sm.classList.toggle('on', localMute);
      }
      const sb = $('#npstreambadge');
      if (sb) {
        const lbl = window.__sonorisStreamStats?.label || '24-bit ALAC';
        const srK = Math.round((streamMeta?.activeSampleRate || 48000) / 1000);
        sb.textContent = `${lbl} · ${srK} kHz`;
      }
    }
  }
  $('#npmute').innerHTML = IC.speaker(dispMute); $('#npmute').classList.toggle('muted', streamOn ? localMute : !!s.mute);
  const v = $('#npvol'); if (!iosNativeAudio && !held(v) && Date.now() > volLock) { v.value = dispVol; setFill(v); volGL?.sync(); }
  if (!posT) posT = setInterval(() => { if (scrubbing) return; if (S.s.state === 'playing' && S.tr) S.s.pos = currentPosMs() / 1000; renderSeek(); }, 250);
  renderSeek(); syncAutoMixUI(); updateAirPlayBtn(); updateMediaSession(t);
}
function renderPlayIcons() {
  const pl = S.s.state === 'playing';
  $('#npartwrap')?.classList.toggle('paused', !pl);
  $('#npppicon').innerHTML = `<use href="#${pl ? 'i-pause' : 'i-play'}"/>`;
  $('#minipp').innerHTML = `<svg><use href="#${pl ? 'i-pause' : 'i-play'}"/></svg>`;
  const lpp = $('#lyrppicon'); if (lpp) lpp.innerHTML = `<use href="#${pl ? 'i-pause' : 'i-play'}"/>`;
  const dpp = $('#djppicon'); if (dpp) dpp.innerHTML = `<use href="#${pl ? 'i-pause' : 'i-play'}"/>`;
  orbGLs.forEach(o => { o.markDirty(); LiquidGL.kick(o); });
  markPlayingRows();
  if (lyricsOpen) kickLyricsLoop();
}
function renderSeek(force = false) {
  const t = S.tr, sl = $('#npseek'), lsl = $('#lyrseek');
  if (!t) {
    sl.value = 0; setFill(sl); seekGL?.sync();
    if (lsl) { lsl.value = 0; setFill(lsl); lyrSeekGL?.sync(); }
    $('#npelapsed').textContent = '0:00'; $('#npremain').textContent = '-0:00';
    if ($('#lyrelapsed')) $('#lyrelapsed').textContent = '0:00';
    if ($('#lyrremain')) $('#lyrremain').textContent = '-0:00';
    $('#miniprog').style.setProperty('--p', '0%'); return;
  }
  const pos = Math.max(0, Math.min(scrubbing ? S.s.pos : (currentPosMs() / 1000), t.d)), full = t.d > 0 && t.d - pos <= 0.8, frac = t.d ? Math.min(1, pos / t.d) : 0;
  const nv = full ? 1000 : frac * 1000;
  if (force || (!held(sl) && Date.now() > seekLock && Math.abs(+sl.value - nv) >= 0.4)) {
    sl.value = nv; setFill(sl, true); if (activeTab === 'now') seekGL?.sync(true);
  }
  if (lsl && (force || (!held(lsl) && Date.now() > seekLock && Math.abs(+lsl.value - nv) >= 0.4))) {
    lsl.value = nv; setFill(lsl, true); if (lyricsOpen) lyrSeekGL?.sync(true);
  }
  const elTxt = fmtT(full ? t.d : pos), remTxt = '-' + fmtT(Math.max(0, full ? 0 : t.d - pos));
  $('#npelapsed').textContent = elTxt; $('#npremain').textContent = remTxt;
  if ($('#lyrelapsed')) $('#lyrelapsed').textContent = elTxt;
  if ($('#lyrremain')) $('#lyrremain').textContent = remTxt;
  $('#miniprog').style.setProperty('--p', (frac * 100).toFixed(2) + '%');
}

const dragging = new Set(), held = el => dragging.has(el);
document.addEventListener('pointerdown', e => { if (e.target.type === 'range') dragging.add(e.target); }, true);
const relDrag = () => dragging.clear();
document.addEventListener('pointerup', relDrag, true);
document.addEventListener('pointercancel', relDrag, true);
const setFill = (sl, snap = false) => {
  const mn = +sl.min || 0, mx = +sl.max || 100, p = mx > mn ? (sl.value - mn) / (mx - mn) * 100 : 0;
  sl.style.setProperty('--fill', p + '%');
  if (sl.classList.contains('eq-bipolar')) { sl.style.setProperty('--lo', Math.min(50, p) + '%'); sl.style.setProperty('--hi', Math.max(50, p) + '%'); }
  sliderWidgets.get(sl)?.sync(snap);
};
document.addEventListener('input', e => { if (e.target.type === 'range') setFill(e.target); });

let lastCurSig = '';
function markPlayingRows(force = false) {
  const curID = S.tr?.id || '', playing = S.s.state === 'playing', sig = `${curID}|${playing ? 1 : 0}`;
  if (!force && sig === lastCurSig) return; lastCurSig = sig;
  for (const r of activeRows) { r.classList.remove('is-cur'); r.querySelector('.rt')?.classList.remove('playing'); r.querySelector('.eqbars')?.classList.remove('on', 'live'); }
  activeRows = []; if (!curID) return;
  const root = activeViewEl || document;
  root.querySelectorAll(`.row[data-tid="${CSS.escape(curID)}"]`).forEach(r => { r.classList.add('is-cur'); r.querySelector('.rt')?.classList.add('playing'); const b = r.querySelector('.eqbars'); if (b) { b.classList.add('on'); b.classList.toggle('live', playing); } activeRows.push(r); });
}

/* ============ Controls ============ */
const control = (action, value, key) => {
  if (wsCmd('control', { action, value, key })) return Promise.resolve();
  return api('/api/control', { method: 'POST', body: JSON.stringify({ action, value, key }) }).catch(() => toast('Control failed'));
};
const playKey = (key, ids, label, ctx = null, catalog = null, shuffle = false) => {
  const m = meta(key);
  if (m && !shuffle) {
    const [pl, id] = splitK(key);
    S.tr = { id, pl, n: m.n, a: m.a || '', al: m.al || '', aa: m.aa || '', d: m.d || 0, g: m.g || '', fav: !!m.fav };
    S.s.state = 'playing'; S.s.pos = 0; posAnchorPos = 0; posAnchorAt = performance.now(); seekLock = Date.now() + 1400; playLock = Date.now() + 2000; trackLock = Date.now() + 4500;
    lastTrackKey = key; onTrackChange(); renderPlayer();
  } else if (shuffle) {
    S.s.shuffle = true; S.s.state = 'playing'; playLock = Date.now() + 2000; renderPlayer();
  }
  const body = ctx ? { key, label, ctx, shuffle } : { key, label, ids, catalog, shuffle };
  if (!catalog && wsCmd('play', body)) return Promise.resolve();
  return api('/api/play', { method: 'POST', body: JSON.stringify(body) }).catch(() => { trackLock = 0; playLock = 0; renderPlayer(); toast('Play failed'); });
};
const togglePlay = () => { playLock = Date.now() + 1100; S.s.state = S.s.state === 'playing' ? 'paused' : 'playing'; renderPlayIcons(); control('playpause'); };
const toggleShuffle = () => { S.s.shuffle = !S.s.shuffle; renderPlayer(); control('shuffle', S.s.shuffle ? 1 : 0); };
const toggleRepeat = () => { S.s.repeat = { off: 'all', all: 'one', one: 'off' }[S.s.repeat] ?? 'off'; renderPlayer(); control('repeat', { off: 0, one: 1, all: 2 }[S.s.repeat]); };
function skipTrack(dir) {
  if (dir < 0 && S.s.pos > 3.5) {
    S.s.pos = 0; posAnchorPos = 0; posAnchorAt = performance.now(); seekLock = Date.now() + 900;
    lyricsUserScrollUntil = 0; renderSeek(true);
    if (lyricsOpen) { const sc = $('#lyrscroll'); if (sc) sc.scrollTop = 0; updateLyricsFrame(true); }
    return control('previous');
  }
  S.s.pos = 0; posAnchorPos = 0; posAnchorAt = performance.now();
  lyricsUserScrollUntil = 0; lyricsLastIdx = -2;
  if (lyricsOpen) { const sc = $('#lyrscroll'); if (sc) { sc.classList.remove('user-scrolling'); sc.scrollTop = 0; } }
  trackLock = 0; seekLock = Date.now() + 600;
  renderSeek(true);
  control(dir > 0 ? 'next' : 'previous');
}

$('#minipp').onclick = e => { e.stopPropagation(); togglePlay(); };
$('#mininext').onclick = e => { e.stopPropagation(); skipTrack(1); };
$('#minibar').onclick = () => {
  const mb = $('#minibar');
  mb.classList.add('mini-expanding');
  setTimeout(() => { switchTab('now', 'rise'); mb.classList.remove('mini-expanding'); }, 75);
};
$('#nppp').onclick = togglePlay;
$('#npnext').onclick = () => skipTrack(1);
$('#npprev').onclick = () => skipTrack(-1);
$('#npshuffle').onclick = toggleShuffle;
$('#nprepeat').onclick = toggleRepeat;
function applyFavLocal(id, fav, newLibVer = '') {
  if (!id) return;
  if (lib.tracks[id]) lib.tracks[id].fav = !!fav;
  let favPl = lib.playlists.find(p => p.s || cleanPl(p.n).toLowerCase() === 'favorite songs');
  if (!favPl && fav) {
    favPl = { i: 'favorites', n: 'Favorite Songs', t: [], s: true, ca: false };
    lib.playlists.unshift(favPl);
  }
  if (favPl) {
    favPl.t = favPl.t.filter(x => x !== id);
    if (fav) favPl.t.unshift(id);
  }
  if (newLibVer) lib.ver = newLibVer;
  if (S.tr && S.tr.id === id) {
    S.tr.fav = !!fav;
    const fb = $('#npfav'); fb.innerHTML = IC.heart(!!fav); fb.classList.toggle('on', !!fav);
  }
  renderHome();
  if (nav.cat === 'playlists') renderCat('playlists');
  if (nav.detail?.kind === 'playlist' && favPl && nav.detail.p.i === favPl.i) {
    const keys = favPl.t.map(tid => `${favPl.i}|${tid}`);
    const dur = fmtDur(keys.reduce((s, k) => s + (meta(k)?.d || 0), 0));
    $('#detailcap').textContent = `${favPl.s ? 'Smart playlist' : 'Playlist'} · ${plural(keys.length, 'song')} · ${dur}`;
    renderDetailTracks(keys, false);
  }
}

$('#npfav').onclick = () => {
  if (!S.tr) return;
  const next = !S.tr.fav;
  applyFavLocal(S.tr.id, next);
  control('favorite', next ? 1 : 0);
};
$('#npmute').onclick = () => {
  if (streamOn) {
    localMute = !localMute; applyLocalStreamVol();
    renderPlayer();
    return;
  }
  S.s.mute = !S.s.mute; $('#npmute').innerHTML = IC.speaker(S.s.mute); $('#npmute').classList.toggle('muted', S.s.mute); control('mute', S.s.mute ? 1 : 0);
};
$('#npstreammute')?.addEventListener('click', () => {
  localMute = !localMute; applyLocalStreamVol(); renderPlayer();
});
$('#npvolup')?.addEventListener('click', () => {
  const cur = streamOn ? localVol : (S.s.vol || 0);
  const next = Math.min(100, Math.round(cur + 5));
  volLock = Date.now() + 900;
  const sl = $('#npvol'); if (sl) { sl.value = next; setFill(sl); volGL?.sync(); }
  if (streamOn) {
    localVol = next; localMute = false;
    try { localStorage.setItem('sonoris_local_vol', String(next)); } catch {}
    applyLocalStreamVol(); renderPlayer();
  } else {
    S.s.vol = next; S.s.mute = false; renderPlayer(); control('volume', next);
  }
});
$('#npmore').onclick = () => S.tr && openSheet({ dataset: { key: tkeyOf(S.tr) } });
$('#npeqpill').onclick = () => switchTab('eq');
$('#npsub').onclick = () => {
  if (!S.tr) return;
  const al = normStr(S.tr.al), aa = normStr(S.tr.aa || S.tr.a);
  const hit = libIdx.albumsAll.find(a => normStr(a.al) === al && (!aa || normStr(a.aa) === aa)) || libIdx.albumsAll.find(a => normStr(a.al) === al);
  const ar = !hit ? libIdx.artistsAll.find(x => normStr(x.n) === aa) : null;
  if (!hit && !ar) return;
  nav.cat = null; nav.prev = null; nav.fromSearch = false; switchTab('library');
  hit ? openAlbum(hit) : openArtist(ar);
};

// Focus Cover Mode Morph (Aspect-Locked Artwork FLIP + Smooth Info FLIP + Zero-Teleport Queue Drag)
let flipRAF = 0;
function setFocusMode(on, animate = true) {
  const sh = $('#nowshell'), qEl = $('#nowqueue'), art = $('#npartwrap'), info = $('.np-info'), tr = $('.now-transport');
  const already = sh.classList.contains('focus');
  if (already === !!on && !qEl.style.transform) return;
  if (!animate || matchMedia('(min-width: 860px)').matches || matchMedia('(prefers-reduced-motion: reduce)').matches) {
    sh.classList.toggle('focus', on); qEl.style.cssText = '';
    LiquidGL.resizeAll(); return;
  }
  const bArt = art?.getBoundingClientRect(), bInfo = info?.getBoundingClientRect(), bTr = tr?.getBoundingClientRect(), bQ = qEl?.getBoundingClientRect();
  qEl.style.transition = 'none'; qEl.style.transform = '';
  sh.classList.toggle('focus', on);
  const aArt = art?.getBoundingClientRect(), aInfo = info?.getBoundingClientRect(), aTr = tr?.getBoundingClientRect(), aQ = qEl?.getBoundingClientRect();
  const spring = 'cubic-bezier(.22, 1.04, .34, 1)';
  if (art && bArt && aArt && aArt.width) {
    const dx = (bArt.left + bArt.width * 0.5) - (aArt.left + aArt.width * 0.5);
    const dy = (bArt.top + bArt.height * 0.5) - (aArt.top + aArt.height * 0.5);
    const s = bArt.width / aArt.width;
    art.style.transition = 'none'; art.style.transformOrigin = 'center center';
    art.style.transform = `translate3d(${dx}px, ${dy}px, 0) scale(${s})`;
  }
  if (info && bInfo && aInfo) {
    const dy = bInfo.top - aInfo.top;
    info.style.transition = 'none';
    info.style.transform = `translate3d(0, ${dy}px, 0)`;
    info.style.opacity = '0.82';
  }
  if (tr && bTr && aTr) {
    const dy = bTr.top - aTr.top;
    tr.style.transition = 'none';
    tr.style.transform = `translate3d(0, ${dy}px, 0)`;
  }
  if (qEl && bQ && aQ) {
    const qDy = Math.max(-140, Math.min(140, bQ.top - aQ.top));
    qEl.style.opacity = '0.55';
    qEl.style.transform = on ? `translateX(-50%) translate3d(0, ${qDy}px, 0)` : `translate3d(0, ${qDy}px, 0)`;
  }
  void sh.offsetWidth;
  requestAnimationFrame(() => {
    if (art) { art.style.transition = `transform .30s ${spring}`; art.style.transform = ''; }
    if (info) { info.style.transition = `transform .30s ${spring}, opacity .20s ease`; info.style.transform = ''; info.style.opacity = ''; }
    if (tr) { tr.style.transition = `transform .30s ${spring}`; tr.style.transform = ''; }
    if (qEl) {
      qEl.style.transition = `transform .28s ${spring}, opacity .20s ease`;
      qEl.style.transform = on ? 'translateX(-50%)' : '';
      qEl.style.opacity = '1';
    }
    clearTimeout(flipRAF);
    flipRAF = setTimeout(() => {
      [art, info, tr, qEl].forEach(el => { if (el) { el.style.transition = ''; el.style.transform = ''; el.style.transformOrigin = ''; el.style.opacity = ''; } });
      LiquidGL.resizeAll();
    }, 340);
  });
}
$('#npartwrap').onclick = () => { if (!heroSwiped && matchMedia('(max-width: 859px)').matches) setFocusMode(!$('#nowshell').classList.contains('focus')); };
$('#npartwrap').addEventListener('keydown', e => { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); setFocusMode(!$('#nowshell').classList.contains('focus')); } });
(() => {
  const qEl = $('#nowqueue'), hEl = $('#nqhandle'), hdEl = $('.nq-head');
  let active = false, sy = 0, ly = 0, lt = 0, dy = 0, moved = false, startFocus = false;
  const start = e => {
    if (matchMedia('(min-width: 860px)').matches || e.target.closest('button:not(#nqhandle)')) return;
    active = true; moved = false; startFocus = $('#nowshell').classList.contains('focus');
    sy = ly = e.clientY; lt = performance.now(); dy = 0;
    qEl.style.transition = 'none';
    try { e.currentTarget.setPointerCapture(e.pointerId); } catch {}
  };
  const move = e => {
    if (!active) return;
    const now = performance.now();
    dy = e.clientY - sy; ly = e.clientY; lt = now;
    if (Math.abs(dy) > 6) moved = true;
    if (!moved) return;
    if (startFocus) {
      const pull = Math.min(0, dy);
      const damp = pull < -160 ? -160 + (pull + 160) * 0.28 : pull;
      const grow = 1 + Math.min(0.06, Math.abs(damp) / 1400);
      qEl.style.transform = `translateX(-50%) translate3d(0, ${damp}px, 0) scale(${grow})`;
    } else {
      const push = Math.max(0, dy);
      const damp = push > 200 ? 200 + (push - 200) * 0.3 : push;
      qEl.style.transform = `translate3d(0, ${damp}px, 0)`;
    }
  };
  const end = e => {
    if (!active) return;
    const dt = Math.max(16, performance.now() - lt), vy = (e.clientY - ly) / dt;
    active = false;
    if (!moved) {
      qEl.style.transition = ''; qEl.style.transform = '';
      if (e.currentTarget === hEl) setFocusMode(!startFocus);
      return;
    }
    if (!startFocus && (dy > 56 || vy > 0.32)) setFocusMode(true);
    else if (startFocus && (dy < -40 || vy < -0.30)) setFocusMode(false);
    else {
      qEl.style.transition = 'transform .34s cubic-bezier(.22, 1.16, .34, 1)';
      qEl.style.transform = startFocus ? 'translateX(-50%)' : '';
      setTimeout(() => { if (!active) { qEl.style.transition = ''; qEl.style.transform = ''; } }, 350);
    }
  };
  [hEl, hdEl].forEach(el => {
    el.addEventListener('pointerdown', start);
    el.addEventListener('pointermove', move);
    el.addEventListener('pointerup', end);
    el.addEventListener('pointercancel', end);
  });
})();

// Swipe entire Now Playing hero (artwork + title + artist text) left/right to skip track
let heroSwiped = false;
(() => {
  const hero = $('#nowhero'); if (!hero) return;
  let active = false, sx = 0, sy = 0, dx = 0, locked = 0;
  hero.addEventListener('pointerdown', e => {
    if (e.target.closest('button')) return;
    active = true; sx = e.clientX; sy = e.clientY; dx = 0; locked = 0; heroSwiped = false;
    hero.style.transition = 'none';
  });
  const mv = e => {
    if (!active) return;
    const mx = e.clientX - sx, my = e.clientY - sy;
    if (!locked) {
      if (Math.abs(mx) > 10 && Math.abs(mx) > Math.abs(my) * 1.2) locked = 1;
      else if (Math.abs(my) > 12) { active = false; hero.style.transition = ''; return; }
      else return;
    }
    dx = mx; heroSwiped = true;
    const d = Math.sign(dx) * Math.min(120, Math.abs(dx) * 0.56);
    hero.style.transform = `translate3d(${d}px, 0, 0)`;
    hero.style.opacity = String(Math.max(0.55, 1 - Math.abs(d) / 260));
  };
  const end = () => {
    if (!active) return;
    active = false;
    const trigger = locked === 1 && Math.abs(dx) > 46;
    if (trigger) {
      const dir = dx < 0 ? -1 : 1;
      hero.style.transition = 'transform .15s ease-in, opacity .13s ease-in';
      hero.style.transform = `translate3d(${dir * 64}px, 0, 0)`;
      hero.style.opacity = '0';
      setTimeout(() => {
        skipTrack(dir < 0 ? 1 : -1);
        hero.style.transition = 'none';
        hero.style.transform = `translate3d(${-dir * 38}px, 0, 0)`;
        void hero.offsetWidth;
        hero.style.transition = 'transform .32s cubic-bezier(.22, 1.08, .34, 1), opacity .24s ease-out';
        hero.style.transform = ''; hero.style.opacity = '';
        setTimeout(() => { heroSwiped = false; }, 120);
      }, 150);
    } else {
      hero.style.transition = 'transform .34s cubic-bezier(.22, 1.18, .34, 1), opacity .2s ease';
      hero.style.transform = ''; hero.style.opacity = '';
      setTimeout(() => { heroSwiped = false; }, 120);
    }
  };
  addEventListener('pointermove', mv);
  addEventListener('pointerup', end);
  addEventListener('pointercancel', end);
})();

$('#npseek').addEventListener('input', e => {
  scrubbing = true; seekLock = Date.now() + 1400;
  if (S.tr) { const p = (e.target.value / 1000) * S.tr.d; $('#npelapsed').textContent = fmtT(p); $('#npremain').textContent = '-' + fmtT(Math.max(0, S.tr.d - p)); }
});
$('#npseek').addEventListener('change', e => {
  seekLock = Date.now() + 1400;
  if (S.tr) { S.s.pos = (e.target.value / 1000) * S.tr.d; posAnchorPos = S.s.pos; posAnchorAt = performance.now(); control('seek', S.s.pos); renderSeek(true); if (lyricsOpen) updateLyricsFrame(true); }
  setTimeout(() => scrubbing = false, 450);
});
$('#lyrseek')?.addEventListener('input', e => {
  scrubbing = true; seekLock = Date.now() + 1400;
  if (S.tr) { const p = (e.target.value / 1000) * S.tr.d; if ($('#lyrelapsed')) $('#lyrelapsed').textContent = fmtT(p); if ($('#lyrremain')) $('#lyrremain').textContent = '-' + fmtT(Math.max(0, S.tr.d - p)); }
});
$('#lyrseek')?.addEventListener('change', e => {
  seekLock = Date.now() + 1400;
  if (S.tr) { S.s.pos = (e.target.value / 1000) * S.tr.d; posAnchorPos = S.s.pos; posAnchorAt = performance.now(); control('seek', S.s.pos); renderSeek(true); if (lyricsOpen) updateLyricsFrame(true); }
  setTimeout(() => scrubbing = false, 450);
});
let volT = 0;
$('#npvol').addEventListener('input', e => {
  const v = +e.target.value; volLock = Date.now() + 900;
  if (streamOn) {
    localVol = v; localMute = v === 0;
    try { localStorage.setItem('sonoris_local_vol', String(v)); } catch {}
    applyLocalStreamVol();
    $('#npmute').innerHTML = IC.speaker(localMute); $('#npmute').classList.toggle('muted', localMute);
    return;
  }
  S.s.vol = v; S.s.mute = v === 0;
  $('#npmute').innerHTML = IC.speaker(S.s.mute); $('#npmute').classList.toggle('muted', S.s.mute);
  if (Date.now() - volT > 24) { volT = Date.now(); control('volume', v); }
});
$('#npvol').addEventListener('change', e => {
  const v = +e.target.value;
  if (streamOn) { localVol = v; localMute = v === 0; applyLocalStreamVol(); return; }
  control('volume', v);
});

/* ============ Live-Shifting Queue (Drag Reorder + Swipe Actions) ============ */
let lastQSig = '', qDrag = false, qSuppressClick = false;
function renderQueue(force = false) {
  if (qDrag && !force) return;
  const q = S.q, list = $('#npqueue'), src = $('#qsource'), curK = tkeyOf(S.tr) || '';
  const upcoming = (q?.active && q.ids?.length)
    ? q.ids.map((k, qi) => ({ k, qi })).filter(x => x.qi > q.index).slice(0, 60)
    : [];
  const sig = `${curK}|${q?.label || ''}|${upcoming.map(x => `${x.qi}:${x.k}`).join(',')}`;
  if (!force && sig === lastQSig) return; lastQSig = sig;

  $('#qcount').textContent = upcoming.length;
  const qc = $('#qclear');
  if (qc) { qc.classList.toggle('is-empty', upcoming.length === 0); qc.tabIndex = upcoming.length === 0 ? -1 : 0; }
  const qSrcText = upcoming.length ? (q?.label ? `From ${q.label}` : 'Playing next') : '';
  src.textContent = qSrcText || '\u00A0';
  src.classList.toggle('is-empty', !qSrcText);
  const firstNext = upcoming[0] ? meta(upcoming[0].k) : null;
  $('#nqpeek').textContent = firstNext ? `Up next · ${firstNext.n}` : (upcoming.length ? `Up next (${upcoming.length})` : 'Queue empty');

  if (!upcoming.length) {
    list.innerHTML = `<div class="q-hint"><span>${curK ? 'Nothing queued after this song.' : 'Play a song, album, or playlist to build your queue.'}</span><button type="button" class="pill-btn tinted" id="qbrowse">Browse Library</button></div>`;
    return;
  }
  list.innerHTML = upcoming.map(({ k, qi }) => {
    const m = meta(k), [pl, id] = splitK(k), isCat = k.startsWith('cat|'), im = isCat ? esc(m?.art || '') : artURL(pl, id, 96);
    const cid = q?.cids?.[qi] || '';
    const metaHTML = m
      ? `<div class="rt">${esc(m.n)}</div><div class="rs">${esc(`${m.a}${m.al ? ' · ' + m.al : ''}`)}</div>`
      : `<div class="skel-line w70" style="margin-top:2px"></div><div class="skel-line w45" style="margin-top:6px"></div>`;
    return `<div class="qrow-wrap" data-qidx="${qi}" data-key="${esc(k)}" data-cid="${esc(cid)}">`
      + `<div class="qrow-acts"><span class="qrow-act left">Next</span><span class="qrow-act right">Remove</span></div>`
      + `<div class="qrow" data-key="${esc(k)}" data-tid="${esc(id)}" data-qidx="${qi}" data-cid="${esc(cid)}" data-inq="1">`
      + `${im ? `<img loading="lazy" src="${im}" alt="">` : THUMB}`
      + `<div class="rmeta">${metaHTML}</div>`
      + `<button type="button" class="qrow-rm" aria-label="Remove from queue">×</button>`
      + `<span class="grip" aria-label="Drag to reorder">${IC.grip}</span></div></div>`;
  }).join('');
}

$('#qclear').onclick = () => {
  const prevQ = S.q ? { ...S.q, ids: S.q.ids.slice(), cids: S.q.cids ? S.q.cids.slice() : undefined } : null;
  qLock = Date.now() + 700;
  S.q = S.q && S.tr ? { ...S.q, label: '', ids: [tkeyOf(S.tr)], cids: ['cur'], index: 0, active: true } : null;
  renderQueue(true);
  if (!wsCmd('queue', { action: 'clear' })) api('/api/queue/clear', { method: 'POST' }).catch(() => {});
  toast('Queue cleared', 4000, prevQ ? () => {
    qLock = Date.now() + 700;
    S.q = prevQ; renderQueue(true);
    const rest = prevQ.ids.slice(prevQ.index + 1);
    if (!wsCmd('queue', { action: 'restore', ids: rest, label: prevQ.label || '' })) {
      api('/api/queue/reorder', { method: 'POST', body: JSON.stringify({ action: 'restore', ids: rest, label: prevQ.label || '' }) }).catch(() => {});
    }
  } : null);
};
on($('#npqueue'), 'click', '#qbrowse', () => switchTab('library'));
on($('#npqueue'), 'click', '.qrow-rm', (e, b) => {
  e.stopPropagation();
  const w = b.closest('.qrow-wrap'); if (!w || !S.q?.ids) return;
  const qi = +w.dataset.qidx, k = w.dataset.key, cid = w.dataset.cid || undefined;
  qLock = Date.now() + 1000;
  w.classList.add('removing'); w.style.height = `${w.offsetHeight}px`; w.style.opacity = '0';
  requestAnimationFrame(() => { w.style.height = '0px'; });
  S.q.ids.splice(qi, 1); if (S.q.cids) S.q.cids.splice(qi, 1);
  if (!wsCmd('play', { key: k, mode: 'remove', cid })) api('/api/play', { method: 'POST', body: JSON.stringify({ key: k, mode: 'remove', cid }) }).catch(() => {});
  setTimeout(() => renderQueue(true), 220);
  toast('Removed from Up next');
});
on($('#npqueue'), 'click', '.qrow', (e, r) => {
  if (e.target.closest('.grip,.more,.qrow-rm') || qDrag || qSuppressClick) return;
  const k = r.dataset.key, qi = +r.dataset.qidx, cid = r.dataset.cid || undefined;
  if (!k) return;
  const m = meta(k);
  if (S.q?.active && Number.isInteger(qi) && S.q.ids?.[qi] === k) {
    S.q.index = qi;
    if (m) {
      const [pl, id] = splitK(k);
      S.tr = { id, pl, n: m.n, a: m.a || '', al: m.al || '', aa: m.aa || '', d: m.d || 0, g: m.g || '', fav: !!m.fav };
      S.s.state = 'playing'; S.s.pos = 0; posAnchorPos = 0; posAnchorAt = performance.now();
      playLock = Date.now() + 2000; trackLock = Date.now() + 4500; seekLock = Date.now() + 1400; qLock = Date.now() + 700;
      lastTrackKey = k; onTrackChange(); renderPlayer(); renderQueue(true);
    }
    if (!wsCmd('queue', { action: 'jump', index: qi, key: k, cid })) {
      api('/api/queue/reorder', { method: 'POST', body: JSON.stringify({ action: 'jump', index: qi, key: k, cid }) }).catch(() => {});
    }
    return;
  }
  playKey(k, S.q ? S.q.ids : [k], S.q?.label || '');
});

// Vertical live-shifting FLIP drag via grip (single-pointer lock, iOS Safari touchmove guard, Escape cancel)
$('#npqueue').addEventListener('pointerdown', e => {
  if (qDrag || (e.pointerType === 'mouse' && e.button !== 0)) return;
  const grip = e.target.closest('.grip'); if (!grip) return;
  e.preventDefault(); e.stopPropagation();
  const list = $('#npqueue'), wrap = grip.closest('.qrow-wrap'); if (!wrap) return;
  const wraps = [...list.querySelectorAll('.qrow-wrap')];
  const fromPos = wraps.indexOf(wrap);
  const fromIdx = +wrap.dataset.qidx;
  const rowH = wrap.getBoundingClientRect().height || 58;
  const pid = e.pointerId, sy = e.clientY;
  let toPos = fromPos, finished = false;
  qDrag = true; list.style.overflowY = 'hidden';
  document.body.classList.add('q-dragging');
  wrap.classList.add('dragging');
  try { grip.setPointerCapture(pid); } catch {}

  const blockTouch = ev => { if (ev.cancelable) ev.preventDefault(); };
  document.addEventListener('touchmove', blockTouch, { passive: false });

  const applyShifts = () => {
    wraps.forEach((w, i) => {
      if (i === fromPos) return;
      const r = w.querySelector('.qrow');
      let sh = 0;
      if (toPos > fromPos && i > fromPos && i <= toPos) sh = -rowH;
      else if (toPos < fromPos && i < fromPos && i >= toPos) sh = rowH;
      r.style.setProperty('--shift', `${sh}px`);
    });
  };
  const mv = ev => {
    if (ev.pointerId !== pid) return;
    const dy = ev.clientY - sy;
    wrap.querySelector('.qrow').style.setProperty('--dy', `${dy}px`);
    const next = Math.max(0, Math.min(wraps.length - 1, fromPos + Math.round(dy / rowH)));
    if (next !== toPos) { toPos = next; applyShifts(); }
  };
  const finish = commit => {
    if (finished) return;
    finished = true;
    removeEventListener('pointermove', mv);
    removeEventListener('pointerup', onUp);
    removeEventListener('pointercancel', onCancel);
    removeEventListener('keydown', onKey);
    grip.removeEventListener('lostpointercapture', onCancel);
    document.removeEventListener('touchmove', blockTouch);
    qDrag = false; list.style.overflowY = '';
    document.body.classList.remove('q-dragging');
    try { if (grip.hasPointerCapture(pid)) grip.releasePointerCapture(pid); } catch {}
    const doReorder = commit && toPos !== fromPos && S.q?.ids;
    const settleRow = wrap.querySelector('.qrow');
    const targetDy = doReorder ? (toPos - fromPos) * rowH : 0;
    if (settleRow) {
      wrap.classList.remove('dragging');
      settleRow.style.transition = 'transform .14s cubic-bezier(.22, 1, .36, 1), box-shadow .14s ease';
      settleRow.style.transform = `translate3d(0, ${targetDy}px, 0)`;
    }
    const finalize = () => {
      wraps.forEach(w => { const r = w.querySelector('.qrow'); r.style.transition = ''; r.style.transform = ''; r.style.removeProperty('--dy'); r.style.removeProperty('--shift'); });
      if (doReorder) {
        qSuppressClick = true; setTimeout(() => { qSuppressClick = false; }, 120);
        const dest = Math.max(0, Math.min(S.q.ids.length - 1, fromIdx + (toPos - fromPos)));
        const cid = S.q.cids?.[fromIdx];
        const [moved] = S.q.ids.splice(fromIdx, 1);
        if (moved !== undefined) {
          qLock = Date.now() + 900;
          S.q.ids.splice(dest, 0, moved);
          if (S.q.cids) { const [mc] = S.q.cids.splice(fromIdx, 1); if (mc !== undefined) S.q.cids.splice(dest, 0, mc); }
          const ref = toPos > fromPos ? wraps[toPos].nextSibling : wraps[toPos];
          if (wrap.parentElement === list) list.insertBefore(wrap, ref);
          [...list.querySelectorAll('.qrow-wrap')].forEach((el, idx) => { el.dataset.qidx = String(S.q.index + 1 + idx); });
          if (!wsCmd('queue', { from: fromIdx, to: dest, cid })) api('/api/queue/reorder', { method: 'POST', body: JSON.stringify({ from: fromIdx, to: dest, cid }) }).catch(() => {});
        }
      }
    };
    setTimeout(finalize, 145);
  };
  const onUp = ev => { if (ev.pointerId === pid) finish(true); };
  const onCancel = ev => { if (ev.pointerId === undefined || ev.pointerId === pid) finish(false); };
  const onKey = ev => { if (ev.key === 'Escape') { ev.preventDefault(); finish(false); } };
  addEventListener('pointermove', mv);
  addEventListener('pointerup', onUp);
  addEventListener('pointercancel', onCancel);
  addEventListener('keydown', onKey);
  grip.addEventListener('lostpointercapture', onCancel);
});

// Horizontal swipe on queue rows (touch + mouse): left = remove, right = move to Play next
(() => {
  const list = $('#npqueue');
  let wrap = null, row = null, sx = 0, sy = 0, dx = 0, axis = '';
  const start = (cx, cy, target) => {
    if (target.closest('.grip,.qrow-rm') || qDrag) return;
    wrap = target.closest('.qrow-wrap'); if (!wrap) return;
    row = wrap.querySelector('.qrow'); sx = cx; sy = cy; dx = 0; axis = '';
  };
  const move = (cx, cy) => {
    if (!wrap || qDrag) return;
    const mx = cx - sx, my = cy - sy;
    if (!axis && Math.hypot(mx, my) > 10) { axis = Math.abs(mx) > Math.abs(my) ? 'h' : 'v'; if (axis === 'h') wrap.classList.add('swiping'); }
    if (axis !== 'h') return;
    dx = Math.max(-110, Math.min(110, mx));
    wrap.classList.toggle('swiping-l', dx < -6);
    wrap.classList.toggle('swiping-r', dx > 6);
    row.style.setProperty('--sx', `${dx}px`);
  };
  const end = () => {
    if (!wrap) return;
    const w = wrap, r = row, k = w.dataset.key, qi = +w.dataset.qidx, cid = w.dataset.cid || undefined, d = dx, ax = axis;
    wrap = null; row = null; dx = 0; axis = '';
    if (ax === 'h' && S.q?.ids && d < -72) {
      qSuppressClick = true; setTimeout(() => { qSuppressClick = false; }, 180);
      qLock = Date.now() + 1000;
      w.classList.remove('swiping');
      w.classList.add('removing');
      r.style.setProperty('--sx', '-100%');
      w.style.height = `${w.offsetHeight}px`;
      requestAnimationFrame(() => { w.style.opacity = '0'; w.style.height = '0px'; });
      S.q.ids.splice(qi, 1); if (S.q.cids) S.q.cids.splice(qi, 1);
      if (!wsCmd('play', { key: k, mode: 'remove', cid })) api('/api/play', { method: 'POST', body: JSON.stringify({ key: k, mode: 'remove', cid }) }).catch(() => {});
      setTimeout(() => renderQueue(true), 230);
      toast('Removed from Up next');
      return;
    }
    w.classList.remove('swiping', 'swiping-l', 'swiping-r'); r.style.removeProperty('--sx');
    if (ax !== 'h' || !S.q?.ids) return;
    qSuppressClick = true; setTimeout(() => { qSuppressClick = false; }, 160);
    if (d > 72 && qi > S.q.index + 1) {
      qLock = Date.now() + 900;
      const to = S.q.index + 1;
      const [m] = S.q.ids.splice(qi, 1);
      if (m !== undefined) {
        S.q.ids.splice(to, 0, m);
        if (S.q.cids) { const [mc] = S.q.cids.splice(qi, 1); if (mc !== undefined) S.q.cids.splice(to, 0, mc); }
        renderQueue(true);
        if (!wsCmd('queue', { from: qi, to, cid })) api('/api/queue/reorder', { method: 'POST', body: JSON.stringify({ from: qi, to, cid }) }).catch(() => {});
        toast('Moved to play next');
      }
    }
  };
  list.addEventListener('pointerdown', e => start(e.clientX, e.clientY, e.target));
  list.addEventListener('pointermove', e => move(e.clientX, e.clientY));
  list.addEventListener('pointerup', end); list.addEventListener('pointercancel', end);
})();

/* ============ Action Sheet ============ */
let sheetRow = null, sheetCat = null, shCloseT = null, lpT = null;
function openSheet(row) {
  sheetRow = row; sheetCat = null;
  const k = row.dataset.key, m = meta(k), [, id] = splitK(k), isCur = k === tkeyOf(S.tr), fav = isCur ? !!S.tr.fav : !!m?.fav;
  $$('#sheet .sheet-btn').forEach(b => b.hidden = false);
  $('#sheetaddlib').hidden = true;
  if (isCur) {
    ['play', 'next', 'later'].forEach(a => { const b = $(`#sheet .sheet-btn[data-act="${a}"]`); if (b) b.hidden = true; });
    const alHit = m && libIdx.albumsAll.find(a => normStr(a.al) === normStr(m.al));
    const arHit = m && libIdx.artistsAll.find(a => normStr(a.n) === normStr(m.aa || m.a));
    $('#sheetgotoalb').hidden = !alHit;
    $('#sheetgotoart').hidden = !arHit;
  } else {
    $('#sheetgotoalb').hidden = true;
    $('#sheetgotoart').hidden = true;
  }
  $('#sheettitle').textContent = m?.n || 'Track'; $('#sheetsub').textContent = m ? `${m.a}${m.al ? ' · ' + m.al : ''}` : '';
  $('#sheetfavlab').textContent = fav ? 'Unfavorite' : 'Favorite'; $('#sheetfavlab').parentElement.dataset.favon = fav ? '1' : '';
  $('#sheetart').innerHTML = m ? `<img src="${k.startsWith('cat|') ? esc(m.art || '') : artURL(splitK(k)[0], id, 96)}" alt="">` : IC.note;
  $('#sheetremove').hidden = !row.dataset.inq; clearTimeout(shCloseT); $('#sheet').hidden = false; requestAnimationFrame(() => $('#sheet').classList.add('open'));
}
function openCatSheet(t) {
  if (!t) return; sheetRow = null; sheetCat = t;
  $('#sheettitle').textContent = t.n || 'Track'; $('#sheetsub').textContent = t.a ? `${t.a}${t.al ? ' · ' + t.al : ''}` : '';
  $('#sheetart').innerHTML = t.art ? `<img src="${esc(t.art)}" alt="">` : IC.note;
  $$('#sheet .sheet-btn').forEach(b => b.hidden = !['play', 'next', 'later', 'addlib'].includes(b.dataset.act));
  clearTimeout(shCloseT); $('#sheet').hidden = false; requestAnimationFrame(() => $('#sheet').classList.add('open'));
}
const closeSheet = () => { $('#sheet').classList.remove('open'); shCloseT = setTimeout(() => { $('#sheet').hidden = true; }, 220); sheetRow = null; sheetCat = null; };
$('#sheetcancel').onclick = closeSheet; $('.sheet-scrim').onclick = closeSheet;
on($('#sheetacts'), 'click', '.sheet-btn', (_, b) => {
  const row = sheetRow, k = row?.dataset.key, cat = sheetCat, act = b.dataset.act; closeSheet();
  if (cat) return runCatalog(act === 'addlib' ? 'add' : act, cat);
  if (!k) return;
  if (act === 'album' || act === 'artist') {
    const m = meta(k);
    if (!m) return;
    nav.cat = null; nav.prev = null; switchTab('library');
    if (act === 'album') { const hit = libIdx.albumsAll.find(a => normStr(a.al) === normStr(m.al)); if (hit) openAlbum(hit); }
    else { const hit = libIdx.artistsAll.find(a => normStr(a.n) === normStr(m.aa || m.a)); if (hit) openArtist(hit); }
    return;
  }
  if (act === 'play') return playKey(k, [k], '');
  if (act === 'fav') {
    const next = !b.dataset.favon, [, tid] = splitK(k);
    applyFavLocal(tid, next);
    control('favorite', next ? 1 : 0, k);
    return toast(next ? 'Added to Favorites' : 'Removed from Favorites');
  }
  const cid = row?.dataset.cid || undefined;
  if (!wsCmd('play', { key: k, mode: act, cid })) api('/api/play', { method: 'POST', body: JSON.stringify({ key: k, mode: act, cid }) }).catch(() => {});
  toast(act === 'next' ? 'Playing next' : act === 'later' ? 'Added to queue' : 'Removed');
});
function runCatalog(mode, cat) {
  toast(mode === 'play' ? 'Starting in Music…' : mode === 'add' ? 'Adding to library…' : 'Updating queue…');
  api('/api/catalog', { method: 'POST', body: JSON.stringify({ mode, track: cat }) }).then(r => {
    if (!r.ok) toast(r.error === 'accessibility_required' ? 'Allow Accessibility on Mac for Apple Music catalog control' : 'Action failed');
    else if (r.error === 'preview_fallback') toast('Playing preview (allow Accessibility for full songs)');
    else if (mode === 'add') toast('Added to library');
  }).catch(() => toast('Action failed'));
}
const openRowMenu = r => r.dataset.cat !== undefined ? openCatSheet(lastCat[+r.dataset.cat]) : openSheet(r);
document.addEventListener('click', e => { const b = e.target.closest('.more'); if (b) { e.stopPropagation(); const r = b.closest('.row[data-key],.row[data-cat],.qrow[data-key]'); if (r) openRowMenu(r); } });
document.addEventListener('contextmenu', e => { const r = e.target.closest('.row[data-key],.row[data-cat],.qrow[data-key]'); if (r) { e.preventDefault(); openRowMenu(r); } });
document.addEventListener('touchstart', e => { if (e.target.closest('.grip')) return; const r = e.target.closest('.row[data-key],.row[data-cat]'); clearTimeout(lpT); if (r) lpT = setTimeout(() => openRowMenu(r), 420); }, { passive: true });
document.addEventListener('touchmove', () => clearTimeout(lpT), { passive: true });
document.addEventListener('touchend', () => clearTimeout(lpT), { passive: true });

/* ============ Tab Bar, Sidebar & Navigation ============ */
const TABS = ['now', 'library', 'eq', 'settings'];
const TAB_META = [['now', 'Now', 'i-now'], ['library', 'Library', 'i-lib'], ['eq', 'EQ', 'i-eq'], ['settings', 'Settings', 'i-gear']];
let activeTab = 'now', nav = { cat: null, detail: null, prev: null };

const BRAND_SVG = `<svg class="sb-icon" viewBox="0 0 64 64" aria-hidden="true"><defs><linearGradient id="sblg" x1="0" y1="0" x2="1" y2="1"><stop offset="0%" stop-color="#18181f"/><stop offset="100%" stop-color="#0a0a0f"/></linearGradient><radialGradient id="sbrg" cx="50%" cy="62%" r="55%"><stop offset="0%" stop-color="#e83b4a" stop-opacity=".55"/><stop offset="100%" stop-color="#e83b4a" stop-opacity="0"/></radialGradient></defs><rect width="64" height="64" rx="15" fill="url(#sblg)"/><rect width="64" height="64" rx="15" fill="url(#sbrg)"/><g fill="#fff"><rect x="13" y="25" width="5" height="14" rx="2.5" opacity=".78"/><rect x="21" y="18" width="5" height="28" rx="2.5" opacity=".92"/><rect x="29.5" y="13" width="5" height="38" rx="2.5"/><rect x="38" y="18" width="5" height="28" rx="2.5" opacity=".92"/><rect x="46" y="25" width="5" height="14" rx="2.5" opacity=".78"/></g></svg>`;
function buildChrome() {
  const bar = $('#tabbar');
  if (!bar.querySelector('button[data-tab]')) {
    bar.innerHTML = `<canvas id="tabbar-gl" class="liquid-gl" aria-hidden="true"></canvas><div id="tab-lens"></div>` + TAB_META.map(([id, lab, ic], i) => `<button type="button" role="tab" aria-selected="${i === 0}" data-tab="${id}" class="${i === 0 ? 'on' : ''}">${svgIcon(ic, 21)}<span>${lab}</span></button>`).join('');
  }
  mountTabBar(bar);
  $('#sidebar').innerHTML = `<div class="sb-brand">${BRAND_SVG}<div><div class="sb-name">Sonoris</div><div class="sb-status" id="sbstatus">Connecting…</div></div></div>`
    + `<div class="sb-group">${TAB_META.map(([id, lab, ic], i) => `<button type="button" class="sb-item ${i === 0 ? 'on' : ''}" data-nav="${id}"><span class="sb-ic">${svgIcon(ic, 18)}</span><span>${id === 'eq' ? 'Equalizer' : (id === 'settings' ? 'Settings' : lab)}</span></button>`).join('')}</div>`
    + `<div class="sb-sep"></div><div class="sb-label">Browse</div><div class="sb-group">${CATS.map(c => `<button type="button" class="sb-item" data-cat="${c.id}"><span>${c.label}</span></button>`).join('')}</div>`;
  new ResizeObserver(() => positionTabLens(TABS.indexOf(activeTab), false)).observe($('#tabbar'));
}
function positionTabLens(idx, anim = true, dirtyFG = true) {
  const bar = $('#tabbar'), lens = $('#tab-lens'), btn = bar?.querySelectorAll('button')[idx];
  if (!btn?.offsetWidth) return;
  if (!anim) lens.style.transition = 'none';
  lens.style.width = btn.offsetWidth + 'px'; lens.style.transform = `translateX(${btn.offsetLeft - 4}px)`;
  if (!anim) requestAnimationFrame(() => { lens.style.transition = ''; });
  tabBarGL?.setTarget(btn.offsetLeft, btn.offsetWidth, anim, dirtyFG);
}
(() => {
  const bar = $('#tabbar'); let dr = false, sx = 0, lx = 0, lt = 0;
  const move = (cx, vx) => {
    const r = bar.getBoundingClientRect(), lw = (bar.querySelector('button')?.offsetWidth) || r.width / 4;
    const x = Math.max(4, Math.min(r.width - lw - 4, cx - r.left - lw / 2)), sp = Math.min(1, Math.abs(vx) * 0.4);
    bar.style.setProperty('--drag-x', `translateX(${x - 4}px)`);
    bar.style.setProperty('--drag-sx', (1.06 + sp * 0.12).toFixed(3));
    bar.style.setProperty('--drag-sy', (1.18 - sp * 0.06).toFixed(3));
    const hi = Math.floor(Math.max(0, Math.min(0.999, (cx - r.left) / r.width)) * 4);
    let ch = false;
    $$('#tabbar button').forEach((b, i) => { const on = i === hi; if (b.classList.contains('on') !== on) ch = true; b.classList.toggle('on', on); });
    tabBarGL?.setTarget(x, lw, true, ch);
  };
  const onMv = e => {
    if (!dr) return;
    const n = performance.now(), vx = (e.clientX - lx) / Math.max(8, n - lt);
    lx = e.clientX; lt = n;
    if (Math.abs(e.clientX - sx) > 4) bar.classList.add('dragging');
    move(e.clientX, vx);
  };
  const cleanup = () => {
    dr = false; bar.classList.remove('pressed', 'dragging');
    ['--drag-x', '--drag-sx', '--drag-sy'].forEach(p => bar.style.removeProperty(p));
    removeEventListener('pointermove', onMv); removeEventListener('pointerup', onUp); removeEventListener('pointercancel', onCancel);
    if (tabBarGL) { tabBarGL.dragging = false; tabBarGL.markDirty(); LiquidGL.kick(tabBarGL); }
  };
  const onUp = e => {
    if (!dr) return; cleanup();
    const r = bar.getBoundingClientRect();
    switchTab(TABS[Math.floor(Math.max(0, Math.min(0.999, (e.clientX - r.left) / r.width)) * 4)] || 'now');
  };
  const onCancel = () => {
    if (!dr) return; cleanup();
    $$('#tabbar button').forEach(b => b.classList.toggle('on', b.dataset.tab === activeTab));
    tabBarGL?.markDirty(); positionTabLens(TABS.indexOf(activeTab), true, true);
  };
  bar.addEventListener('pointerdown', e => {
    if (!e.target.closest('button[data-tab]')) return;
    dr = true; sx = lx = e.clientX; lt = performance.now();
    bar.classList.add('pressed');
    if (tabBarGL) { tabBarGL.dragging = true; tabBarGL.markDirty(); }
    addEventListener('pointermove', onMv); addEventListener('pointerup', onUp); addEventListener('pointercancel', onCancel);
    move(e.clientX, 0);
  });
  bar.addEventListener('touchmove', e => dr && e.preventDefault(), { passive: false });
})();

const syncSidebar = () => {
  $$('#sidebar .sb-item[data-nav]').forEach(b => b.classList.toggle('on', b.dataset.nav === activeTab && !(activeTab === 'library' && nav.cat)));
  $$('#sidebar .sb-item[data-cat]').forEach(b => b.classList.toggle('on', activeTab === 'library' && nav.cat === b.dataset.cat));
};
let viewAnimT = 0;
const VIEW_ANIM_CLS = ['v-push-in', 'v-push-out', 'v-pop-in', 'v-pop-out', 'v-tab-in', 'v-tab-out', 'v-rise-in'];
function showView(el, anim = 'none') {
  clearTimeout(viewAnimT);
  const prev = activeViewEl && activeViewEl !== el ? activeViewEl : null;
  $$('.view').forEach(v => {
    v.classList.remove(...VIEW_ANIM_CLS);
    if (v !== el && v !== prev) v.hidden = true;
  });
  activeViewEl = el;
  el.hidden = false;
  syncThemeColor();
  markPlayingRows(true);
  if (!prev || anim === 'none' || anim === 'tab' || matchMedia('(prefers-reduced-motion: reduce)').matches) {
    if (prev) prev.hidden = true;
    return;
  }
  const map = {
    push: ['v-push-in', 'v-push-out', 290],
    pop: ['v-pop-in', 'v-pop-out', 270],
    rise: ['v-rise-in', 'v-tab-out', 270],
  }[anim];
  if (!map) { prev.hidden = true; return; }
  const bar = $('#tabbar');
  if (anim === 'tab') bar?.classList.add('tab-switching');
  el.classList.add(map[0]); prev.classList.add(map[1]);
  viewAnimT = setTimeout(() => {
    el.classList.remove(...VIEW_ANIM_CLS);
    prev.classList.remove(...VIEW_ANIM_CLS);
    bar?.classList.remove('tab-switching');
    if (prev !== activeViewEl) prev.hidden = true;
  }, map[2]);
}
let tabDeferT = 0;
function switchTab(name, anim = 'tab') {
  clearTimeout(tabDeferT);
  const re = activeTab === name; activeTab = name;
  if (name !== 'now' && lyricsOpen) setLyricsOpen(false);
  if (name !== 'now' && djOpen) setDJOpen(false, false);
  $$('#tabbar button').forEach(b => { const on = b.dataset.tab === name; b.classList.toggle('on', on); b.setAttribute('aria-selected', on ? 'true' : 'false'); });
  positionTabLens(TABS.indexOf(name), true, !re);
  const tr = re ? 'none' : anim;
  if (name === 'now') showView($('#view-now'), tr);
  else if (name === 'library') {
    re && (nav.detail || nav.cat) ? (nav.detail = nav.cat = null, showView($('#view-library'), 'pop')) : re ? $('#libscroll').scrollTo({ top: 0, behavior: 'smooth' }) : nav.detail ? showView($('#view-detail'), tr) : nav.cat ? (showView($('#view-libcat'), tr), renderCat(nav.cat)) : showView($('#view-library'), tr);
  } else if (name === 'eq') {
    showView($('#view-eq'), tr);
    if (re) $('#view-eq .scroll').scrollTo({ top: 0, behavior: 'smooth' });
    else requestAnimationFrame(() => { if (eqState?.profiles?.length) renderEQ(); else loadEQ(); });
  } else {
    showView($('#view-settings'), tr);
    if (re) $('#view-settings .scroll').scrollTo({ top: 0, behavior: 'smooth' });
    else requestAnimationFrame(() => {
      renderSettings();
      if (Date.now() - lastDevicesAt > 15000) loadDevices();
      if (Date.now() - lastAirPlayAt > 15000) loadAirPlay();
      lazyPing();
    });
  }
  syncMiniBar(); syncSidebar();
  requestAnimationFrame(() => LiquidGL.resizeUninit());
}
on($('#sidebar'), 'click', '.sb-item[data-nav]', (_, b) => { b.blur(); switchTab(b.dataset.nav); });
on($('#sidebar'), 'click', '.sb-item[data-cat]', (_, b) => { b.blur(); activeTab = 'library'; nav.prev = null; $$('#tabbar button').forEach(x => x.classList.toggle('on', x.dataset.tab === 'library')); openCategory(b.dataset.cat); syncMiniBar(); });
function openCategory(c) { nav.cat = c; nav.detail = null; nav.prev = null; $('#cattitle').textContent = CATS.find(x => x.id === c)?.label || c; renderCat(c); showView($('#view-libcat'), 'push'); $('#catscroll').scrollTop = 0; syncSidebar(); }
$('#catback').onclick = () => { nav.cat = nav.detail = nav.prev = null; showView($('#view-library'), 'pop'); syncSidebar(); };
function openDetail(kind, p, nested = false, prevTitle = '', anim = 'push') {
  nav.prev = (nested && nav.detail) ? { ...nav.detail, title: prevTitle || $('#detailtitle').textContent } : (nested ? nav.prev : null); nav.detail = { kind, p };
  $('#detailbacklabel').textContent = nav.prev ? (nav.prev.title || 'Back').slice(0, 18) : (nav.cat ? CATS.find(x => x.id === nav.cat)?.label : 'Library');
  $('.detail-hero')?.classList.toggle('is-artist', kind === 'artist');
  showView($('#view-detail'), anim); $('#detailscroll').scrollTop = 0; $('#detailnavtitle').classList.remove('show');
}
$('#detailback').onclick = () => {
  if (nav.prev) { const pr = nav.prev; nav.prev = null; return pr.kind === 'artist' ? openArtist(pr.p, false, 'pop') : (pr.kind === 'album' ? openAlbum(pr.p, false, 'pop') : openPlaylist(pr.p, 'pop')); }
  nav.detail = null; showView(nav.cat ? $('#view-libcat') : $('#view-library'), 'pop'); syncSidebar();
};
// iOS left-edge swipe-back gesture for Category & Detail views
(() => {
  let sx = 0, sy = 0, edge = false;
  document.addEventListener('touchstart', e => {
    const t = e.touches[0];
    edge = t && t.clientX < 26 && (activeViewEl === $('#view-detail') || activeViewEl === $('#view-libcat'));
    if (edge) { sx = t.clientX; sy = t.clientY; }
  }, { passive: true });
  document.addEventListener('touchend', e => {
    if (!edge) return; edge = false;
    const t = e.changedTouches[0]; if (!t) return;
    if (t.clientX - sx > 68 && Math.abs(t.clientY - sy) < 60) {
      if (activeViewEl === $('#view-detail')) $('#detailback').click();
      else if (activeViewEl === $('#view-libcat')) $('#catback').click();
    }
  }, { passive: true });
})();
$('#detailscroll').addEventListener('scroll', () => $('#detailnavtitle').classList.toggle('show', $('#detailtitle').getBoundingClientRect().bottom < 68), { passive: true });

/* ============ Home Layout Editor ============ */
const DEF_HOME = [
  { id: 'categories', label: 'Categories', visible: true },
  { id: 'playlists', label: 'Playlists', visible: true },
  { id: 'recent', label: 'Recently added', visible: true },
  { id: 'artists', label: 'Artists', visible: true },
  { id: 'favorites', label: 'Favorites', visible: true },
];
let homeLayout = (() => {
  try {
    const sv = JSON.parse(localStorage.getItem('sonoris_home_layout_v2') || 'null');
    if (Array.isArray(sv) && sv.length) {
      const m = new Map(sv.map(x => [x.id, x]));
      return DEF_HOME.map(d => m.has(d.id) ? { ...d, visible: !!m.get(d.id).visible } : d)
        .sort((a, b) => (sv.findIndex(x => x.id === a.id) + 1 || 99) - (sv.findIndex(x => x.id === b.id) + 1 || 99));
    }
  } catch {}
  return DEF_HOME.map(x => ({ ...x }));
})();
const saveHome = () => { localStorage.setItem('sonoris_home_layout_v2', JSON.stringify(homeLayout.map(x => ({ id: x.id, visible: x.visible })))); renderHome(); renderHomeEd(); };
const renderHomeEd = () => {
  $('#homeeditor').innerHTML = homeLayout.map((s, i) => `<div class="he-row" data-idx="${i}"><div class="he-move"><button type="button" data-dir="-1" ${i === 0 ? 'disabled' : ''}>↑</button><button type="button" data-dir="1" ${i === homeLayout.length - 1 ? 'disabled' : ''}>↓</button></div><span class="he-name">${esc(s.label)}</span><label class="ui-switch"><input type="checkbox" ${s.visible ? 'checked' : ''} data-sec="${esc(s.id)}"><span class="ui-switch-track"><span class="ui-switch-thumb"></span></span><canvas class="liquid-gl ui-switch-gl" aria-hidden="true"></canvas></label></div>`).join('');
  $$('#homeeditor .ui-switch').forEach(mountSwitch);
};
on($('#homeeditor'), 'change', 'input[type=checkbox]', (_, cb) => { const x = homeLayout.find(i => i.id === cb.dataset.sec); if (x) { x.visible = cb.checked; saveHome(); } });
on($('#homeeditor'), 'click', '.he-move button', (_, b) => {
  const i = +b.closest('.he-row').dataset.idx, nx = i + +b.dataset.dir;
  if (nx < 0 || nx >= homeLayout.length) return;
  homeLayout.splice(nx, 0, homeLayout.splice(i, 1)[0]); saveHome();
});
const homeDlg = $('#homemodal'), renDlg = $('#renamemodal'), apDlg = $('#airplaymodal');
[homeDlg, renDlg, apDlg].forEach(bindDialog);
$('#libedit').onclick = $('#openhomeedit').onclick = () => { renderHomeEd(); homeDlg.showModal(); requestAnimationFrame(() => LiquidGL.resizeAll()); };
$('#homedone').onclick = () => homeDlg.close();

/* ============ Library Index & Rendering ============ */
function buildLibIndex() {
  const libSet = new Set(lib.library);
  const all = Object.keys(lib.tracks).filter(id => !ghost(lib.tracks[id]));
  const inLib = lib.library.length ? lib.library.filter(id => lib.tracks[id] && !ghost(lib.tracks[id])) : all;
  const grpAlb = ids => {
    const mp = new Map();
    for (const id of ids) {
      const m = lib.tracks[id]; if (!m) continue;
      const single = !m.al, art = m.c ? 'Various Artists' : (m.aa || m.a || 'Unknown Artist');
      const ak = single ? `s|${normStr(m.n)}|${normStr(art)}` : `${normStr(m.al)}|${normStr(art)}`;
      if (!mp.has(ak)) mp.set(ak, { al: single ? (m.n || 'Unknown') : m.al, aa: art, y: m.y || 0, da: 0, keys: [] });
      const c = mp.get(ak); if ((m.da || 0) > c.da) c.da = m.da; c.keys.push(`library|${id}`);
    }
    return [...mp.values()].sort((a, b) => a.aa.localeCompare(b.aa) || a.y - b.y);
  };
  const grpArt = ids => {
    const mp = new Map();
    for (const id of ids) {
      const m = lib.tracks[id], nm = m?.aa || m?.a; if (!nm) continue;
      const nk = normStr(nm) || nm.toLowerCase();
      if (!mp.has(nk)) mp.set(nk, { n: nm, keys: [] });
      mp.get(nk).keys.push(`library|${id}`);
    }
    return [...mp.values()].sort((a, b) => a.n.localeCompare(b.n));
  };
  const byNA = new Map(), byN = new Map();
  for (const id of all) {
    const m = lib.tracks[id], nn = normStr(m.n), k = (libSet.has(id) ? 'library|' : 'pl|') + id;
    if (!byNA.has(nn + '|' + normArtist(m.a))) byNA.set(nn + '|' + normArtist(m.a), k);
    if (nn) { if (!byN.has(nn)) byN.set(nn, []); byN.get(nn).push(k); }
  }
  const albumsLib = grpAlb(inLib), albumsAll = grpAlb(all);
  libIdx = { all: all.map(id => `library|${id}`), lib: inLib.map(id => `library|${id}`), albumsLib, albumsAll, artistsLib: grpArt(inLib), artistsAll: grpArt(all), recent: albumsLib.filter(a => a.da > 0).sort((a, b) => b.da - a.da).slice(0, 8), byNameArtist: byNA, byName: byN };
}

let libFetching = false;
function decodeLibraryPayload(d) {
  if (!d) return null;
  if (d.v === 2 && Array.isArray(d.t)) {
    const s = Array.isArray(d.s) ? d.s : [];
    const tracks = {};
    for (let i = 0; i < d.t.length; i++) {
      const r = d.t[i], fl = r[11] | 0;
      tracks[r[0]] = { i: r[0], n: r[1], a: s[r[2]] || '', al: s[r[3]] || '', aa: s[r[4]] || '', d: r[5] || 0, tn: r[6] || 0, dn: r[7] || 1, y: r[8] || 0, g: s[r[9]] || '', da: r[10] || 0, c: !!(fl & 1), fav: !!(fl & 2) };
    }
    const playlists = Array.isArray(d.p) ? d.p.map(p => ({ i: p[0], n: p[1], t: p[2] || [], s: !!((p[3] | 0) & 1), ca: !!((p[3] | 0) & 2) })) : [];
    return { tracks, library: d.l || [], playlists, ver: d.ver || '' };
  }
  if (d.tracks) return { tracks: d.tracks, library: d.library || [], playlists: d.playlists || [], ver: d.ver || '' };
  return null;
}
function hydrateCachedLibrary() {
  if (lib.loaded) return true;
  try {
    const raw = localStorage.getItem('sonoris_lib_v3') || localStorage.getItem('sonoris_lib_v2');
    const c = decodeLibraryPayload(JSON.parse(raw || 'null'));
    if (c?.tracks) {
      Object.assign(lib, { ...c, loaded: true });
      buildLibIndex(); renderHome(); return true;
    }
  } catch {}
  return false;
}
async function loadLibrary(force = false, knownVer = '') {
  if (!hydrateCachedLibrary()) {
    $('#libsections').innerHTML = `<div class="album-grid">${'<div class="album-cell"><div class="skel-art"></div><div class="skel-line w70"></div><div class="skel-line w45"></div></div>'.repeat(4)}</div>`;
  }
  if (!force && knownVer && lib.loaded && lib.ver === knownVer) return;
  if (libFetching && !force) return;
  libFetching = true;
  try {
    const d = await api('/api/library' + (force ? '?r=1' : ''));
    const dec = decodeLibraryPayload(d);
    if (dec) {
      Object.assign(lib, { ...dec, ver: dec.ver || knownVer, loaded: true });
      buildLibIndex();
      try {
        if (Object.keys(lib.tracks).length < 6000) {
          localStorage.setItem('sonoris_lib_v3', JSON.stringify(d));
          localStorage.removeItem('sonoris_lib_v2');
        }
      } catch {}
    }
  } catch (e) { if (!lib.loaded && e?.message !== '401') toast('Could not load library'); }
  finally { libFetching = false; }
  renderHome(); renderQueue(true); if (nav.cat) renderCat(nav.cat); if (!$('#view-settings').hidden) renderSettings();
  if (nav.detail?.kind === 'playlist') {
    const updated = lib.playlists.find(p => p.i === nav.detail.p.i);
    if (updated) {
      nav.detail.p = updated;
      const keys = updated.t.map(tid => `${updated.i}|${tid}`);
      renderDetailTracks(keys, false);
    }
  }
}
$('#setrefreshlib').onclick = () => { toast('Syncing library…'); loadLibrary(true); };

const songRow = k => {
  const [pl, id] = splitK(k), m = lib.tracks[id]; if (!m) return '';
  return `<div class="row" data-key="${esc(k)}" data-tid="${esc(id)}"><span class="art-slot"><img loading="lazy" decoding="async" src="${artURL(pl, id, 96)}" alt="">${IC.eqbars}</span><div class="rmeta"><div class="rt">${esc(m.n)}</div><div class="rs">${esc(m.a)}${m.al ? ' · ' + esc(m.al) : ''}</div></div><div class="rend">${fmtT(m.d)}</div>${MOREBTN}</div>`;
};
const albCell = (a, i, cls = 'album-cell') => {
  const [pl, id] = splitK(a.keys[0]);
  return `<div class="${cls}" data-i="${i}"><img loading="lazy" src="${artURL(pl, id, 300)}" alt=""><div class="at">${esc(a.al)}</div><div class="aa">${esc(a.aa)}</div></div>`;
};
const plArt = (p, sz = 96) => {
  if (p.ca) return `<img loading="lazy" src="${artURL(p.i, '__playlist__', sz)}" alt="">`;
  const mKeys = [], seen = new Set();
  for (const id of p.t) {
    const m = lib.tracks[id]; if (!m) continue;
    const s = normStr(m.al) || id; if (seen.has(s)) continue; seen.add(s); mKeys.push(`${p.i}|${id}`); if (mKeys.length === 4) break;
  }
  if (mKeys.length >= 4) return `<span class="mosaic">${mKeys.map(mk => { const [pl, id] = splitK(mk); return `<img loading="lazy" src="${artURL(pl, id, Math.min(sz, 160))}" alt="">`; }).join('')}</span>`;
  return p.t[0] ? `<img loading="lazy" src="${artURL(p.i, p.t[0], sz)}" alt="">` : THUMB;
};

let favKeys = [];
function renderHome() {
  const has = Object.keys(lib.tracks).length > 0;
  $('#lib-empty').hidden = !(lib.loaded && !has);
  if ($('#libedit')) $('#libedit').hidden = lib.loaded && !has;
  if (!lib.loaded && !has) return;
  const favPl = lib.playlists.find(p => p.n.toLowerCase().includes('favorite'));
  favKeys = favPl ? favPl.t.slice(0, 12).map(id => `${favPl.i}|${id}`) : [];
  let html = '';
  for (const s of homeLayout) {
    if (!s.visible) continue;
    if (s.id === 'categories') html += `<div class="catstrip">${CATS.map(c => `<button type="button" class="catpill" data-c="${c.id}">${svgIcon(c.ic, 18)}<span>${c.label}</span></button>`).join('')}</div>`;
    else if (s.id === 'playlists' && lib.playlists.length) html += `<div class="sechead">Playlists</div><div class="h-strip" id="lib-playlists">${lib.playlists.slice(0, 12).map((p, i) => `<div class="h-card" data-pl="${i}">${plArt(p, 300)}<div class="at">${esc(cleanPl(p.n))}</div><div class="aa">${plural(p.t.length, 'song')}</div></div>`).join('')}</div>`;
    else if (s.id === 'recent' && libIdx.recent.length) html += `<div class="sechead">Recently added</div><div class="album-grid" id="lib-recent">${libIdx.recent.map((a, i) => albCell(a, i)).join('')}</div>`;
    else if (s.id === 'artists' && libIdx.artistsLib.length) html += `<div class="sechead">Artists</div><div class="h-strip" id="lib-artists">${libIdx.artistsLib.slice(0, 16).map((a, i) => { const [pl, id] = splitK(a.keys[0]); return `<div class="h-card is-artist" data-art="${i}"><img loading="lazy" src="${artURL(pl, id, 300)}" alt=""><div class="at">${esc(a.n)}</div></div>`; }).join('')}</div>`;
    else if (s.id === 'favorites' && favKeys.length) html += `<div class="sechead">Favorites <button type="button" class="glass-pill-btn sm" id="playallfav">Play</button></div><div class="h-strip" id="lib-favstrip">${favKeys.map(k => { const [pl, id] = splitK(k), m = lib.tracks[id]; return m ? `<div class="h-card" data-key="${esc(k)}"><img loading="lazy" src="${artURL(pl, id, 300)}" alt=""><div class="at">${esc(m.n)}</div><div class="aa">${esc(m.a)}</div></div>` : ''; }).join('')}</div>`;
  }
  $('#libsections').innerHTML = html; markPlayingRows(true);
}
on($('#libsections'), 'click', '.catpill', (_, r) => openCategory(r.dataset.c));
on($('#libsections'), 'click', '#lib-playlists .h-card', (_, c) => openPlaylist(lib.playlists[+c.dataset.pl]));
on($('#libsections'), 'click', '#lib-recent .album-cell', (_, c) => openAlbum(libIdx.recent[+c.dataset.i]));
on($('#libsections'), 'click', '#lib-artists .h-card', (_, c) => openArtist(libIdx.artistsLib[+c.dataset.art]));
on($('#libsections'), 'click', '#lib-favstrip .h-card', (_, c) => playKey(c.dataset.key, favKeys, 'Favorites'));
on($('#libsections'), 'click', '#playallfav', () => favKeys.length && playKey(favKeys[0], favKeys, 'Favorites'));

const scopeHTML = lab => `<div class="scope-wrap"><span class="secsub">${esc(lab)}</span><div class="seg scope-seg" role="radiogroup" aria-label="Library scope"><canvas class="liquid-gl seg-gl" aria-hidden="true"></canvas><div class="seg-thumb"></div><button type="button" role="radio" aria-checked="false" data-scope="library">Library</button><button type="button" role="radio" aria-checked="false" data-scope="all">All songs</button></div></div>`;
let songObs = null, catSongs = [];
function renderCat(c) {
  songObs?.disconnect(); const el = $('#catcontent');
  if (c === 'playlists') {
    el.innerHTML = `<div class="rows flat-list">${lib.playlists.map((p, i) => `<div class="row" data-pl="${i}">${plArt(p)}<div class="rmeta"><div class="rt">${esc(cleanPl(p.n))}${p.s ? '<span class="pl-badge">Smart</span>' : ''}</div><div class="rs">${plural(p.t.length, 'song')}</div></div><div class="rchev">${IC.chev}</div></div>`).join('')}</div>`;
  } else if (c === 'artists') {
    lastArtists = libScope === 'all' ? libIdx.artistsAll : libIdx.artistsLib;
    el.innerHTML = scopeHTML(plural(lastArtists.length, 'artist')) + `<div class="rows flat-list">${lastArtists.map((a, i) => { const [pl, id] = splitK(a.keys[0]); return `<div class="row" data-art="${i}"><img loading="lazy" src="${artURL(pl, id, 96)}" alt=""><div class="rmeta"><div class="rt">${esc(a.n)}</div><div class="rs">${plural(a.keys.length, 'song')}</div></div><div class="rchev">${IC.chev}</div></div>`; }).join('')}</div>`;
  } else if (c === 'albums') {
    lastAlbums = libScope === 'all' ? libIdx.albumsAll : libIdx.albumsLib;
    el.innerHTML = scopeHTML(plural(lastAlbums.length, 'album')) + `<div class="album-grid">${lastAlbums.map((a, i) => albCell(a, i)).join('')}</div>`;
  } else {
    catSongs = (libScope === 'all' ? libIdx.all : libIdx.lib).slice().sort((a, b) => (meta(a)?.n || '').localeCompare(meta(b)?.n || ''));
    el.innerHTML = scopeHTML(plural(catSongs.length, 'song')) + (catSongs.length ? `<div class="rows flat-list" id="songlist">${catSongs.slice(0, 80).map(songRow).join('')}</div><div id="songsent"></div>` : '<div class="empty">No songs in this view.</div>');
    let off = 80;
    if (off < catSongs.length) {
      songObs = new IntersectionObserver(es => {
        if (!es[0].isIntersecting) return;
        $('#songlist')?.insertAdjacentHTML('beforeend', catSongs.slice(off, off + 80).map(songRow).join(''));
        off += 80; if (off >= catSongs.length) songObs.disconnect(); markPlayingRows(true);
      }, { root: $('#catscroll'), rootMargin: '260px' });
      songObs.observe($('#songsent'));
    }
  }
  const seg = el.querySelector('.scope-seg');
  if (seg) {
    mountSeg(seg, b => { libScope = b.dataset.scope; localStorage.setItem('sonoris_lib_scope', libScope); $('#catscroll').scrollTop = 0; renderCat(nav.cat); });
    requestAnimationFrame(() => { syncSeg(seg, libScope, 'scope'); LiquidGL.resizeAll(); });
  }
  markPlayingRows(true);
}
on($('#catcontent'), 'click', '.scope-seg button', (_, b) => { libScope = b.dataset.scope; localStorage.setItem('sonoris_lib_scope', libScope); $('#catscroll').scrollTop = 0; renderCat(nav.cat); });
on($('#catcontent'), 'click', '.row[data-pl]', (_, r) => openPlaylist(lib.playlists[+r.dataset.pl]));
on($('#catcontent'), 'click', '.row[data-art]', (_, r) => openArtist(lastArtists[+r.dataset.art]));
on($('#catcontent'), 'click', '.album-cell', (_, c) => openAlbum(lastAlbums[+c.dataset.i]));
on($('#catcontent'), 'click', '#songlist .row[data-key]', (e, r) => {
  if (e.target.closest('.more')) return;
  const hasQ = !!(S.q?.active && S.q.ids?.length > (S.q.index || 0) + 1);
  if (hasQ) playKey(r.dataset.key, [r.dataset.key], '');
  else playKey(r.dataset.key, [], 'Songs', 'library');
});

let detailKeys = [], detailCtx = null, detailAlbums = [];
function heroSetup(title, sub, cap, artKey, onSub = null, mosaic = null) {
  const box = $('.hero-art'); box.querySelector('.mosaic-hero')?.remove();
  const da = $('#detailart'); resetImg(da);
  if (mosaic?.length >= 4) {
    da.style.display = 'none';
    const [mp, mi] = splitK(mosaic[0]); $('#detailglow').style.backgroundImage = `url("${artURL(mp, mi, 300)}")`;
    const g = document.createElement('div'); g.className = 'mosaic-hero';
    g.innerHTML = mosaic.slice(0, 4).map(mk => { const [pl, id] = splitK(mk); return `<img src="${artURL(pl, id, 300)}" alt="">`; }).join('');
    box.insertBefore(g, da);
  } else if (artKey) { const [pl, id] = splitK(artKey); da.src = artURL(pl, id, 300); $('#detailglow').style.backgroundImage = `url("${artURL(pl, id, 300)}")`; }
  else { da.src = ''; $('#detailglow').style.backgroundImage = ''; }
  $('#detailtitle').textContent = title; $('#detailnavtitle').textContent = title;
  const subEl = $('#detailsub');
  if (onSub) { subEl.hidden = false; subEl.disabled = false; subEl.textContent = sub; subEl.onclick = onSub; $('#detailcap').textContent = cap; }
  else { subEl.hidden = true; subEl.disabled = true; subEl.onclick = null; $('#detailcap').textContent = sub ? `${sub} · ${cap}` : cap; }
}
function renderDetailTracks(keys, numbered, albumArtist = '') {
  detailKeys = keys;
  const aaNorm = normStr(albumArtist);
  $('#detailbody').innerHTML = `<div class="rows flat-list ${numbered ? 'numbered' : ''}">${keys.map((k, i) => {
    const [pl, id] = splitK(k), m = lib.tracks[id];
    const left = numbered ? `<div class="num">${m?.tn || i + 1}${IC.eqbars}</div>` : `<span class="art-slot"><img loading="lazy" src="${artURL(pl, id, 96)}" alt="">${IC.eqbars}</span>`;
    const subTxt = numbered && m
      ? (aaNorm && normStr(m.a) === aaNorm ? (m.dn > 1 ? `Disc ${m.dn}` : '') : `${m.a}${m.dn > 1 ? ' · Disc ' + m.dn : ''}`)
      : (m ? `${m.a} · ${m.al}` : '');
    return `<div class="${numbered ? 'row noart' : 'row'}" data-key="${esc(k)}" data-tid="${esc(id)}">${left}<div class="rmeta"><div class="rt">${esc(m?.n || 'Track')}</div>${subTxt ? `<div class="rs">${esc(subTxt)}</div>` : ''}</div><div class="rend">${fmtT(m?.d || 0)}</div>${MOREBTN}</div>`;
  }).join('')}</div>`;
  markPlayingRows(true);
}
function openAlbum(a, nested = false, anim = 'push') {
  const prevTitle = $('#detailtitle').textContent;
  const keys = a.keys.slice().sort((x, y) => { const A = meta(x), B = meta(y); return (A?.dn - B?.dn) || (A?.tn - B?.tn); });
  const ar = libIdx.artistsAll.find(x => x.n.toLowerCase() === (a.aa || '').toLowerCase());
  heroSetup(a.al, a.aa, `${a.y ? a.y + ' · ' : ''}${plural(keys.length, 'song')} · ${keys.length === 1 ? fmtT(meta(keys[0])?.d || 0) : fmtDur(keys.reduce((s, k) => s + (meta(k)?.d || 0), 0))}`, keys[0], ar ? () => openArtist(ar, true) : null);
  detailCtx = null; $('#detailplay').onclick = () => keys.length && playKey(keys[0], keys, a.al);
  $('#detailshuffle').onclick = () => { if (!keys.length) return; playKey(keys[0], keys, a.al, null, null, true); };
  openDetail('album', a, nested, prevTitle, anim); renderDetailTracks(keys, true, a.aa || '');
}
function openPlaylist(p, anim = 'push') {
  const prevTitle = $('#detailtitle').textContent;
  const keys = p.t.map(id => `${p.i}|${id}`), nm = cleanPl(p.n), dur = fmtDur(keys.reduce((s, k) => s + (meta(k)?.d || 0), 0));
  const mKeys = p.ca ? null : (() => { const s = new Set(), out = []; for (const id of p.t) { const m = lib.tracks[id]; if (!m) continue; const sig = normStr(m.al) || id; if (!s.has(sig)) { s.add(sig); out.push(`${p.i}|${id}`); if (out.length === 4) break; } } return out; })();
  heroSetup(nm, p.s ? 'Smart playlist' : 'Playlist', `${plural(keys.length, 'song')} · ${dur}`, p.ca ? `${p.i}|__playlist__` : keys[0], null, mKeys);
  detailCtx = `pl:${p.i}`; $('#detailplay').onclick = () => keys.length && playKey(keys[0], [], nm, detailCtx);
  $('#detailshuffle').onclick = () => { if (!keys.length) return; playKey(keys[0], [], nm, `pl:${p.i}:shuffle`, null, true); };
  openDetail('playlist', p, false, prevTitle, anim); renderDetailTracks(keys, false);
}
function openArtist(a, nested = false, anim = 'push') {
  const prevTitle = $('#detailtitle').textContent;
  const mp = new Map();
  for (const k of a.keys) { const m = meta(k); if (ghost(m)) continue; const ak = (m.al || '?') + '|' + (m.aa || m.a || '?'); if (!mp.has(ak)) mp.set(ak, { al: m.al || m.n, aa: m.aa || m.a, y: m.y || 0, keys: [] }); mp.get(ak).keys.push(k); }
  detailAlbums = [...mp.values()].sort((x, y) => x.y - y.y); detailKeys = a.keys.filter(k => !ghost(meta(k))); detailCtx = null;
  heroSetup(a.n, 'Artist', `${plural(detailAlbums.length, 'album')} · ${plural(detailKeys.length, 'song')}`, a.keys[0]);
  $('#detailplay').onclick = () => detailKeys.length && playKey(detailKeys[0], detailKeys, a.n);
  $('#detailshuffle').onclick = () => { if (!detailKeys.length) return; playKey(detailKeys[0], detailKeys, a.n, null, null, true); };
  $('#detailbody').innerHTML = `<div class="sechead">Albums</div><div class="album-grid">${detailAlbums.map((al, i) => albCell(al, i)).join('')}</div><div class="sechead">Songs</div><div class="rows flat-list">${detailKeys.map(songRow).join('')}</div>`;
  openDetail('artist', a, nested, prevTitle, anim); markPlayingRows(true);
}
on($('#detailbody'), 'click', '.album-cell', (_, c) => openAlbum(detailAlbums[+c.dataset.i], true));
on($('#detailbody'), 'click', '.row[data-key]', (e, r) => !e.target.closest('.more') && playKey(r.dataset.key, detailCtx ? [] : detailKeys, $('#detailtitle').textContent, detailCtx));

/* ============ Inline Search inside Library ============ */
let searchT = null, catAbort = null, sPl = [], sArt = [], sAlb = [], sSongs = [];
const recentS = () => { try { return JSON.parse(localStorage.getItem('sonoris_recent_searches') || '[]').slice(0, 6); } catch { return []; } };
const saveRecentS = q => { const c = (q || '').trim(); if (c.length < 2) return; localStorage.setItem('sonoris_recent_searches', JSON.stringify([c, ...recentS().filter(x => x.toLowerCase() !== c.toLowerCase())].slice(0, 6))); };
const setSearchMode = active => { $('#view-library').classList.toggle('searching', active); $('#searchpanel').hidden = !active; $('#libsections').hidden = active; $('#searchcancel').hidden = !active; };
const renderRecentSearches = () => {
  const b = $('#searchrecent'), l = recentS(); b.hidden = !l.length;
  b.innerHTML = l.map(q => `<button type="button" class="recent-chip" data-q="${esc(q)}">${esc(q)}</button>`).join('');
};
on($('#searchrecent'), 'click', '.recent-chip', (_, b) => { $('#searchinput').value = b.dataset.q; $('#searchclear').hidden = false; setSearchMode(true); runSearch(); });
$('#searchinput').addEventListener('focus', () => { setSearchMode(true); $('#searchclear').hidden = !$('#searchinput').value; if (!$('#searchinput').value) renderRecentSearches(); });
$('#searchinput').addEventListener('input', () => { const empty = !$('#searchinput').value; $('#searchclear').hidden = empty; setSearchMode(true); clearTimeout(searchT); searchT = setTimeout(runSearch, 180); });
$('#searchinput').addEventListener('keydown', e => { if (e.key === 'Enter') { clearTimeout(searchT); saveRecentS($('#searchinput').value); $('#searchinput').blur(); runSearch(); } });
$('#searchclear').onclick = () => { clearTimeout(searchT); $('#searchinput').value = ''; $('#searchclear').hidden = true; runSearch(); $('#searchinput').focus(); };
$('#searchclearcta')?.addEventListener('click', () => $('#searchclear').click());
$('#libsearchcta')?.addEventListener('click', () => { setSearchMode(true); $('#searchinput').focus(); });
$('#searchcancel').onclick = () => { clearTimeout(searchT); catAbort?.abort(); $('#searchinput').value = ''; $('#searchclear').hidden = true; $('#searchresults').innerHTML = ''; $('#searchempty').hidden = true; setSearchMode(false); $('#searchinput').blur(); };
$('#libscroll').addEventListener('touchstart', () => document.activeElement === $('#searchinput') && $('#searchinput').blur(), { passive: true });

const matchCat = t => {
  const nn = normStr(t.n), na = normArtist(t.a), h = libIdx.byNameArtist.get(nn + '|' + na); if (h) return h;
  for (const k of libIdx.byName.get(nn) || []) { const m = meta(k), ka = normArtist(m?.a); if ((ka === na || ka.startsWith(na) || na.startsWith(ka)) && (!t.d || !m?.d || Math.abs(t.d - m.d) < 4)) return k; }
  return null;
};
async function runSearch() {
  catAbort?.abort();
  const q = $('#searchinput').value.trim(), out = $('#searchresults'), empty = $('#searchempty');
  if (!q) { const rec = recentS(); out.innerHTML = rec.length ? '' : '<div class="empty">Search playlists, artists, albums, songs, or Apple Music.</div>'; empty.hidden = true; return renderRecentSearches(); }
  $('#searchrecent').hidden = true; const lq = q.toLowerCase();
  sPl = lib.playlists.filter(p => (p.n || '').toLowerCase().includes(lq)).slice(0, 8);
  sArt = libIdx.artistsAll.filter(a => a.n.toLowerCase().includes(lq)).slice(0, 8);
  sAlb = libIdx.albumsAll.filter(a => (a.al + ' ' + a.aa).toLowerCase().includes(lq)).slice(0, 12);
  sSongs = libIdx.all.filter(k => { const m = meta(k); return (m.n + ' ' + m.a + ' ' + m.al).toLowerCase().includes(lq); }).slice(0, 40);
  let html = '';
  if (sPl.length) html += `<div class="sechead">Playlists</div><div class="rows flat-list">${sPl.map((p, i) => `<div class="row" data-spl="${i}">${plArt(p)}<div class="rmeta"><div class="rt">${esc(cleanPl(p.n))}</div><div class="rs">${plural(p.t.length, 'song')}</div></div><div class="rchev">${IC.chev}</div></div>`).join('')}</div>`;
  if (sArt.length) html += `<div class="sechead">Artists</div><div class="rows flat-list">${sArt.map((a, i) => { const [pl, id] = splitK(a.keys[0]); return `<div class="row" data-sart="${i}"><img loading="lazy" src="${artURL(pl, id, 96)}" alt=""><div class="rmeta"><div class="rt">${esc(a.n)}</div><div class="rs">${plural(a.keys.length, 'song')}</div></div><div class="rchev">${IC.chev}</div></div>`; }).join('')}</div>`;
  if (sAlb.length) html += `<div class="sechead">Albums</div><div class="album-grid">${sAlb.map((a, i) => albCell(a, i)).join('')}</div>`;
  if (sSongs.length) html += `<div class="sechead">Songs</div><div class="rows flat-list">${sSongs.map(songRow).join('')}</div>`;
  const any = sPl.length + sArt.length + sAlb.length + sSongs.length;
  // Show Apple Music cloud catalog results FIRST above local library results
  out.innerHTML = (q.length >= 2 ? `<div id="scatwrap"><div class="sechead">Apple Music <span class="spin" id="sspin"></span></div><div id="scat" class="rows flat-list"></div></div>` : '') + html;
  markPlayingRows(true);
  if (q.length < 2) { empty.hidden = any > 0; return; }
  const ac = new AbortController(); catAbort = ac;
  try {
    const res = await api('/api/search?q=' + encodeURIComponent(q), { signal: ac.signal });
    if (ac.signal.aborted) return; $('#sspin')?.remove(); lastCat = res;
    if (!res.length) { $('#scatwrap')?.remove(); empty.hidden = any > 0; return; }
    empty.hidden = true;
    $('#scat').innerHTML = res.map((t, i) => {
      const k = matchCat(t);
      if (k) { const [pl, id] = splitK(k), m = meta(k); return `<div class="row" data-key="${esc(k)}" data-tid="${esc(id)}"><img loading="lazy" src="${artURL(pl, id, 96)}" alt=""><div class="rmeta"><div class="rt">${esc(m?.n || t.n)}</div><div class="rs">${esc(m?.a || t.a)} · ${esc(m?.al || t.al)}</div></div><div class="rend">${fmtT(m?.d || t.d)}${IC.eqbars}</div>${MOREBTN}</div>`; }
      return `<div class="row cat" data-cat="${i}"><img loading="lazy" src="${esc(t.art)}" alt=""><div class="rmeta"><div class="rt">${esc(t.n)}</div><div class="rs">${esc(t.a)} · ${esc(t.al)}</div></div><div class="rend">${IC.cloud}</div>${MOREBTN}</div>`;
    }).join('');
    markPlayingRows(true);
  } catch (e) { if (e.name !== 'AbortError') { $('#scatwrap')?.remove(); empty.hidden = any > 0; } }
}
on($('#searchresults'), 'click', '.row[data-spl]', (_, r) => { saveRecentS($('#searchinput').value); openPlaylist(sPl[+r.dataset.spl]); });
on($('#searchresults'), 'click', '.row[data-sart]', (_, r) => { saveRecentS($('#searchinput').value); openArtist(sArt[+r.dataset.sart]); });
on($('#searchresults'), 'click', '.album-cell', (_, c) => { saveRecentS($('#searchinput').value); openAlbum(sAlb[+c.dataset.i]); });
on($('#searchresults'), 'click', '.row[data-key]', (e, r) => { if (e.target.closest('.more')) return; saveRecentS($('#searchinput').value); playKey(r.dataset.key, [r.dataset.key], ''); });
on($('#searchresults'), 'click', '.row[data-cat]', (e, r) => { if (e.target.closest('.more')) return; saveRecentS($('#searchinput').value); runCatalog('play', lastCat[+r.dataset.cat]); });

/* ============ Equalizer (10-Band + Full Parametric Studio DSP) ============ */
const BANDS = ['32','64','125','250','500','1K','2K','4K','8K','16K'];
const BAND_FREQS = [32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000];
let eqT = 0, eqLock = 0, lastEQCatsSig = '', lastEQPresetsSig = '', selParamIdx = 0;
const eqBusy = () => Date.now() < eqLock || [...dragging].some(el => el.id === 'eqpreamp' || !!el.closest?.('#eqparambox'));
const eqSend = (obj, force = false) => {
  if (obj.band || obj.preamp !== undefined || obj.parametric) {
    if (force || Date.now() - eqT > 28) { eqT = Date.now(); if (!wsCmd('eq', obj)) api('/api/eq', { method: 'POST', body: JSON.stringify(obj) }).catch(() => {}); }
    return;
  }
  if (wsCmd('eq', obj)) return;
  api('/api/eq', { method: 'POST', body: JSON.stringify(obj) }).then(d => { eqState = d; renderEQ(); }).catch(() => toast('EQ update failed'));
};
function loadCachedEQProfiles(ver = 'v42p') {
  try {
    const c = JSON.parse(localStorage.getItem('sonoris_eq_profs_v2') || 'null');
    if (c && c.ver === ver && Array.isArray(c.profiles) && c.profiles.length) return c.profiles;
  } catch {}
  return null;
}
async function loadEQ() {
  if (eqState?.profiles?.length) { renderEQ(); return; }
  const cached = loadCachedEQProfiles('v42p');
  if (cached && eqState) { eqState.profiles = cached; renderEQ(); return; }
  try {
    const d = await api('/api/eq');
    eqState = d;
    if (Array.isArray(d.profiles) && d.profiles.length) {
      try { localStorage.setItem('sonoris_eq_profs_v2', JSON.stringify({ ver: 'v42p', profiles: d.profiles })); } catch {}
    }
    renderEQ();
  } catch {}
}
const fmtFreq = f => f >= 1000 ? `${(f / 1000).toFixed(f >= 10000 ? 0 : 1)}k` : `${Math.round(f)}`;
const fmtFreqLong = f => f >= 1000 ? `${(f / 1000).toFixed(f >= 10000 ? 1 : 2)} kHz` : `${Math.round(f)} Hz`;
const freqToSlider = f => Math.round(Math.max(0, Math.min(1000, (Math.log(Math.max(20, Math.min(20000, f)) / 20) / Math.log(1000)) * 1000)));
const sliderToFreq = v => Math.round(20 * Math.pow(1000, Math.max(0, Math.min(1000, +v || 0)) / 1000));
function ensureParametricBands() {
  if (!eqState) return [];
  if (!Array.isArray(eqState.parametric) || !eqState.parametric.length) {
    eqState.parametric = BAND_FREQS.map((freq, i) => ({ freq, gain: +(eqState.bands?.[i] ?? 0), q: 1.41, type: 'peak', enabled: true }));
  }
  return eqState.parametric;
}
function biquadMagDB(band, f, sr = 48000) {
  if (!band || band.enabled === false) return 0;
  const fc = Math.max(20, Math.min(sr * 0.46, +band.freq || 1000));
  const q = Math.max(0.3, Math.min(12, +band.q || 1.41));
  const g = Math.max(-15, Math.min(15, +band.gain || 0));
  const type = band.type || 'peak';
  if ((type === 'peak' || type === 'lowShelf' || type === 'highShelf') && Math.abs(g) < 0.02) return 0;
  const w0 = 2 * Math.PI * fc / sr, cw = Math.cos(w0), sw = Math.sin(w0);
  const A = Math.pow(10, g / 40), alpha = sw / (2 * q);
  let b0 = 1, b1 = 0, b2 = 0, a0 = 1, a1 = 0, a2 = 0;
  if (type === 'peak') {
    b0 = 1 + alpha * A; b1 = -2 * cw; b2 = 1 - alpha * A;
    a0 = 1 + alpha / A; a1 = -2 * cw; a2 = 1 - alpha / A;
  } else if (type === 'lowShelf') {
    const t = 2 * Math.sqrt(A) * sw / Math.sqrt(2);
    b0 = A * ((A + 1) - (A - 1) * cw + t); b1 = 2 * A * ((A - 1) - (A + 1) * cw); b2 = A * ((A + 1) - (A - 1) * cw - t);
    a0 = (A + 1) + (A - 1) * cw + t; a1 = -2 * ((A - 1) + (A + 1) * cw); a2 = (A + 1) + (A - 1) * cw - t;
  } else if (type === 'highShelf') {
    const t = 2 * Math.sqrt(A) * sw / Math.sqrt(2);
    b0 = A * ((A + 1) + (A - 1) * cw + t); b1 = -2 * A * ((A - 1) + (A + 1) * cw); b2 = A * ((A + 1) + (A - 1) * cw - t);
    a0 = (A + 1) - (A - 1) * cw + t; a1 = 2 * ((A - 1) - (A + 1) * cw); a2 = (A + 1) - (A - 1) * cw - t;
  } else if (type === 'highPass') {
    b0 = (1 + cw) / 2; b1 = -(1 + cw); b2 = (1 + cw) / 2; a0 = 1 + alpha; a1 = -2 * cw; a2 = 1 - alpha;
  } else if (type === 'lowPass') {
    b0 = (1 - cw) / 2; b1 = 1 - cw; b2 = (1 - cw) / 2; a0 = 1 + alpha; a1 = -2 * cw; a2 = 1 - alpha;
  }
  const w = 2 * Math.PI * f / sr;
  const c1 = Math.cos(w), s1 = Math.sin(w), c2 = Math.cos(2 * w), s2 = Math.sin(2 * w);
  const nr = b0 + b1 * c1 + b2 * c2, ni = -b1 * s1 - b2 * s2;
  const dr = a0 + a1 * c1 + a2 * c2, di = -a1 * s1 - a2 * s2;
  const mag2 = (nr * nr + ni * ni) / Math.max(1e-12, dr * dr + di * di);
  return 10 * Math.log10(Math.max(1e-6, mag2));
}
let eqCanvasRO = null, eqNodePts = [], eqDragIdx = -1, eqCanvasW = 340, eqCanvasH = 204;
const EQ_PAD = { l: 34, r: 12, t: 18, b: 24 };
function eqPlotMetrics(W, H) {
  const plotW = Math.max(40, W - EQ_PAD.l - EQ_PAD.r);
  const plotH = Math.max(40, H - EQ_PAD.t - EQ_PAD.b);
  const xOfF = f => EQ_PAD.l + (Math.log(Math.max(20, Math.min(20000, f)) / 20) / Math.log(1000)) * plotW;
  const yOfDB = db => EQ_PAD.t + ((15 - Math.max(-15, Math.min(15, db))) / 30) * plotH;
  const fOfX = x => Math.round(20 * Math.pow(1000, Math.max(0, Math.min(1, (x - EQ_PAD.l) / plotW))));
  const dbOfY = y => Math.round((15 - Math.max(0, Math.min(1, (y - EQ_PAD.t) / plotH)) * 30) * 2) / 2;
  return { plotW, plotH, midY: yOfDB(0), xOfF, yOfDB, fOfX, dbOfY };
}
function renderEQCanvas() {
  const cv = $('#eqcanvas'); if (!cv || !eqState) return;
  if (!eqCanvasRO && window.ResizeObserver) {
    eqCanvasRO = new ResizeObserver(entries => {
      const r = entries[0]?.contentRect;
      if (r && r.width > 20 && r.height > 20) { eqCanvasW = Math.round(r.width); eqCanvasH = Math.round(r.height); }
      if (eqState && !$('#view-eq').hidden) renderEQCanvas();
    });
    eqCanvasRO.observe(cv.parentElement || cv);
    const initR = cv.getBoundingClientRect();
    if (initR.width > 20 && initR.height > 20) { eqCanvasW = Math.round(initR.width); eqCanvasH = Math.round(initR.height); }
  }
  const W = Math.max(280, eqCanvasW || cv.clientWidth || 340);
  const H = Math.max(160, eqCanvasH || cv.clientHeight || 204);
  const dpr = Math.min(2, window.devicePixelRatio || 1);
  if (cv.width !== Math.round(W * dpr) || cv.height !== Math.round(H * dpr)) {
    cv.width = Math.round(W * dpr); cv.height = Math.round(H * dpr);
  }
  const c = cv.getContext('2d');
  c.setTransform(dpr, 0, 0, dpr, 0, 0);
  c.clearRect(0, 0, W, H);

  const dark = isDark();
  const acc = normHex(accentPref) || '#e83b4a';
  const [ar, ag, ab] = accentNorm.map(v => Math.round(v * 255));
  const m = eqPlotMetrics(W, H);
  const pb = ensureParametricBands();
  const mono = '600 9.5px ui-monospace, "SF Mono", Menlo, monospace';

  // Vertical log-frequency grid
  const fTicks = [30, 100, 300, 1000, 3000, 10000];
  c.font = mono;
  c.textAlign = 'center';
  for (const f of fTicks) {
    const x = Math.round(m.xOfF(f)) + 0.5;
    c.strokeStyle = dark ? 'rgba(255,255,255,0.06)' : 'rgba(17,17,20,0.06)';
    c.lineWidth = 1;
    c.beginPath(); c.moveTo(x, EQ_PAD.t); c.lineTo(x, H - EQ_PAD.b); c.stroke();
    c.fillStyle = dark ? 'rgba(245,245,247,0.48)' : 'rgba(17,17,20,0.48)';
    c.fillText(fmtFreq(f), x, H - 7);
  }

  // Horizontal dB grid (+15, +9, 0, -9, -15)
  c.textAlign = 'right';
  for (const db of [15, 9, 0, -9, -15]) {
    const y = Math.round(m.yOfDB(db)) + 0.5;
    c.strokeStyle = db === 0
      ? (dark ? 'rgba(255,255,255,0.20)' : 'rgba(17,17,20,0.18)')
      : (dark ? 'rgba(255,255,255,0.065)' : 'rgba(17,17,20,0.065)');
    c.lineWidth = 1;
    c.setLineDash(db === 0 ? [3, 4] : []);
    c.beginPath(); c.moveTo(EQ_PAD.l, y); c.lineTo(W - EQ_PAD.r, y); c.stroke();
    c.setLineDash([]);
    if (db === 15 || db === 0 || db === -15) {
      c.fillStyle = dark ? 'rgba(245,245,247,0.52)' : 'rgba(17,17,20,0.52)';
      c.fillText(db > 0 ? `+${db}` : String(db), EQ_PAD.l - 6, y + 3);
    }
  }

  // Selected individual band bell preview (subtle dashed curve)
  const N = 140;
  const selBand = pb[selParamIdx];
  if (selBand && selBand.enabled !== false) {
    c.save();
    c.beginPath();
    c.rect(EQ_PAD.l, EQ_PAD.t, m.plotW, m.plotH);
    c.clip();
    c.beginPath();
    for (let i = 0; i <= N; i++) {
      const f = 20 * Math.pow(1000, i / N);
      const x = EQ_PAD.l + (i / N) * m.plotW;
      const y = m.yOfDB(biquadMagDB(selBand, f));
      if (i === 0) c.moveTo(x, y); else c.lineTo(x, y);
    }
    c.strokeStyle = `rgba(${ar},${ag},${ab},0.42)`;
    c.lineWidth = 1.4;
    c.setLineDash([4, 3]);
    c.stroke();
    c.setLineDash([]);
    c.restore();
  }

  // Total cascaded parametric curve + translucent fill
  c.save();
  c.beginPath();
  c.rect(EQ_PAD.l, EQ_PAD.t, m.plotW, m.plotH);
  c.clip();
  c.beginPath();
  for (let i = 0; i <= N; i++) {
    const f = 20 * Math.pow(1000, i / N);
    let db = 0;
    for (let j = 0; j < pb.length; j++) db += biquadMagDB(pb[j], f);
    const x = EQ_PAD.l + (i / N) * m.plotW;
    const y = m.yOfDB(db);
    if (i === 0) c.moveTo(x, y); else c.lineTo(x, y);
  }
  const grad = c.createLinearGradient(0, EQ_PAD.t, 0, H - EQ_PAD.b);
  grad.addColorStop(0, `rgba(${ar},${ag},${ab},0.28)`);
  grad.addColorStop(0.5, `rgba(${ar},${ag},${ab},0.03)`);
  grad.addColorStop(1, `rgba(${ar},${ag},${ab},0.20)`);
  c.strokeStyle = acc;
  c.lineWidth = 2.4;
  c.lineJoin = 'round';
  c.lineCap = 'round';
  c.stroke();
  c.lineTo(W - EQ_PAD.r, m.midY);
  c.lineTo(EQ_PAD.l, m.midY);
  c.closePath();
  c.fillStyle = grad;
  c.fill();
  c.restore();

  // Interactive numbered band handles
  eqNodePts = pb.map((b, i) => ({
    i,
    x: m.xOfF(b.freq),
    y: m.yOfDB((b.type === 'highPass' || b.type === 'lowPass') ? 0 : b.gain),
  }));
  // Draw unselected as crisp clean dots (zero badge collision even with 13+ bands!), selected as numbered halo on top
  for (let pass = 0; pass < 2; pass++) {
    for (const pt of eqNodePts) {
      const sel = pt.i === selParamIdx;
      if ((pass === 0 && sel) || (pass === 1 && !sel)) continue;
      const b = pb[pt.i];
      const bypassed = b.enabled === false;
      c.save();
      c.globalAlpha = bypassed ? 0.34 : 1;
      if (sel) {
        c.beginPath();
        c.arc(pt.x, pt.y, eqDragIdx === pt.i ? 15 : 12.5, 0, Math.PI * 2);
        c.fillStyle = `rgba(${ar},${ag},${ab},0.22)`;
        c.fill();
        c.beginPath();
        c.arc(pt.x, pt.y, 8.5, 0, Math.PI * 2);
        c.fillStyle = acc;
        c.fill();
        c.strokeStyle = '#ffffff';
        c.lineWidth = 2;
        c.stroke();
        c.fillStyle = '#ffffff';
        c.font = '700 9.5px -apple-system, sans-serif';
        c.textAlign = 'center';
        c.textBaseline = 'middle';
        c.fillText(String(pt.i + 1), pt.x, pt.y + 0.5);
      } else {
        c.beginPath();
        c.arc(pt.x, pt.y, 4.2, 0, Math.PI * 2);
        c.fillStyle = dark ? '#1c1d22' : '#ffffff';
        c.fill();
        c.strokeStyle = acc;
        c.lineWidth = 1.8;
        c.stroke();
      }
      c.restore();
    }
  }
}
const fmtDB = v => { const n = +v || 0; const s = (Math.abs(n) >= 10 && window.innerWidth < 385 && Number.isInteger(n)) ? String(n) : n.toFixed(1); return `${n > 0 ? '+' : ''}${s}`; };
function renderParametricUI(dragFast = false) {
  const pb = ensureParametricBands();
  if (selParamIdx >= pb.length) selParamIdx = Math.max(0, pb.length - 1);
  const pills = $('#eqparampills');
  if (pills) {
    const expectedCount = pb.length + (pb.length < 16 ? 1 : 0);
    if (pills.children.length === expectedCount) {
      if (dragFast) {
        const pBtn = pills.children[selParamIdx];
        if (pBtn) pBtn.textContent = `B${selParamIdx + 1} · ${fmtFreq(pb[selParamIdx].freq)}`;
      } else {
        for (let i = 0; i < pb.length; i++) {
          const btn = pills.children[i];
          if (!btn) continue;
          btn.classList.toggle('on', i === selParamIdx);
          btn.classList.toggle('bypassed', pb[i].enabled === false);
          const lbl = `B${i + 1} · ${fmtFreq(pb[i].freq)}`;
          if (btn.textContent !== lbl) btn.textContent = lbl;
        }
      }
    } else {
      const bandHTML = pb.map((b, i) => `<button type="button" class="eq-pb-pill ${i === selParamIdx ? 'on' : ''} ${b.enabled === false ? 'bypassed' : ''}" data-pbi="${i}">B${i + 1} · ${fmtFreq(b.freq)}</button>`).join('');
      const addHTML = pb.length < 16 ? '<button type="button" class="eq-pb-pill add-pill" id="eqpadd" aria-label="Add band">+ Band</button>' : '';
      pills.innerHTML = bandHTML + addHTML;
    }
  }
  const cur = pb[selParamIdx];
  if (!cur) return;
  if (!dragFast) {
    const btNames = { peak: 'Peak', lowShelf: 'Low Shelf', highShelf: 'High Shelf', highPass: 'High-Pass', lowPass: 'Low-Pass' };
    if ($('#eqpbandlab')) $('#eqpbandlab').textContent = `Band ${selParamIdx + 1} · ${btNames[cur.type || 'peak'] || 'Peak'}`;
    $$('#eqparamtypes button').forEach(b => b.classList.toggle('on', b.dataset.bt === (cur.type || 'peak')));
  }
  const fSl = $('#eqpfreq'), gSl = $('#eqpgain'), qSl = $('#eqpq');
  if (fSl && !held(fSl)) { fSl.value = freqToSlider(cur.freq); setFill(fSl); }
  if (gSl && !held(gSl)) { gSl.value = cur.gain; setFill(gSl); }
  if (qSl && !held(qSl)) { qSl.value = cur.q; setFill(qSl); }
  if ($('#eqpfreqv')) $('#eqpfreqv').textContent = fmtFreqLong(cur.freq);
  if ($('#eqpgainv')) $('#eqpgainv').textContent = `${fmtDB(cur.gain)} dB`;
  if ($('#eqpqv')) $('#eqpqv').textContent = Number(cur.q || 1.41).toFixed(1);
  if (!dragFast) {
    const gRow = gSl?.closest('.eq-param-row');
    if (gRow) gRow.style.opacity = (cur.type === 'highPass' || cur.type === 'lowPass') ? '.4' : '';
    const tog = $('#eqptoggle'); if (tog) { tog.textContent = cur.enabled === false ? 'Off' : 'On'; tog.classList.toggle('on', cur.enabled !== false); }
    if ($('#eqprem')) $('#eqprem').disabled = pb.length <= 1;
  }
}
function commitParametric(force = false) {
  if (!eqState) return;
  eqLock = Date.now() + 750;
  eqState.eqMode = 'parametric';
  eqState.enabled = true;
  eqState.preset = 'custom';
  eqState.profileName = 'Parametric';
  renderParametricUI(!force);
  renderEQCanvas();
  eqSend({ eqMode: 'parametric', parametric: eqState.parametric }, force);
}
function renderEQ() {
  if (!eqState) return;
  $('#view-eq').classList.toggle('eq-off', !eqState.enabled);
  $('#eqon').checked = !!eqState.enabled; $('#autoeqon').checked = !!eqState.autoEQ;
  switchWidgets.get($('#eqon'))?.sync(); switchWidgets.get($('#autoeqon'))?.sync();
  const isCustomOrOverride = eqState.autoEQ && (eqState.preset === 'custom' || (eqState.autoReason && eqState.autoReason.startsWith('Manual:')));
  $('#autoeqreason').textContent = !eqState.autoEQ ? 'Off — using manual EQ' : (isCustomOrOverride ? 'Manual override for this song' : (eqState.autoReason || 'Matches profiles to each song’s genre'));
  const profs = eqState.profiles || [], ap = profs.find(p => p.id === eqState.preset);
  const filtered = eqCatFilter === 'All' ? profs : profs.filter(p => p.category === eqCatFilter);
  $('#eqactivebadge').textContent = eqState.preset === 'custom' ? 'Parametric' : (ap?.name || eqState.profileName || 'Parametric');
  const dspTag = $('#eqdsptag');
  if (dspTag) dspTag.textContent = `${ensureParametricBands().length} bands · ${eqState.dspEngine === 'native' ? 'Studio DSP' : 'Music EQ'}`;
  const tgt = eqState.outputTarget || 'auto', resolved = eqState.resolvedTarget || 'airpods';
  const devTgt = eqState.deviceTargets?.[DEVICE_ID] || 'airpods';
  const tgtLabels = { airpods: 'AirPods hi-fi', speaker: 'Speaker acoustic', iphone: 'iPhone loudness', reference: 'Reference flat' };
  const tn = $('#eqtargetnote');
  if (tn) tn.textContent = tgt === 'auto' ? `Auto · ${tgtLabels[resolved] || 'AirPods hi-fi'}` : (tgtLabels[tgt] || tgt);
  const devRow = $('#eqdevtargetrow');
  if (devRow) {
    devRow.hidden = !(tgt === 'auto' && (streamOn || IS_IOS()));
    devRow.querySelectorAll('button[data-dt]').forEach(b => b.classList.toggle('on', b.dataset.dt === devTgt));
  }
  syncSeg($('#eqtargetseg'), tgt, 'target');
  $('#eqcount').textContent = filtered.length;
  const cats = ['All', ...new Set(profs.map(p => p.category))];
  const catsSig = cats.join('|');
  if (catsSig !== lastEQCatsSig) {
    lastEQCatsSig = catsSig;
    $('#eqcats').innerHTML = cats.map(c => `<button type="button" class="eq-chip ${c === eqCatFilter ? 'on' : ''}" data-cat="${esc(c)}">${esc(c)}</button>`).join('');
  } else {
    $$('#eqcats .eq-chip').forEach(b => b.classList.toggle('on', b.dataset.cat === eqCatFilter));
  }
  const presSig = `${eqCatFilter}|${profs.map(p => p.id).join(',')}`;
  if (presSig !== lastEQPresetsSig) {
    lastEQPresetsSig = presSig;
    $('#eqpresets').innerHTML = filtered.map(p => `<div class="row ${p.id === eqState.preset ? 'sel' : ''}" data-p="${esc(p.id)}"><div class="rmeta"><div class="rt">${esc(p.name)}</div><div class="rs">${esc(p.description)}</div></div><span class="check">${IC.check}</span></div>`).join('');
  } else $$('#eqpresets .row').forEach(r => r.classList.toggle('sel', r.dataset.p === eqState.preset));
  const pr = $('#eqpreamp'); if (!held(pr)) { pr.value = eqState.preamp; setFill(pr); preampGL?.sync(); }
  $('#eqpreampv').textContent = `${fmtDB(eqState.preamp)} dB`;
  renderParametricUI();
  renderEQCanvas();
}
on($('#eqcats'), 'click', '.eq-chip', (_, b) => { eqCatFilter = b.dataset.cat; renderEQ(); });
on($('#eqparampills'), 'click', '.eq-pb-pill', (_, b) => {
  if (b.id === 'eqpadd') {
    const pb = ensureParametricBands(); if (pb.length >= 16) return;
    pb.push({ freq: 1000, gain: 0, q: 1.41, type: 'peak', enabled: true });
    selParamIdx = pb.length - 1; commitParametric(true);
    return;
  }
  selParamIdx = +b.dataset.pbi || 0; renderParametricUI(); renderEQCanvas();
});
on($('#eqparamtypes'), 'click', 'button[data-bt]', (_, b) => {
  const pb = ensureParametricBands(); if (!pb[selParamIdx]) return;
  pb[selParamIdx].type = b.dataset.bt; commitParametric(true);
});
$('#eqpfreq')?.addEventListener('input', e => { const pb = ensureParametricBands(); if (!pb[selParamIdx]) return; pb[selParamIdx].freq = sliderToFreq(e.target.value); commitParametric(false); });
$('#eqpfreq')?.addEventListener('change', e => { const pb = ensureParametricBands(); if (!pb[selParamIdx]) return; pb[selParamIdx].freq = sliderToFreq(e.target.value); commitParametric(true); });
$('#eqpgain')?.addEventListener('input', e => { const pb = ensureParametricBands(); if (!pb[selParamIdx]) return; pb[selParamIdx].gain = +e.target.value; commitParametric(false); });
$('#eqpgain')?.addEventListener('change', e => { const pb = ensureParametricBands(); if (!pb[selParamIdx]) return; pb[selParamIdx].gain = +e.target.value; commitParametric(true); });
$('#eqpq')?.addEventListener('input', e => { const pb = ensureParametricBands(); if (!pb[selParamIdx]) return; pb[selParamIdx].q = +e.target.value; commitParametric(false); });
$('#eqpq')?.addEventListener('change', e => { const pb = ensureParametricBands(); if (!pb[selParamIdx]) return; pb[selParamIdx].q = +e.target.value; commitParametric(true); });
$('#eqptoggle')?.addEventListener('click', () => {
  const pb = ensureParametricBands(); if (!pb[selParamIdx]) return;
  pb[selParamIdx].enabled = pb[selParamIdx].enabled === false;
  commitParametric(true);
});
$('#eqprem')?.addEventListener('click', () => {
  const pb = ensureParametricBands(); if (pb.length <= 1) return;
  pb.splice(selParamIdx, 1); selParamIdx = Math.max(0, Math.min(selParamIdx, pb.length - 1));
  commitParametric(true);
});
// Direct Interactive Touch/Mouse Drag on Retina Parametric EQ Canvas (+ double-tap reset + auto-flip readout pill)
(() => {
  const cv = $('#eqcanvas'), pill = $('#eqdragpill'); if (!cv) return;
  let lastTapAt = 0, lastTapIdx = -1, dragRect = null;
  const showPill = (b, nodeY = 999) => {
    if (!pill || !b) return;
    pill.textContent = `${fmtFreqLong(b.freq)} · ${fmtDB(b.gain)} dB · Q ${Number(b.q || 1.41).toFixed(1)}`;
    pill.classList.toggle('at-bottom', nodeY < (eqCanvasH || 204) * 0.45);
    pill.hidden = false;
  };
  cv.addEventListener('pointerdown', e => {
    if (!eqState) return;
    dragRect = cv.getBoundingClientRect();
    const x = e.clientX - dragRect.left, y = e.clientY - dragRect.top;
    let best = -1, bestD = 34;
    for (const pt of eqNodePts) {
      const d = Math.hypot(pt.x - x, pt.y - y);
      if (d < bestD) { bestD = d; best = pt.i; }
    }
    if (best < 0 && eqNodePts.length) {
      let minD = Infinity;
      for (const pt of eqNodePts) { const d = Math.hypot(pt.x - x, pt.y - y); if (d < minD) { minD = d; best = pt.i; } }
    }
    if (best < 0) return;
    const now = performance.now();
    if (best === lastTapIdx && now - lastTapAt < 280) {
      lastTapAt = 0; lastTapIdx = -1;
      const pb = ensureParametricBands();
      if (pb[best]) { pb[best].gain = 0; commitParametric(true); }
      return;
    }
    lastTapAt = now; lastTapIdx = best;
    eqDragIdx = best; selParamIdx = best;
    cv.classList.add('dragging');
    renderParametricUI(); renderEQCanvas();
    showPill(ensureParametricBands()[best], eqNodePts[best]?.y ?? 100);
    try { cv.setPointerCapture(e.pointerId); } catch {}
  });
  cv.addEventListener('pointermove', e => {
    if (eqDragIdx < 0 || !eqState || !dragRect) return;
    const m = eqPlotMetrics(dragRect.width, dragRect.height);
    const pb = ensureParametricBands(); const b = pb[eqDragIdx]; if (!b) return;
    const lx = e.clientX - dragRect.left, ly = e.clientY - dragRect.top;
    b.freq = m.fOfX(lx);
    if (b.type !== 'highPass' && b.type !== 'lowPass') b.gain = m.dbOfY(ly);
    showPill(b, ly);
    commitParametric(false);
  });
  const end = () => {
    if (eqDragIdx >= 0) {
      eqDragIdx = -1; dragRect = null; cv.classList.remove('dragging');
      if (pill) { pill.hidden = true; pill.classList.remove('at-bottom'); }
      commitParametric(true);
    }
  };
  cv.addEventListener('pointerup', end); cv.addEventListener('pointercancel', end);
})();
on($('#eqpresets'), 'click', '.row', (_, r) => {
  const p = eqState?.profiles?.find(x => x.id === r.dataset.p);
  if (eqState && p) {
    const pBands = Array.isArray(p.parametric) && p.parametric.length
      ? p.parametric.map(b => ({ ...b }))
      : BAND_FREQS.map((freq, i) => ({ freq, gain: p.bands[i] ?? 0, q: 1.41, type: 'peak', enabled: true }));
    Object.assign(eqState, { preset: p.id, profileName: p.name, preamp: p.preamp, bands: p.bands.slice(), enabled: true, parametric: pBands });
    selParamIdx = Math.min(selParamIdx, pBands.length - 1);
  }
  renderEQ(); eqSend({ preset: r.dataset.p });
});
$('#eqpreamp').addEventListener('input', e => { eqLock = Date.now() + 750; const v = +e.target.value; $('#eqpreampv').textContent = `${fmtDB(v)} dB`; if (eqState) { eqState.preamp = v; eqState.preset = 'custom'; eqState.profileName = 'Parametric'; } eqSend({ preamp: v }); });
$('#eqpreamp').addEventListener('change', e => { eqLock = Date.now() + 750; eqSend({ preamp: +e.target.value }, true); });
$('#eqflatten').onclick = () => { if (eqState) Object.assign(eqState, { preset: 'reference-flat', profileName: 'Reference Flat', preamp: 0, bands: Array(10).fill(0), parametric: [{ freq: 60, gain: 0, q: 0.71, type: 'lowShelf', enabled: true }, { freq: 250, gain: 0, q: 1.0, type: 'peak', enabled: true }, { freq: 1000, gain: 0, q: 1.0, type: 'peak', enabled: true }, { freq: 4000, gain: 0, q: 1.2, type: 'peak', enabled: true }, { freq: 10000, gain: 0, q: 0.71, type: 'highShelf', enabled: true }] }); selParamIdx = 0; renderEQ(); eqSend({ action: 'flatten' }); toast('EQ flattened'); };
$('#eqrematch').onclick = () => { eqSend({ action: 'rematch' }); toast('Matching track…'); };
$('#eqon').addEventListener('change', e => { S.s.eq = e.target.checked; if (eqState) eqState.enabled = e.target.checked; renderEQ(); renderPlayer(); eqSend({ enabled: e.target.checked }); });
$('#autoeqon').addEventListener('change', e => { if (eqState) eqState.autoEQ = e.target.checked; eqSend({ autoEQ: e.target.checked }); toast(e.target.checked ? 'Smart Auto-EQ on' : 'Smart Auto-EQ off'); });
on($('#eqtargetseg'), 'click', 'button[data-target]', (_, b) => {
  const t = b.dataset.target; if (eqState) eqState.outputTarget = t;
  syncSeg($('#eqtargetseg'), t, 'target'); eqSend({ outputTarget: t }); renderEQ();
});
on($('#eqdevpills'), 'click', 'button[data-dt]', (_, b) => {
  const dt = b.dataset.dt;
  if (eqState) { eqState.deviceTargets = { ...(eqState.deviceTargets || {}), [DEVICE_ID]: dt }; }
  eqSend({ deviceId: DEVICE_ID, deviceTarget: dt });
  renderEQ();
  toast(`This device Auto-EQ: ${b.textContent}`);
});

/* ============ Settings, AutoMix, Devices & Outputs ============ */
let pingDone = false;
const lazyPing = () => {
  if (pingDone) return; pingDone = true;
  api('/api/ping').then(p => { if (p.endpoints) $('#endpointslist').textContent = p.endpoints.map(ep => `${ep.label}: ${ep.detail}`).join(' · '); }).catch(() => { pingDone = false; });
};
const setAccent = v => { const h = normHex(v); if (!h) return false; accentPref = h; localStorage.setItem('sonoris_accent', h); applyAppearance(); return true; };
function renderSettings() {
  const active = normHex(accentPref) || '#E83B4A';
  const swBox = $('#accentswatches');
  if (swBox && !swBox.childElementCount) {
    swBox.innerHTML = ACCENTS.map(a => `<button type="button" class="swatch ${a.hex === active ? 'on' : ''}" data-hex="${a.hex}" aria-label="${a.id}" style="background:${a.hex}"></button>`).join('');
  } else {
    $$('#accentswatches .swatch').forEach(sw => sw.classList.toggle('on', sw.dataset.hex === active));
  }
  $('#libstat').textContent = `${plural(libIdx.all.length, 'song')} · ${plural(lib.playlists.length, 'playlist')}`;
  $('#installrow').hidden = IS_PWA() || !IS_IOS();
  syncSeg($('#themeseg'), themePref, 'theme');
  syncAutoMixUI();
  updateDACPUI(dacpState);
  if (!dacpState.connected && !dacpPollT) pollDACPStatus();
}
on($('#accentswatches'), 'click', '.swatch', (_, b) => setAccent(b.dataset.hex));
$('#accentpicker').addEventListener('input', e => setAccent(e.target.value));
$('#accenthex').addEventListener('input', e => { e.target.value = e.target.value.replace(/^#/, ''); e.target.closest('.hex-input-wrap')?.classList.toggle('invalid', !setAccent(e.target.value) && !!e.target.value.trim()); });
$('#accenthex').addEventListener('blur', e => { e.target.closest('.hex-input-wrap')?.classList.remove('invalid'); e.target.value = (normHex(accentPref) || '#E83B4A').slice(1); });
on($('#themeseg'), 'click', 'button[data-theme]', (_, b) => { themePref = b.dataset.theme; localStorage.setItem('sonoris_theme', themePref); applyAppearance(); });
let unpairArm = null;
$('#unpairbtn').onclick = () => {
  const btn = $('#unpairbtn');
  if (!unpairArm) {
    btn.textContent = 'Confirm?'; btn.classList.add('confirming');
    unpairArm = setTimeout(() => { unpairArm = null; btn.textContent = 'Unpair'; btn.classList.remove('confirming'); }, 3500);
    return;
  }
  clearTimeout(unpairArm); unpairArm = null; btn.textContent = 'Unpair'; btn.classList.remove('confirming');
  const oldID = DEVICE_ID;
  fetch(qs('/api/devices/remove'), { method: 'POST', headers: { 'Content-Type': 'application/json', ...authHeaders() }, body: JSON.stringify({ id: oldID }) }).catch(() => {});
  localStorage.removeItem('sonoris_key'); KEY = '';
  history.replaceState(null, '', location.pathname);
  showAuth('Unpaired. Enter a new PIN or access key.');
};
$('#installrow details')?.addEventListener('toggle', e => { if (e.target.open) setTimeout(() => e.target.scrollIntoView({ block: 'nearest', behavior: 'smooth' }), 60); });

let diagTimer = 0, lastDiagJSON = '', diagHiRes = [], diagPrevRx = 0, diagPrevAt = 0, diagLatestRTT = 0;
let diagWinLeadMin = Infinity, diagWinLeadMax = 0, diagWinGapMax = 0, diagWinBlipMs = 0, diagBucketAt = 0;

function recordHiResSample(leadMs, gapMs = 0, blipMs = 0, tgtMs = 680) {
  const now = performance.now();
  if (!diagBucketAt) diagBucketAt = now;
  if (leadMs >= 0) {
    diagWinLeadMin = Math.min(diagWinLeadMin, leadMs);
    diagWinLeadMax = Math.max(diagWinLeadMax, leadMs);
  }
  if (gapMs > diagWinGapMax) diagWinGapMax = gapMs;
  if (blipMs > diagWinBlipMs) diagWinBlipMs = blipMs;
  if (now - diagBucketAt >= 250) {
    diagHiRes.push({
      ts: Date.now(),
      leadMin: diagWinLeadMin === Infinity ? (leadMs || 0) : Math.round(diagWinLeadMin),
      leadMax: Math.round(diagWinLeadMax || leadMs || 0),
      tgt: Math.round(tgtMs || 680),
      gapMax: Math.round(diagWinGapMax),
      rtt: Math.round(diagLatestRTT || lastPingRTT || 0),
      blipMs: Math.round(diagWinBlipMs),
    });
    if (diagHiRes.length > 240) diagHiRes.shift();
    diagWinLeadMin = Infinity; diagWinLeadMax = 0; diagWinGapMax = 0; diagWinBlipMs = 0;
    diagBucketAt = now;
    if ($('#diagdetails')?.open && activeTab === 'settings') renderDiagChart();
  }
}

function renderDiagChart() {
  const svg = $('#diagchart'); if (!svg) return;
  const W = 320, H = 112, padL = 30, padR = 8, padT = 10, padB = 18;
  const plotW = W - padL - padR, plotH = H - padT - padB;
  const n = diagHiRes.length;
  const maxMs = Math.max(800, ...diagHiRes.map(p => Math.max(p.leadMax, p.gapMax, p.rtt, p.tgt || 0)));
  const xOf = i => padL + (n <= 1 ? plotW : (i / (n - 1)) * plotW);
  const yMs = v => padT + (1 - Math.max(0, Math.min(1, v / maxMs))) * plotH;
  const grid = [0, 0.5, 1].map(f => {
    const y = (padT + f * plotH).toFixed(1), val = Math.round((1 - f) * maxMs);
    return `<line x1="${padL}" y1="${y}" x2="${W - padR}" y2="${y}" stroke="currentColor" stroke-opacity=".10"/><text x="${padL - 4}" y="${(+y + 3).toFixed(1)}" text-anchor="end" font-size="8" fill="currentColor" opacity=".55">${val}</text>`;
  }).join('');
  if (!n) {
    svg.innerHTML = `${grid}<text x="${W / 2}" y="${H / 2}" text-anchor="middle" font-size="10" fill="currentColor" opacity=".45">Collecting 250 ms samples…</text>`;
    return;
  }
  const pathOf = fn => diagHiRes.map((p, i) => `${i === 0 ? 'M' : 'L'}${xOf(i).toFixed(1)} ${fn(p).toFixed(1)}`).join(' ');
  // Shaded min..max lead band so sub-second dips are NEVER averaged out
  const topPts = diagHiRes.map((p, i) => `${xOf(i).toFixed(1)} ${yMs(p.leadMax).toFixed(1)}`);
  const botPts = diagHiRes.map((p, i) => `${xOf(i).toFixed(1)} ${yMs(p.leadMin).toFixed(1)}`).reverse();
  const leadEnv = `M${topPts.join(' L')} L${botPts.join(' L')}Z`;
  const leadMinPath = pathOf(p => yMs(p.leadMin));
  const gapPath = pathOf(p => yMs(p.gapMax));
  const rttPath = pathOf(p => yMs(p.rtt));
  const tgt = diagHiRes[n - 1]?.tgt || 0;
  const tgtLine = tgt > 0 ? `<line x1="${padL}" y1="${yMs(tgt).toFixed(1)}" x2="${W - padR}" y2="${yMs(tgt).toFixed(1)}" stroke="#3b82f6" stroke-opacity=".45" stroke-dasharray="3 3"/>` : '';
  const blipTicks = diagHiRes.map((p, i) => p.blipMs >= 40
    ? `<line x1="${xOf(i).toFixed(1)}" y1="${padT}" x2="${xOf(i).toFixed(1)}" y2="${padT + plotH}" stroke="var(--destructive)" stroke-width="1.8" stroke-opacity=".88"/>`
    : '').join('');
  const spanS = Math.max(1, Math.round(n * 0.25));
  const axis = `<text x="${padL}" y="${H - 4}" font-size="8" fill="currentColor" opacity=".5">-${spanS}s</text><text x="${W - padR}" y="${H - 4}" text-anchor="end" font-size="8" fill="currentColor" opacity=".5">now (${Math.round(maxMs)}ms)</text>`;
  svg.innerHTML = `${grid}${tgtLine}${blipTicks}<path d="${leadEnv}" fill="#3b82f6" fill-opacity=".20"/><path d="${gapPath}" fill="none" stroke="#f59e0b" stroke-width="1.35" stroke-opacity=".88" stroke-linejoin="round"/><path d="${rttPath}" fill="none" stroke="#10b981" stroke-width="1.45" stroke-linejoin="round"/><path d="${leadMinPath}" fill="none" stroke="#3b82f6" stroke-width="1.85" stroke-linejoin="round"/>${axis}`;
}

function copyTextReliable(text) {
  let ok = false;
  try {
    const ta = document.createElement('textarea');
    ta.value = text;
    ta.contentEditable = 'true';
    ta.readOnly = false;
    ta.style.cssText = 'position:fixed;top:0;left:0;width:2px;height:2px;opacity:0.01;font-size:16px;pointer-events:none;border:0;padding:0;';
    document.body.appendChild(ta);
    ta.focus({ preventScroll: true });
    if (IS_IOS()) {
      const range = document.createRange();
      range.selectNodeContents(ta);
      const sel = window.getSelection();
      sel?.removeAllRanges();
      sel?.addRange(range);
      ta.setSelectionRange(0, text.length);
    } else {
      ta.select();
      ta.setSelectionRange(0, text.length);
    }
    ok = !!document.execCommand('copy');
    ta.remove();
  } catch {}
  if (ok) return Promise.resolve(true);
  if (navigator.clipboard?.writeText) {
    return navigator.clipboard.writeText(text).then(() => true).catch(() => false);
  }
  return Promise.resolve(false);
}

async function pollDiagnostics() {
  const det = $('#diagdetails');
  if (!det?.open || activeTab !== 'settings') { clearInterval(diagTimer); diagTimer = 0; return; }
  const t0 = performance.now();
  try {
    const [perf, dbg] = await Promise.all([api('/api/perf'), api('/api/stream-debug')]);
    const rtt = Math.round(performance.now() - t0);
    diagLatestRTT = rtt;
    const cs = window.__sonorisStreamStats;
    const ss = dbg.stats || perf.audioStream || {};
    const fp = perf.appleScript?.['as.fastPoll'];
    const now = performance.now();
    const curRx = streamOn ? (cs?.fragsRx ?? 0) : (ss.packetsSent ?? 0);
    const dtS = diagPrevAt ? Math.max(0.2, (now - diagPrevAt) / 1000) : 1;
    const pps = diagPrevAt ? Math.max(0, Math.round((curRx - diagPrevRx) / dtS)) : 0;
    diagPrevRx = curRx; diagPrevAt = now;

    if (!streamOn) {
      diagHiRes.push({ ts: Date.now(), leadMin: 0, leadMax: 0, tgt: 0, gapMax: ss.scMaxGapMs || 0, rtt, blipMs: 0 });
      if (diagHiRes.length > 240) diagHiRes.shift();
    }
    renderDiagChart();

    const avgRtt = diagHiRes.length ? Math.round(diagHiRes.reduce((s, p) => s + p.rtt, 0) / diagHiRes.length) : rtt;
    const mode = streamOn ? (cs?.label || cs?.mode || 'Lossless') : (ss.active ? 'Server active' : 'Idle (Mac)');
    const fmt = streamOn ? `${Math.round((ss.activeSampleRate || 48000) / 1000)} kHz · ${cs?.bitrateKbps || 1536} kbps` : `${Math.round((ss.activeSampleRate || 48000) / 1000)} kHz native`;
    const lead = streamOn ? `${cs?.leadMs ?? 0} / ${cs?.targetMs ?? 680} ms` : '—';
    const mb = ((cs?.bytesRx ?? 0) / 1048576).toFixed(2);
    const rx = streamOn ? `${curRx} (${mb} MB)` : '—';
    const blips = cs?.blips ?? 0, maxSlip = cs?.maxSlipMs ?? 0, maxGap = cs?.maxFragGapMs ?? 0;
    const und = cs?.underruns ?? 0, drp = ss.packetsDropped ?? 0;
    const cards = [
      ['Stream', mode, streamOn ? 'ok' : ''],
      ['Format', fmt, ''],
      ['Buffer Lead / Tgt', lead, (cs?.leadMs ?? 0) > 220 ? 'ok' : (streamOn ? 'warn' : '')],
      ['Audio Blips / Max Slip', `${blips} (${maxSlip} ms)`, blips > 0 ? 'warn' : 'ok'],
      ['Max Frag Gap', streamOn ? `${maxGap} ms` : '—', maxGap > 240 ? 'warn' : (streamOn ? 'ok' : '')],
      ['Underruns / Drops', `${und} / ${drp}`, (und > 0 || drp > 0) ? 'warn' : 'ok'],
      ['Packets Rx / Rate', streamOn ? `${rx} · ${pps}/s` : '—', ''],
      ['API RTT (avg)', `${rtt} ms (${avgRtt})`, rtt < 100 ? 'ok' : 'warn'],
      ['Mac Poll (avg/last)', fp ? `${fp.avgMs.toFixed(0)} / ${fp.lastMs.toFixed(0)} ms` : '—', ''],
      ['Capture Gap Max', `${ss.scMaxGapMs ?? 0} ms (${ss.scGapsOver45ms ?? 0})`, (ss.scMaxGapMs ?? 0) > 45 ? 'warn' : ''],
      ['Queue / Shuffle', `${S.q?.ids?.length || 0} · ${S.s.shuffle ? 'Shuffled' : 'Order'}`, ''],
      ['WebSocket / Clients', `${ws?.readyState === 1 ? 'Live' : 'Off'} · ${ss.clients ?? 0} audio`, ws?.readyState === 1 ? 'ok' : 'warn'],
      ['DSP Engine', perf.permissions?.dspLive ? 'Studio 32-bit Tap' : 'Music EQ', perf.permissions?.dspLive ? 'ok' : ''],
      ['Build / Cache', 'v2.1.0 · sw-v21', ''],
    ];
    $('#diaggrid').innerHTML = cards.map(([k, v, cls]) => `<div class="diag-stat"><div class="diag-k">${esc(k)}</div><div class="diag-v ${cls}">${esc(v)}</div></div>`).join('');
    const evs = (dbg.events || []).slice(-12).reverse();
    $('#diaglog').textContent = evs.length
      ? evs.map(e => `${new Date(e.ts).toTimeString().slice(0, 8)} [${e.src}] ${e.ev}${e.slipMs != null ? ` slip=${e.slipMs}ms` : ''}${e.leadMs != null ? ` lead=${e.leadMs}ms` : ''}${e.underruns != null ? ` und=${e.underruns}` : ''}${e.fragsRx != null ? ` rx=${e.fragsRx}` : ''}`).join('\n')
      : 'No stream events yet.';
    lastDiagJSON = JSON.stringify({ build: 'v2.1.0', rttMs: rtt, avgRttMs: avgRtt, pps, hiRes250ms: diagHiRes, clientStream: cs, serverStats: ss, appleScript: perf.appleScript, recentEvents: evs }, null, 2);
  } catch (e) {
    $('#diaglog').textContent = `Telemetry error: ${e.message || e}`;
  }
}
$('#diagdetails')?.addEventListener('toggle', e => {
  clearInterval(diagTimer); diagTimer = 0;
  if (e.target.open) {
    pollDiagnostics();
    diagTimer = setInterval(pollDiagnostics, 500);
    setTimeout(() => e.target.scrollIntoView({ block: 'start', behavior: 'smooth' }), 90);
  }
});
$('#diagreset')?.addEventListener('click', () => {
  diagHiRes = []; diagPrevAt = 0; diagBucketAt = 0;
  if (window.__sonorisStreamStats) { window.__sonorisStreamStats.blips = 0; window.__sonorisStreamStats.maxSlipMs = 0; window.__sonorisStreamStats.maxFragGapMs = 0; }
  renderDiagChart(); toast('Telemetry cleared');
});
$('#diagcopy')?.addEventListener('click', () => {
  const payload = lastDiagJSON || JSON.stringify({ build: 'v2.1.0', hiRes250ms: diagHiRes, clientStream: window.__sonorisStreamStats || null }, null, 2);
  copyTextReliable(payload).then(ok => toast(ok ? 'Diagnostics JSON copied' : 'Clipboard blocked by browser'));
});

let lastTransPref = localStorage.getItem('sonoris_last_trans') || 'automix';
const syncAutoMixUI = () => {
  const m = S.s.autoMix || 'off', sec = +S.s.crossfadeSec || 6;
  if (m === 'crossfade' || m === 'automix') {
    lastTransPref = m;
    try { localStorage.setItem('sonoris_last_trans', m); } catch {}
  }
  const qm = $('#qautomix');
  if (qm) {
    qm.classList.toggle('on', m !== 'off');
    const dispMode = m === 'off' ? lastTransPref : m;
    const lab = qm.querySelector('span'); if (lab) lab.textContent = dispMode === 'crossfade' ? 'Fade' : 'Mix';
    qm.setAttribute('aria-label', m === 'crossfade' ? `Crossfade ${sec}s` : (m === 'automix' ? 'AutoMix on' : `${dispMode === 'crossfade' ? 'Crossfade' : 'AutoMix'} off`));
  }
  syncSeg($('#automixseg'), m, 'am');
  const cfRow = $('#crossfaderow'), wasHidden = cfRow.hidden;
  cfRow.hidden = m !== 'crossfade'; $('#crossfadeval').textContent = `${sec} s`;
  if (wasHidden && !cfRow.hidden) { requestAnimationFrame(() => LiquidGL.resizeAll()); setTimeout(() => cfRow.scrollIntoView({ block: 'nearest', behavior: 'smooth' }), 60); }
  if (!held($('#crossfadesec'))) { $('#crossfadesec').value = sec; setFill($('#crossfadesec')); }
};
const setAutoMix = p => {
  if (p.mode) {
    S.s.autoMix = p.mode;
    if (p.mode === 'crossfade' || p.mode === 'automix') {
      lastTransPref = p.mode;
      try { localStorage.setItem('sonoris_last_trans', p.mode); } catch {}
    }
  }
  if (p.seconds !== undefined) S.s.crossfadeSec = p.seconds;
  syncAutoMixUI();
  if (!wsCmd('automix', p)) api('/api/automix', { method: 'POST', body: JSON.stringify(p) }).catch(() => {});
};
$('#qautomix').onclick = () => {
  const cur = S.s.autoMix || 'off';
  const next = cur === 'off' ? (lastTransPref === 'crossfade' ? 'crossfade' : 'automix') : 'off';
  setAutoMix({ mode: next });
  toast(next === 'crossfade' ? 'Crossfade on' : next === 'automix' ? 'AutoMix on' : 'Transitions off');
};
on($('#automixseg'), 'click', 'button[data-am]', (_, b) => setAutoMix({ mode: b.dataset.am }));
$('#crossfadesec').addEventListener('input', e => setAutoMix({ seconds: +e.target.value }));

/* ============ Apple Music Remote (DACP) Pairing Row ============ */
let dacpState = { paired: false, connected: false, pin: null }, dacpPollT = 0;
function updateDACPUI(st) {
  if (!st) return;
  dacpState = { paired: !!st.paired, connected: !!st.connected, pin: st.pin || null };
  const sub = $('#dacpsub'), btn = $('#dacpbtn');
  if (!sub || !btn) return;
  if (dacpState.connected) {
    sub.textContent = 'Connected · instant background queue control';
    btn.hidden = true;
    clearInterval(dacpPollT); dacpPollT = 0;
  } else if (dacpState.pin) {
    sub.textContent = `In Music sidebar → Devices → Sonoris → enter ${dacpState.pin}`;
    btn.textContent = 'Refresh';
    btn.hidden = false;
  } else if (dacpState.paired) {
    sub.textContent = 'Paired · open Apple Music on your Mac to connect';
    btn.hidden = true;
    clearInterval(dacpPollT); dacpPollT = 0;
  } else {
    sub.textContent = 'Pair once for instant background queue reordering';
    btn.textContent = 'Pair';
    btn.hidden = false;
  }
}
async function pollDACPStatus() {
  const wasPairing = !!dacpState.pin;
  try {
    const st = await api('/api/dacp/status');
    updateDACPUI(st);
    if (st.paired) {
      clearInterval(dacpPollT); dacpPollT = 0;
      if (wasPairing) toast('Apple Music Remote paired');
    }
  } catch {}
}
$('#dacpbtn')?.addEventListener('click', async () => {
  if (dacpState.pin) { pollDACPStatus(); return; }
  try {
    const r = await api('/api/dacp/pair', { method: 'POST' });
    if (r?.pin) {
      updateDACPUI({ paired: false, connected: false, pin: r.pin });
      clearInterval(dacpPollT);
      dacpPollT = setInterval(pollDACPStatus, 1800);
      toast(`Enter ${r.pin} in Apple Music → Devices → Sonoris`, 5000);
    } else toast('Could not start Remote pairing');
  } catch { toast('Could not start Remote pairing'); }
});

let renameId = null; $('#renamecancel').onclick = () => renDlg.close();
$('#renameform').addEventListener('submit', e => {
  e.preventDefault(); const n = $('#renameinput').value.trim(), id = renameId; renDlg.close();
  if (id && n) api('/api/devices/rename', { method: 'POST', body: JSON.stringify({ id, name: n }) }).then(loadDevices);
});
async function loadDevices() {
  try {
    const devs = await api('/api/devices'); lastDevicesAt = Date.now(); $('#devcount').textContent = devs.length;
    $('#deviceslist').innerHTML = devs.length ? devs.map(d => {
      const subParts = d.name.toLowerCase().includes((d.platform || '').toLowerCase()) ? [d.transport] : [d.platform, d.browser, d.transport];
      return `<div class="dev-row" data-id="${esc(d.id)}" data-name="${esc(d.name)}"><span class="dev-dot ${d.online ? 'on' : ''}"></span><div class="dev-meta"><div class="dev-name">${esc(d.name)} ${d.id === DEVICE_ID ? '<span class="dev-badge">This device</span>' : ''} ${d.pwa ? '<span class="dev-badge">App</span>' : ''}</div><div class="dev-sub">${esc(subParts.filter(Boolean).join(' · '))}</div></div><div class="dev-btns"><button type="button" class="pill-btn sm" data-da="rename">Rename</button>${d.id === DEVICE_ID ? '' : '<button type="button" class="pill-btn sm destructive" data-da="remove">Remove</button>'}</div></div>`;
    }).join('') : '<div class="set-row"><span class="set-sub">No paired devices.</span></div>';
  } catch {}
}
let devRemoveArm = new Map();
on($('#deviceslist'), 'click', 'button[data-da]', (_, b) => {
  const row = b.closest('.dev-row');
  if (b.dataset.da === 'rename') { renameId = row.dataset.id; $('#renameinput').value = row.dataset.name; renDlg.showModal(); setTimeout(() => $('#renameinput').select(), 30); }
  else {
    const id = row.dataset.id;
    if (!devRemoveArm.has(id)) {
      b.textContent = 'Confirm?'; b.classList.add('confirming');
      const tm = setTimeout(() => { devRemoveArm.delete(id); b.textContent = 'Remove'; b.classList.remove('confirming'); }, 3500);
      devRemoveArm.set(id, tm);
      return;
    }
    clearTimeout(devRemoveArm.get(id)); devRemoveArm.delete(id);
    b.textContent = 'Remove'; b.classList.remove('confirming');
    row.style.opacity = '.4'; row.style.pointerEvents = 'none';
    api('/api/devices/remove', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ id }) })
      .then(devs => {
        if (Array.isArray(devs)) { $('#devcount').textContent = devs.length; loadDevices(); }
        else loadDevices();
      })
      .catch(() => { row.style.opacity = ''; row.style.pointerEvents = ''; toast('Could not remove device'); });
  }
});

/* ============ 1:1 Apple Music Live Synced Lyrics ============ */
let lyricsOpen = false, lyricsData = null, lyricsLastIdx = -2, lyricsRAF = 0, lyricsUserScrollUntil = 0;
let lyricsItems = [], lyricsEls = [], lyricsWordSets = [];

function updateLyricsHeader(t) {
  const art = $('#lyrart'), ti = $('#lyrtitle'), ar = $('#lyrartist');
  if (!ti || !ar) return;
  ti.textContent = t ? t.n : 'Not playing';
  ar.textContent = t ? `${t.a}${t.al ? ' · ' + t.al : ''}` : '';
  if (art) { if (t) { art.src = artURL(t.pl, t.id, 160); art.style.visibility = ''; } else { art.removeAttribute('src'); art.style.visibility = 'hidden'; } }
}

function onLyricsPayload(p) {
  if (!p || !S.tr || !p.trackId || p.trackId !== S.tr.id) return;
  lyricsData = p;
  if (lyricsOpen) renderLyrics();
}

async function fetchLyricsNow() {
  const box = $('#lyrlines');
  if (!S.tr) {
    lyricsData = null; lyricsItems = []; lyricsEls = []; lyricsWordSets = [];
    if (box) box.innerHTML = '<div class="lyr-empty">Nothing playing.</div>';
    return;
  }
  const tid = S.tr.id;
  if (box && (!lyricsData || lyricsData.trackId !== tid)) box.innerHTML = '<div class="lyr-empty">Loading live lyrics…</div>';
  try {
    const p = await api('/api/lyrics');
    if (S.tr?.id === tid) onLyricsPayload(p);
  } catch { if (lyricsOpen && box && S.tr?.id === tid) box.innerHTML = '<div class="lyr-empty">No lyrics available for this song.</div>'; }
}

function renderLyrics() {
  const box = $('#lyrlines'); if (!box) return;
  lyricsLastIdx = -2; lyricsItems = []; lyricsEls = []; lyricsWordSets = [];
  lyricsUserScrollUntil = 0;
  const sc = $('#lyrscroll');
  if (sc) { sc.classList.remove('user-scrolling'); sc.scrollTop = 0; }
  const emptyLyricsHTML = (title, sub) => `<div class="lyr-empty"><div class="lyr-empty-glyph">${svgIcon('i-lyrics', 38)}</div><div class="lyr-empty-title">${esc(title)}</div><div>${esc(sub)}</div></div>`;
  if (!S.tr) {
    box.innerHTML = emptyLyricsHTML('Nothing Playing', 'Pick a song in Library to view live lyrics.');
    return;
  }
  const p = lyricsData;
  if (!p || !Array.isArray(p.lines) || !p.lines.length || p.sync === 'none') {
    box.innerHTML = emptyLyricsHTML('No Lyrics Available', 'Synced or plain lyrics weren’t found for this track.');
    return;
  }
  const hasRealTs = p.lines.some(ln => (ln.s || 0) > 0);
  const effectiveSync = (p.sync !== 'plain' && !hasRealTs) ? 'plain' : p.sync;
  const isSyl = effectiveSync === 'syllable', isLine = effectiveSync === 'line', isPlain = effectiveSync === 'plain';
  if (sc) {
    sc.classList.toggle('is-plain-mode', isPlain);
    sc.scrollTop = 0;
  }
  // Build unified timeline with 1:1 Apple Music instrumental interlude dot markers (•••)
  const items = [];
  if (!isPlain && p.lines[0].s >= 2200) {
    items.push({ kind: 'dots', s: 0, e: p.lines[0].s });
  }
  for (let i = 0; i < p.lines.length; i++) {
    const ln = p.lines[i];
    const nextS = i + 1 < p.lines.length ? p.lines[i + 1].s : ((S.tr?.d || 0) * 1000 || (ln.e || ln.s + 4000));
    const lnEnd = ln.e > ln.s ? ln.e : Math.min(nextS, ln.s + 5000);
    items.push({ kind: 'line', ln, s: ln.s || 0, e: lnEnd, lineIdx: i });
    if (!isPlain && i + 1 < p.lines.length && nextS - lnEnd >= 4200) {
      items.push({ kind: 'dots', s: lnEnd, e: nextS });
    }
  }
  lyricsItems = items;
  const numMs = v => { const n = Number(v); return Number.isFinite(n) && n >= 0 ? Math.round(n) : 0; };
  box.innerHTML = items.map((it, idx) => {
    if (it.kind === 'dots') {
      return `<div class="lyr-interlude" data-idx="${idx}" data-s="${numMs(it.s)}" data-e="${numMs(it.e)}" data-dist="2" aria-label="Instrumental interlude"><i></i><i></i><i></i></div>`;
    }
    const ln = it.ln;
    const cls = ['lyr-line', ln.right ? 'is-right' : '', isLine ? 'is-line-sync' : '', isPlain ? 'is-plain' : ''].filter(Boolean).join(' ');
    let inner = '';
    if (isSyl && Array.isArray(ln.words) && ln.words.length) {
      inner = ln.words.map((w, wi) => {
        const sp = (!w.p && wi < ln.words.length - 1) ? ' ' : '';
        return `<span class="lyr-w" data-s="${numMs(w.s)}" data-e="${numMs(w.e)}">${esc(w.t)}${sp}</span>`;
      }).join('');
    } else {
      inner = esc(ln.text || '');
    }
    if (ln.bg?.length) {
      inner += `<span class="lyr-bg-line">${ln.bg.map((w, wi) => `<span class="lyr-w" data-s="${numMs(w.s)}" data-e="${numMs(w.e)}">${esc(w.t)}${(!w.p && wi < ln.bg.length - 1) ? ' ' : ''}</span>`).join('')}</span>`;
    } else if (ln.bgText) {
      inner += `<span class="lyr-bg-line">${esc(ln.bgText)}</span>`;
    }
    return `<button type="button" class="${cls}" data-idx="${numMs(it.lineIdx)}" data-s="${numMs(ln.s)}" data-e="${numMs(it.e)}" data-dist="3">${inner}</button>`;
  }).join('');
  lyricsEls = [...box.children];
  lyricsWordSets = lyricsEls.map(el => el.classList.contains('lyr-line')
    ? [...el.querySelectorAll('.lyr-w')].map(w => ({ el: w, s: +w.dataset.s || 0, e: Math.max((+w.dataset.s || 0) + 60, +w.dataset.e || 0) }))
    : []);
  updateLyricsFrame(true);
  kickLyricsLoop();
}

function updateLyricsFrame(forceScroll = false) {
  const p = lyricsData;
  if (!lyricsOpen || !S.tr || !p || p.sync === 'plain' || p.sync === 'none' || !lyricsEls.length) return;
  if (lyricsItems.every(it => (it.s || 0) <= 0)) return;
  const nowMs = currentPosMs();
  let active = 0;
  const lineLead = p.sync === 'line' ? 240 : 120;
  for (let i = 0; i < lyricsItems.length; i++) {
    const it = lyricsItems[i];
    const lead = it.kind === 'line' ? lineLead : 0;
    if (nowMs >= it.s - lead) active = i;
    else break;
  }
  if (active !== lyricsLastIdx || forceScroll) {
    lyricsLastIdx = active;
    for (let i = 0; i < lyricsEls.length; i++) {
      const el = lyricsEls[i], d = Math.min(3, Math.abs(i - active));
      el.dataset.dist = String(d);
      el.dataset.past = i < active ? '1' : '0';
      if (i !== active && lyricsWordSets[i]?.length) {
        const done = i < active ? '1' : '0';
        for (const w of lyricsWordSets[i]) { w.el.style.setProperty('--wp', done); w.el.style.setProperty('--wl', '0'); delete w.el.dataset.lit; w._lp = undefined; }
      }
    }
    const sc = $('#lyrscroll'), targetEl = lyricsEls[active];
    if (sc && targetEl && (forceScroll || performance.now() > lyricsUserScrollUntil)) {
      // Read offsetTop instead of getBoundingClientRect() to avoid forced synchronous reflow after dataset mutations
      const relTop = Math.max(0, targetEl.offsetTop - ($('#lyrlines')?.offsetTop || 0));
      const anchor = sc.clientHeight * 0.26;
      const top = (active === 0 || relTop <= anchor) ? 0 : Math.max(0, relTop - anchor);
      lyricsAutoScrollUntil = performance.now() + 900;
      sc.scrollTo({ top, behavior: forceScroll ? 'auto' : 'smooth' });
    }
  }
  const curItem = lyricsItems[active];
  if (curItem?.kind === 'dots') {
    const prog = Math.max(0, Math.min(1, (nowMs - curItem.s) / Math.max(400, curItem.e - curItem.s)));
    const pulse = 0.5 + 0.5 * Math.sin(performance.now() * 0.0045);
    const dots = lyricsEls[active].children;
    for (let k = 0; k < 3; k++) {
      const dProg = Math.max(0, Math.min(1, (prog - k * 0.30) / 0.36));
      const alpha = 0.24 + dProg * 0.76 * (0.86 + 0.14 * pulse);
      const scale = 0.84 + dProg * 0.22 + (dProg > 0.05 && dProg < 0.98 ? pulse * 0.08 : 0);
      dots[k].style.setProperty('--da', alpha.toFixed(3));
      dots[k].style.setProperty('--ds', scale.toFixed(3));
    }
  } else if (p.sync === 'syllable' && lyricsWordSets[active]?.length) {
    for (const w of lyricsWordSets[active]) {
      const prog = Math.max(0, Math.min(1, (nowMs - w.s) / Math.max(40, w.e - w.s)));
      const pKey = Math.round(prog * 200);
      if (w._lp === pKey) continue;
      w._lp = pKey;
      const lift = prog > 0 && prog < 1 ? Math.sin(prog * Math.PI) : 0;
      w.el.style.setProperty('--wp', prog.toFixed(3));
      w.el.style.setProperty('--wl', lift.toFixed(3));
      if (prog > 0.04) w.el.dataset.lit = '1'; else delete w.el.dataset.lit;
    }
  }
}

function kickLyricsLoop() {
  if (lyricsRAF) return;
  if (!lyricsOpen || S.s.state !== 'playing') { updateLyricsFrame(false); return; }
  const step = () => {
    lyricsRAF = 0;
    if (!lyricsOpen) return;
    updateLyricsFrame(false);
    if (S.s.state === 'playing') lyricsRAF = requestAnimationFrame(step);
  };
  lyricsRAF = requestAnimationFrame(step);
}

function setLyricsOpen(open) {
  lyricsOpen = !!open;
  $('#view-now')?.classList.toggle('lyrics-open', lyricsOpen);
  $('#lyricslayer').hidden = !lyricsOpen;
  $('#nplyricsbtn')?.classList.toggle('on', lyricsOpen);
  document.body.classList.toggle('lyrics-open', lyricsOpen);
  document.body.classList.toggle('lyrics-mobile', lyricsOpen);
  orbGLs.forEach(o => { o.markDirty(); LiquidGL.kick(o); });
  if (lyricsOpen) {
    updateLyricsHeader(S.tr);
    if (lyricsData && lyricsData.trackId === S.tr?.id) {
      // Layer is now visible, so sc.clientHeight and targetEl.offsetTop are real -> instant frame-1 snap-scroll & unblur!
      renderLyrics();
    } else {
      fetchLyricsNow();
    }
    renderSeek(true);
    requestAnimationFrame(() => { LiquidGL.resizeAll(); renderSeek(true); if (lyricsEls.length) updateLyricsFrame(true); });
    kickLyricsLoop();
  } else {
    if (lyricsRAF) { cancelAnimationFrame(lyricsRAF); lyricsRAF = 0; }
    requestAnimationFrame(() => LiquidGL.resizeAll());
  }
}

$('#nplyricsbtn')?.addEventListener('click', () => setLyricsOpen(!lyricsOpen));
$('#lyrclose')?.addEventListener('click', () => setLyricsOpen(false));
$('#lyrpp')?.addEventListener('click', togglePlay);
$('#lyrprev')?.addEventListener('click', () => skipTrack(-1));
$('#lyrnext')?.addEventListener('click', () => skipTrack(1));
on($('#lyrlines'), 'click', '.lyr-line', (_, btn) => {
  if (!lyricsData || lyricsData.sync === 'plain' || lyricsData.sync === 'none' || !S.tr) return;
  const ms = +btn.dataset.s || 0;
  S.s.pos = ms / 1000; posAnchorPos = S.s.pos; posAnchorAt = performance.now();
  seekLock = Date.now() + 1400; lyricsUserScrollUntil = 0;
  control('seek', S.s.pos); renderSeek(true); updateLyricsFrame(true);
});
let lyricsAutoScrollUntil = 0;
(() => {
  const sc = $('#lyrscroll'); let tm = 0;
  const onUser = () => {
    lyricsUserScrollUntil = performance.now() + 4200;
    sc?.classList.add('user-scrolling');
    clearTimeout(tm);
    tm = setTimeout(() => {
      sc?.classList.remove('user-scrolling');
      lyricsUserScrollUntil = 0;
      // Smoothly return viewport to the currently singing lyric line!
      const targetEl = lyricsEls[lyricsLastIdx];
      if (lyricsOpen && sc && targetEl) {
        const relTop = Math.max(0, targetEl.offsetTop - ($('#lyrlines')?.offsetTop || 0));
        const anchor = sc.clientHeight * 0.26;
        const top = (lyricsLastIdx === 0 || relTop <= anchor) ? 0 : Math.max(0, relTop - anchor);
        lyricsAutoScrollUntil = performance.now() + 900;
        sc.scrollTo({ top, behavior: 'smooth' });
      }
    }, 4200);
  };
  sc?.addEventListener('wheel', onUser, { passive: true });
  sc?.addEventListener('touchstart', onUser, { passive: true });
  sc?.addEventListener('scroll', () => { if (performance.now() > lyricsAutoScrollUntil) onUser(); }, { passive: true });
})();

/* ============ AirPlay & 24-bit Lossless Audio Stream + Telemetry ============ */
const SELF_LABEL = () => /iPhone|iPad|iPod|Android/i.test(navigator.userAgent) ? 'This phone' : 'This browser';
let streamOn = false, streamLosslessWS = null, streamMS = null, streamMSURL = null, streamSB = null, streamLogTimer = 0, streamStatsTimer = 0, streamWatchTimer = 0, streamHiResTimer = 0;
let streamCtx = null, streamGain = null, streamDest = null, streamPCMWS = null, streamWorkletNode = null;
let streamLogQ = [];
let localVol = Math.max(0, Math.min(100, +(localStorage.getItem('sonoris_local_vol') ?? 100) || 100)), localMute = false;
let streamMeta = { permissionOK: true, lossless: true }, apList = [];

function logStreamEvent(type, extra = {}) {
  streamLogQ.push({ ts: Date.now(), ev: type, did: DEVICE_ID.slice(0, 8), ...extra });
  if (streamLogQ.length >= 16) flushStreamLogs();
}
function flushStreamLogs() {
  if (!streamLogQ.length || !KEY) return;
  const batch = streamLogQ.splice(0, 40);
  try {
    fetch(qs('/api/stream-log'), {
      method: 'POST', keepalive: true,
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify({ events: batch }),
    }).catch(() => {});
  } catch {}
}

function applyLocalStreamVol() {
  const g = localMute ? 0 : Math.pow(Math.max(0, Math.min(100, localVol)) / 100, 1.5);
  if (streamGain && streamCtx) {
    try { streamGain.gain.setTargetAtTime(g, streamCtx.currentTime, 0.015); } catch {}
  }
  const au = $('#liveaudio');
  if (au && streamOn) {
    try { au.muted = !!localMute; if (!streamGain) au.volume = g; } catch {}
  }
}
const updateAirPlayBtn = () => {
  const sel = apList.find(d => d.selected);
  const label = streamOn ? SELF_LABEL() : (sel ? sel.name : 'Mac');
  const ol = $('#npoutlabel'); if (ol) ol.textContent = label;
  $('#npairplay')?.classList.toggle('on', streamOn || !!sel && sel.source === 'airplay');
};
const stopStream = () => {
  const wasOn = streamOn;
  streamOn = false;
  clearInterval(streamLogTimer); streamLogTimer = 0;
  clearInterval(streamStatsTimer); streamStatsTimer = 0;
  clearInterval(streamHiResTimer); streamHiResTimer = 0;
  clearTimeout(streamWatchTimer); streamWatchTimer = 0;
  if (wasOn) { logStreamEvent('stop', window.__sonorisStreamStats || {}); flushStreamLogs(); }
  window.__sonorisStreamStats = null;
  if (streamLosslessWS) { streamLosslessWS.onclose = streamLosslessWS.onerror = streamLosslessWS.onmessage = null; try { streamLosslessWS.close(); } catch {} streamLosslessWS = null; }
  if (streamPCMWS) { streamPCMWS.onclose = streamPCMWS.onerror = streamPCMWS.onmessage = null; try { streamPCMWS.close(); } catch {} streamPCMWS = null; }
  if (streamWorkletNode) { try { streamWorkletNode.disconnect(); } catch {} streamWorkletNode = null; }
  if (streamGain) { try { streamGain.disconnect(); } catch {} streamGain = null; }
  streamDest = null;
  if (streamCtx) { try { streamCtx.close(); } catch {} streamCtx = null; }
  streamSB = null;
  if (streamMS) { try { if (streamMS.readyState === 'open') streamMS.endOfStream(); } catch {} streamMS = null; }
  if (streamMSURL) { try { URL.revokeObjectURL(streamMSURL); } catch {} streamMSURL = null; }
  const au = $('#liveaudio');
  if (au) { au.onwaiting = au.onstalled = au.onplaying = au.onerror = null; au.pause(); au.loop = false; au.playbackRate = 1.0; au.srcObject = null; au.removeAttribute('src'); }
  updateAirPlayBtn(); renderPlayer();
};
const STREAM_WORKLET_CODE = `class SonorisJitter extends AudioWorkletProcessor {
  constructor() {
    super();
    this.cap = 65536; this.mask = 65535;
    this.bufL = new Float32Array(65536); this.bufR = new Float32Array(65536);
    this.wr = 0; this.rd = 0; this.primed = false; this.target = 13440;
    this.fade = 0; this.lastL = 0; this.lastR = 0; this.underruns = 0; this.tick = 0;
    this.port.onmessage = e => {
      const { l, r, tgt } = e.data; if (!l) return;
      const n = l.length;
      if (tgt) this.target = tgt;
      const fill = this.wr - Math.floor(this.rd);
      if (fill + n >= this.cap - 512) { this.rd = this.wr - this.target; }
      for (let i = 0; i < n; i++) { const idx = this.wr & this.mask; this.bufL[idx] = l[i]; this.bufR[idx] = r[i]; this.wr++; }
    };
  }
  process(_, outputs) {
    const out = outputs[0]; if (!out || !out[0]) return true;
    const oL = out[0], oR = out[1] || out[0], len = oL.length;
    const fill = this.wr - this.rd;
    if (!this.primed) {
      if (fill >= this.target) { this.primed = true; this.fade = 0; }
      else { oL.fill(0); if (oR !== oL) oR.fill(0); return true; }
    }
    if (fill < len + 16) {
      this.underruns++;
      this.target = Math.min(26400, this.target + 2400);
      for (let i = 0; i < len; i++) { const g = Math.max(0, 1 - i / len); oL[i] = this.lastL * g; if (oR !== oL) oR[i] = this.lastR * g; }
      this.lastL = this.lastR = 0; this.primed = false;
      this.port.postMessage({ underruns: this.underruns, fillMs: 0, targetMs: Math.round(this.target / 48) });
      return true;
    }
    const err = fill - this.target;
    const rate = Math.max(0.994, Math.min(1.006, 1.0 + err * 0.0000014));
    for (let i = 0; i < len; i++) {
      const i0 = Math.floor(this.rd), frac = this.rd - i0;
      const a = i0 & this.mask, b = (i0 + 1) & this.mask;
      let sL = this.bufL[a] + (this.bufL[b] - this.bufL[a]) * frac;
      let sR = this.bufR[a] + (this.bufR[b] - this.bufR[a]) * frac;
      if (this.fade < 192) { const g = this.fade++ / 192; sL *= g; sR *= g; }
      oL[i] = sL; if (oR !== oL) oR[i] = sR;
      this.lastL = sL; this.lastR = sR; this.rd += rate;
    }
    if ((++this.tick & 31) === 0) this.port.postMessage({ underruns: this.underruns, fillMs: +(fill / 48).toFixed(1), targetMs: Math.round(this.target / 48) });
    return true;
  }
}
registerProcessor('sonoris-jitter', SonorisJitter);`;

function buildLosslessCandidates() {
  const MS = window.ManagedMediaSource || window.MediaSource;
  if (!MS || typeof MS.isTypeSupported !== 'function') return [];
  const preferALAC = IS_IOS() || !!window.ManagedMediaSource;
  const order = preferALAC
    ? [
        { codec: 'alac', mime: 'audio/mp4; codecs="alac"', path: '/ws-audio-alac', label: '24-bit ALAC' },
        { codec: 'flac', mime: 'audio/mp4; codecs="fLaC"', path: '/ws-audio-flac', label: '24-bit FLAC' },
      ]
    : [
        { codec: 'flac', mime: 'audio/mp4; codecs="fLaC"', path: '/ws-audio-flac', label: '24-bit FLAC' },
        { codec: 'flac', mime: 'audio/mp4; codecs="flac"', path: '/ws-audio-flac', label: '24-bit FLAC' },
        { codec: 'alac', mime: 'audio/mp4; codecs="alac"', path: '/ws-audio-alac', label: '24-bit ALAC' },
      ];
  const seen = new Set(), out = [];
  for (const c of order) {
    if (!seen.has(c.codec) && MS.isTypeSupported(c.mime)) { seen.add(c.codec); out.push(c); }
  }
  return out;
}

async function startLosslessFMP4Stream(candidates, idx = 0) {
  const MS = window.ManagedMediaSource || window.MediaSource;
  const au = $('#liveaudio');
  const cand = candidates?.[idx];
  if (!MS || !au || !cand) return false;

  const isManaged = !!window.ManagedMediaSource;
  const stStats = {
    mode: `${isManaged ? 'managed-mse' : 'mse'}-${cand.codec}-lossless`,
    codec: cand.codec, label: cand.label, mime: cand.mime,
    fragsRx: 0, bytesRx: 0, stalls: 0, underruns: 0, blips: 0, maxSlipMs: 0, maxFragGapMs: 0,
    leadMs: 0, targetMs: 680,
    currentTime: 0, bitrateKbps: 0, startedAt: Date.now(), playing: false, lossless: true,
  };
  streamOn = true; window.__sonorisStreamStats = stStats;
  const ms = new MS();
  streamMS = ms;
  const msURL = URL.createObjectURL(ms);
  streamMSURL = msURL;
  au.setAttribute('disableremoteplayback', '');
  au.disableRemotePlayback = true;
  au.preload = 'auto';
  au.loop = false;
  au.playbackRate = 1.0;
  au.srcObject = null;
  applyLocalStreamVol();
  logStreamEvent('lossless_start', { mode: stStats.mode, codec: cand.codec, mime: cand.mime, ios: IS_IOS(), pwa: IS_PWA() });

  let failedOver = false;
  const failover = reason => {
    if (failedOver || !streamOn || streamMS !== ms) return;
    failedOver = true;
    logStreamEvent('lossless_failover', { from: cand.codec, reason, fragsRx: stStats.fragsRx, cur: +(au.currentTime || 0).toFixed(3) });
    stopStream();
    if (idx + 1 < candidates.length) {
      startLosslessFMP4Stream(candidates, idx + 1);
    } else {
      Promise.resolve(startPCMStream()).then(ok => { if (!ok && !streamOn) startWAVStream(); });
    }
  };

  // Hold initial ~680 ms (~8 fragments) before feeding SourceBuffer so AVPlayer NEVER starts at a 150 ms puddle!
  const PREBUF_FRAGS = 8;
  let initSeg = null, initAppended = false, prebufReady = false;
  const q = [];
  let sb = null, playAttempted = false, lastPruneAt = 0, lastFragAt = 0;
  const flushQ = () => {
    if (!streamOn || streamMS !== ms || !sb || sb.updating) return;
    if (ms.readyState !== 'open') return;
    if (!initAppended && initSeg) {
      initAppended = true;
      try { sb.appendBuffer(initSeg); } catch (e) { logStreamEvent('sb_init_append_err', { msg: String(e?.message || e) }); failover('sb_init_append_err'); }
      return;
    }
    if (!initAppended || !q.length) return;
    if (!prebufReady) {
      if (q.length < PREBUF_FRAGS) return;
      prebufReady = true;
    }
    const nextBuf = q.shift();
    try {
      sb.appendBuffer(nextBuf);
    } catch (e) {
      logStreamEvent('sb_append_err', { codec: cand.codec, msg: String(e?.message || e), qLen: q.length });
      if (e?.name === 'QuotaExceededError' && au.buffered.length) {
        q.unshift(nextBuf);
        try { sb.remove(0, Math.max(0, au.currentTime - 10)); } catch {}
      } else {
        failover('sb_append_err');
      }
    }
  };
  let lastGapJumpAt = 0;
  const inspectBufferedAndRepairGap = () => {
    const n = au.buffered.length;
    if (!n) return null;
    const bStart = au.buffered.start(0);
    const totalEnd = au.buffered.end(n - 1);
    if ((au.currentTime || 0) < bStart) { try { au.currentTime = bStart; } catch {} }
    let cur = au.currentTime || bStart;
    let curIdx = -1;
    for (let i = 0; i < n; i++) {
      if (cur >= au.buffered.start(i) - 0.06 && cur <= au.buffered.end(i) + 0.06) { curIdx = i; break; }
    }
    // If cur fell into a disjoint TimeRanges hole OR hit within 80 ms of the end of a range with a later range ready, jump across immediately!
    let jumped = false;
    if (curIdx === -1) {
      for (let i = 0; i < n; i++) {
        if (au.buffered.start(i) > cur) {
          const target = au.buffered.start(i) + 0.01;
          try { au.currentTime = target; cur = target; curIdx = i; jumped = true; } catch {}
          break;
        }
      }
    } else if (curIdx + 1 < n && (au.buffered.end(curIdx) - cur) <= 0.08) {
      const target = au.buffered.start(curIdx + 1) + 0.01;
      try { au.currentTime = target; cur = target; curIdx = curIdx + 1; jumped = true; } catch {}
    }
    if (jumped) {
      const nowJ = performance.now();
      if (nowJ - lastGapJumpAt > 120) {
        lastGapJumpAt = nowJ;
        stStats.blips++;
        logStreamEvent('gap_jump', { codec: cand.codec, to: +cur.toFixed(3), ranges: n });
      }
    }
    const activeEnd = curIdx >= 0 ? au.buffered.end(curIdx) : totalEnd;
    return { bStart, cur, activeEnd, totalEnd, lead: Math.max(0, activeEnd - cur), jumped };
  };
  const governLiveEdge = () => {
    const info = inspectBufferedAndRepairGap();
    if (!info) return;
    const { bStart, cur, totalEnd, lead } = info;
    stStats.leadMs = Math.round(lead * 1000);
    stStats.currentTime = +cur.toFixed(3);
    const elapsedS = Math.max(0.5, (Date.now() - stStats.startedAt) / 1000);
    stStats.bitrateKbps = Math.round((stStats.bytesRx * 8) / elapsedS / 1000);
    if (!playAttempted && lead >= 0.62) {
      playAttempted = true;
      au.play().then(() => { stStats.playing = true; logStreamEvent('lossless_playing', { codec: cand.codec, leadMs: stStats.leadMs }); }).catch(err => {
        logStreamEvent('lossless_play_err', { codec: cand.codec, msg: String(err?.message || err) });
      });
    } else if (au.paused && lead >= 0.65 && stStats.playing) {
      au.play().catch(() => {});
    }
    const tgtSec = Math.max(0.68, (stStats.targetMs || 680) / 1000);
    const highEdge = Math.max(1.85, tgtSec * 1.9);
    const totalLead = Math.max(0, totalEnd - cur);
    if (totalLead > 10.5) {
      au.currentTime = Math.max(cur, totalEnd - Math.max(0.85, tgtSec));
      au.playbackRate = 1.0;
      logStreamEvent('drift_recover', { codec: cand.codec, fromLeadMs: Math.round(totalLead * 1000) });
    } else {
      const curRate = au.playbackRate || 1.0;
      let nextRate = curRate;
      if (lead > 5.0) nextRate = 1.04;
      else if (lead > 3.0) nextRate = 1.02;
      else if (lead > highEdge) nextRate = 1.008;
      else if (lead < tgtSec + 0.18) nextRate = 1.0;
      if (Math.abs(nextRate - curRate) > 0.001) {
        au.playbackRate = nextRate;
        logStreamEvent('rate_adj', { codec: cand.codec, rate: nextRate, leadMs: stStats.leadMs, targetMs: stStats.targetMs });
      }
    }
    if (sb && !sb.updating && cur - bStart > 45 && Date.now() - lastPruneAt > 20000) {
      lastPruneAt = Date.now();
      try { sb.remove(0, cur - 20); } catch {}
    }
  };

  ms.addEventListener('sourceopen', () => {
    if (!streamOn || streamMS !== ms) return;
    try {
      sb = ms.addSourceBuffer(cand.mime);
      streamSB = sb;
      sb.addEventListener('updateend', () => { governLiveEdge(); flushQ(); });
      sb.addEventListener('error', () => { logStreamEvent('sb_error', { codec: cand.codec }); failover('sb_error'); });
      flushQ();
    } catch (e) {
      logStreamEvent('sb_init_err', { codec: cand.codec, msg: String(e?.message || e) });
      failover('sb_init_err');
    }
  }, { once: true });
  ms.addEventListener('startstreaming', () => {
    if (!streamOn || streamMS !== ms) return;
    logStreamEvent('mms_startstreaming', { codec: cand.codec });
    flushQ();
    if (au.paused && stStats.playing) au.play().catch(() => {});
  });
  ms.addEventListener('endstreaming', () => {
    if (!streamOn || streamMS !== ms) return;
    logStreamEvent('mms_endstreaming', { codec: cand.codec });
  });

  au.onwaiting = () => {
    if (stStats.playing) {
      stStats.stalls++; stStats.underruns++;
      stStats.targetMs = Math.min(1250, stStats.targetMs + 160);
      logStreamEvent('waiting', { codec: cand.codec, leadMs: stStats.leadMs, targetMs: stStats.targetMs, cur: +au.currentTime.toFixed(2) });
    }
  };
  au.onstalled = () => { if (stStats.playing) { stStats.stalls++; logStreamEvent('stalled', { codec: cand.codec, leadMs: stStats.leadMs }); } };
  au.onplaying = () => { stStats.playing = true; };
  au.onerror = () => { logStreamEvent('audio_el_err', { codec: cand.codec, code: au.error?.code || 0 }); failover('audio_el_err'); };

  // Synchronously bless audio element inside user gesture while prebuffer gate holds first media chunks cleanly
  au.src = msURL;
  au.play().catch(() => {});

  const wsURL = `${location.protocol === 'https:' ? 'wss' : 'ws'}://${location.host}${cand.path}?key=${encodeURIComponent(KEY)}&did=${encodeURIComponent(DEVICE_ID)}`;
  const losslessWS = new WebSocket(wsURL);
  losslessWS.binaryType = 'arraybuffer';
  streamLosslessWS = losslessWS;
  losslessWS.onopen = () => logStreamEvent('lossless_ws_open', { codec: cand.codec });
  losslessWS.onmessage = e => {
    if (!streamOn || streamLosslessWS !== losslessWS || !(e.data instanceof ArrayBuffer)) return;
    const nowP = performance.now();
    const fragGapMs = lastFragAt ? Math.round(nowP - lastFragAt) : 0;
    lastFragAt = nowP;
    if (fragGapMs > stStats.maxFragGapMs) stStats.maxFragGapMs = fragGapMs;
    stStats.fragsRx++;
    stStats.bytesRx += e.data.byteLength;
    if (!initSeg) {
      initSeg = e.data;
      logStreamEvent('lossless_init_seg', { codec: cand.codec, bytes: e.data.byteLength });
    } else {
      if (q.length > 48) q.splice(0, q.length - 16);
      q.push(e.data);
      recordHiResSample(stStats.leadMs, fragGapMs, 0, stStats.targetMs);
    }
    flushQ();
  };
  losslessWS.onclose = ev => {
    logStreamEvent('lossless_ws_close', { codec: cand.codec, code: ev.code, fragsRx: stStats.fragsRx });
    if (streamOn && streamLosslessWS === losslessWS && !failedOver) { stopStream(); loadAirPlay(); toast('Audio stream closed'); }
  };
  losslessWS.onerror = () => { logStreamEvent('lossless_ws_err', { codec: cand.codec }); try { losslessWS.close(); } catch {} };

  // 20 Hz (50 ms) Sub-Frame Glitch & AVPlayer Clock-Slip Detector (catches 1-frame freezes + live stalls!)
  let prevMonWall = 0, prevMonCur = 0, slipAccumMs = 0, lastFreezeReportAt = 0;
  let lastTargetBumpAt = 0, lastGlitchAt = performance.now(), lastDecayAt = performance.now();
  const bumpTargetMs = (delta, nowW) => {
    if (nowW - lastTargetBumpAt < 4000) return;
    lastTargetBumpAt = nowW;
    stStats.targetMs = Math.min(1250, stStats.targetMs + delta);
  };
  clearInterval(streamHiResTimer);
  streamHiResTimer = setInterval(() => {
    if (!streamOn || streamMS !== ms) return;
    const nowW = performance.now();
    const bInfo = inspectBufferedAndRepairGap();
    let leadMs = stStats.leadMs;
    if (bInfo) {
      leadMs = Math.round(bInfo.lead * 1000);
      stStats.leadMs = leadMs;
    }
    let blipMs = bInfo?.jumped ? 100 : 0;
    if (stStats.playing && !au.paused && prevMonWall > 0) {
      const wallDt = nowW - prevMonWall;
      const expectedAudDt = wallDt * (au.playbackRate || 1.0);
      const audDt = ((au.currentTime || 0) - prevMonCur) * 1000;
      const slip = expectedAudDt - audDt;
      if (audDt <= 1 && wallDt >= 35) {
        slipAccumMs += wallDt;
        // Emit live blip ticks during sustained freezes so Diagnostics & #diagchart show red spikes immediately!
        if (slipAccumMs >= 100 && (nowW - lastFreezeReportAt >= 250)) {
          lastFreezeReportAt = nowW;
          blipMs = Math.max(blipMs, Math.round(slipAccumMs));
          stStats.blips++;
          if (blipMs > stStats.maxSlipMs) stStats.maxSlipMs = blipMs;
          lastGlitchAt = nowW;
          bumpTargetMs(140, nowW);
          logStreamEvent('audio_freeze', { codec: cand.codec, slipMs: blipMs, leadMs, targetMs: stStats.targetMs });
        }
      } else {
        if ((slipAccumMs >= 45 && lastFreezeReportAt === 0) || slip >= 45) {
          blipMs = Math.max(blipMs, Math.round(Math.max(slipAccumMs, slip)));
          stStats.blips++;
          if (blipMs > stStats.maxSlipMs) stStats.maxSlipMs = blipMs;
          lastGlitchAt = nowW;
          bumpTargetMs(140, nowW);
          logStreamEvent('audio_blip', { codec: cand.codec, slipMs: blipMs, leadMs, targetMs: stStats.targetMs });
        }
        slipAccumMs = 0; lastFreezeReportAt = 0;
      }
      if (leadMs < 200 && stStats.targetMs < 1250) {
        lastGlitchAt = nowW;
        bumpTargetMs(120, nowW);
      } else if (stStats.targetMs > 680 && (nowW - lastGlitchAt) > 30000 && (nowW - lastDecayAt) > 10000 && leadMs > stStats.targetMs + 150) {
        lastDecayAt = nowW;
        stStats.targetMs = Math.max(680, stStats.targetMs - 40);
      }
    }
    prevMonWall = nowW;
    prevMonCur = au.currentTime || 0;
    recordHiResSample(leadMs, 0, blipMs, stStats.targetMs);
  }, 50);

  // Watchdog: if AVPlayer/MSE receives fragments but fails to advance currentTime within 3.5s, fail over cleanly
  clearTimeout(streamWatchTimer);
  streamWatchTimer = setTimeout(() => {
    if (!streamOn || streamMS !== ms || failedOver) return;
    if (stStats.fragsRx >= 10 && (au.currentTime || 0) < 0.05) {
      failover('stalled_decode');
    }
  }, 3500);

  clearInterval(streamLogTimer); streamLogTimer = setInterval(flushStreamLogs, 2500);
  clearInterval(streamStatsTimer); streamStatsTimer = setInterval(() => {
    if (!streamOn || streamMS !== ms) return;
    stStats.currentTime = +(au.currentTime || 0).toFixed(3);
    logStreamEvent('stats', { codec: cand.codec, fragsRx: stStats.fragsRx, leadMs: stStats.leadMs, targetMs: stStats.targetMs, blips: stStats.blips, stalls: stStats.stalls, kbps: stStats.bitrateKbps, cur: stStats.currentTime });
  }, 5000);

  updateAirPlayBtn(); renderPlayer(); renderAP(apList); updateMediaSession(S.tr);
  toast(`Streaming ${cand.label} Lossless (Mac muted)`);
  return true;
}

async function startPCMStream() {
  const AC = window.AudioContext || window.webkitAudioContext;
  const au = $('#liveaudio');
  if (!AC || !au) return false;
  const stStats = {
    mode: 'ws-pcm-lossless', codec: 'pcm', label: 'Lossless PCM',
    fragsRx: 0, bytesRx: 0, stalls: 0, underruns: 0, blips: 0, maxSlipMs: 0, maxFragGapMs: 0,
    leadMs: 280, targetMs: 280,
    currentTime: 0, bitrateKbps: 1536, startedAt: Date.now(), playing: false, lossless: true,
  };
  streamOn = true; window.__sonorisStreamStats = stStats;
  const ctx = new AC({ sampleRate: 48000 });
  streamCtx = ctx;
  const gain = ctx.createGain();
  streamGain = gain;
  const g = localMute ? 0 : Math.pow(Math.max(0, Math.min(100, localVol)) / 100, 1.5);
  gain.gain.value = g;
  if (typeof ctx.createMediaStreamDestination === 'function') {
    const dest = ctx.createMediaStreamDestination();
    streamDest = dest;
    gain.connect(dest);
    au.disableRemotePlayback = true; au.loop = false; au.muted = false;
    au.srcObject = dest.stream;
    au.play().catch(err => logStreamEvent('pcm_audio_play_err', { msg: String(err?.message || err) }));
  } else {
    gain.connect(ctx.destination);
  }
  ctx.resume().catch(() => {});

  // Prefer off-main-thread AudioWorklet ring buffer whenever available (HTTPS / localhost)
  let workletNode = null;
  if (ctx.audioWorklet && typeof AudioWorkletNode === 'function') {
    try {
      const blob = new Blob([STREAM_WORKLET_CODE], { type: 'application/javascript' });
      const url = URL.createObjectURL(blob);
      await ctx.audioWorklet.addModule(url);
      URL.revokeObjectURL(url);
      if (streamOn && streamCtx === ctx) {
        workletNode = new AudioWorkletNode(ctx, 'sonoris-jitter', { numberOfOutputs: 1, outputChannelCount: [2] });
        workletNode.connect(gain);
        streamWorkletNode = workletNode;
        stStats.mode = 'worklet-pcm-lossless';
        workletNode.port.onmessage = ev => {
          if (!ev.data) return;
          const prevU = stStats.underruns;
          if (ev.data.underruns != null) stStats.underruns = ev.data.underruns;
          if (ev.data.fillMs != null) stStats.leadMs = Math.round(ev.data.fillMs);
          if (ev.data.targetMs != null) stStats.targetMs = ev.data.targetMs;
          stStats.currentTime = +ctx.currentTime.toFixed(2);
          const blip = stStats.underruns > prevU ? 80 : 0;
          if (blip) stStats.blips++;
          recordHiResSample(stStats.leadMs, 0, blip, stStats.targetMs);
          if (!stStats.playing && stStats.leadMs > 0) { stStats.playing = true; logStreamEvent('pcm_worklet_playing', { leadMs: stStats.leadMs }); }
        };
      }
    } catch {}
  }
  if (!streamOn || streamCtx !== ctx) return false;
  logStreamEvent('pcm_start', { sr: ctx.sampleRate, worklet: !!workletNode, ios: IS_IOS(), pwa: IS_PWA() });

  let nextAt = 0, pcmBufL = new Float32Array(3840), pcmBufR = new Float32Array(3840), pcmFill = 0, pcmSR = 48000, targetLead = 0.36, needsFadeIn = false, lastPCMFragAt = 0;
  const flushPCM = () => {
    if (pcmFill < 1) return;
    const frames = pcmFill; pcmFill = 0;
    const buf = ctx.createBuffer(2, frames, pcmSR);
    const chL = buf.getChannelData(0), chR = buf.getChannelData(1);
    chL.set(pcmBufL.subarray(0, frames));
    chR.set(pcmBufR.subarray(0, frames));
    const now = ctx.currentTime;
    let blipMs = 0;
    if (nextAt < now + 0.025) {
      if (stStats.playing) {
        stStats.underruns++;
        stStats.blips++;
        blipMs = 80;
        if (blipMs > stStats.maxSlipMs) stStats.maxSlipMs = blipMs;
        targetLead = Math.min(0.60, targetLead + 0.06);
        needsFadeIn = true;
      }
      nextAt = now + targetLead;
    } else if (nextAt - now > 1.35) {
      nextAt = now + targetLead;
      needsFadeIn = true;
    }
    if (needsFadeIn) {
      needsFadeIn = false;
      const ramp = Math.min(96, frames);
      for (let i = 0; i < ramp; i++) { const g0 = i / ramp; chL[i] *= g0; chR[i] *= g0; }
    }
    const lead = nextAt - now;
    const rate = lead > targetLead + 0.09 ? 1.004 : (lead < targetLead - 0.07 ? 0.996 : 1.0);
    const src = ctx.createBufferSource();
    src.buffer = buf;
    src.playbackRate.value = rate;
    src.connect(gain);
    src.start(nextAt);
    nextAt += (frames / pcmSR) / rate;
    stStats.leadMs = Math.round(Math.max(0, (nextAt - now) * 1000));
    stStats.targetMs = Math.round(targetLead * 1000);
    stStats.currentTime = +now.toFixed(2);
    recordHiResSample(stStats.leadMs, 0, blipMs, stStats.targetMs);
    if (!stStats.playing) { stStats.playing = true; logStreamEvent('pcm_playing', { leadMs: stStats.leadMs }); }
  };

  const wsURL = `${location.protocol === 'https:' ? 'wss' : 'ws'}://${location.host}/ws-audio-pcm?key=${encodeURIComponent(KEY)}&did=${encodeURIComponent(DEVICE_ID)}`;
  const ws = new WebSocket(wsURL);
  ws.binaryType = 'arraybuffer';
  streamPCMWS = ws;
  ws.onopen = () => logStreamEvent('pcm_ws_open', { worklet: !!workletNode });
  ws.onmessage = e => {
    if (!streamOn || streamPCMWS !== ws || !(e.data instanceof ArrayBuffer) || e.data.byteLength < 12) return;
    if (ctx.state === 'suspended') ctx.resume().catch(() => {});
    const nowP = performance.now();
    const fragGap = lastPCMFragAt ? Math.round(nowP - lastPCMFragAt) : 0;
    lastPCMFragAt = nowP;
    if (fragGap > stStats.maxFragGapMs) stStats.maxFragGapMs = fragGap;
    stStats.fragsRx++; stStats.bytesRx += e.data.byteLength;
    if (!workletNode && fragGap >= 50) recordHiResSample(stStats.leadMs, fragGap, 0, stStats.targetMs);
    const dv = new DataView(e.data);
    pcmSR = dv.getUint32(4, true) || 48000;
    const samples = (e.data.byteLength - 8) >> 1;
    const frames = samples >> 1;
    if (frames < 1) return;
    const s16 = new Int16Array(e.data, 8, samples);
    const inv = 1 / 32768;
    if (workletNode) {
      const l = new Float32Array(frames), r = new Float32Array(frames);
      for (let i = 0; i < frames; i++) { l[i] = s16[i * 2] * inv; r[i] = s16[i * 2 + 1] * inv; }
      workletNode.port.postMessage({ l, r }, [l.buffer, r.buffer]);
    } else {
      for (let i = 0; i < frames; i++) {
        pcmBufL[pcmFill] = s16[i * 2] * inv;
        pcmBufR[pcmFill] = s16[i * 2 + 1] * inv;
        pcmFill++;
        if (pcmFill >= 3840) flushPCM();
      }
    }
  };
  ws.onclose = ev => {
    logStreamEvent('pcm_ws_close', { code: ev.code, fragsRx: stStats.fragsRx });
    if (streamOn && streamPCMWS === ws) { stopStream(); loadAirPlay(); toast('Audio stream closed'); }
  };
  ws.onerror = () => { logStreamEvent('pcm_ws_err'); try { ws.close(); } catch {} };

  clearInterval(streamLogTimer); streamLogTimer = setInterval(flushStreamLogs, 2500);
  clearInterval(streamStatsTimer); streamStatsTimer = setInterval(() => {
    if (!streamOn || streamPCMWS !== ws) return;
    logStreamEvent('stats', { mode: stStats.mode, fragsRx: stStats.fragsRx, leadMs: stStats.leadMs, underruns: stStats.underruns, cur: stStats.currentTime });
  }, 5000);

  updateAirPlayBtn(); renderPlayer(); renderAP(apList); updateMediaSession(S.tr);
  toast('Streaming Lossless PCM (Mac muted)');
  return true;
}

function startWAVStream() {
  const au = $('#liveaudio');
  if (!au) return false;
  streamOn = true;
  const stStats = { mode: 'wav-24bit-lossless', codec: 'wav', label: '24-bit WAV', fragsRx: 0, bytesRx: 0, stalls: 0, underruns: 0, blips: 0, maxSlipMs: 0, maxFragGapMs: 0, leadMs: 350, targetMs: 350, currentTime: 0, bitrateKbps: 2304, startedAt: Date.now(), playing: false, lossless: true };
  window.__sonorisStreamStats = stStats;
  au.disableRemotePlayback = true; au.loop = false; au.srcObject = null;
  au.src = qs(`/stream?did=${encodeURIComponent(DEVICE_ID)}`);
  applyLocalStreamVol();
  au.onplaying = () => { stStats.playing = true; };
  au.onwaiting = () => { if (stStats.playing) { stStats.stalls++; stStats.underruns++; stStats.blips++; } };
  au.play().catch(() => {});
  let prevCur = 0, prevW = 0;
  clearInterval(streamHiResTimer);
  streamHiResTimer = setInterval(() => {
    if (!streamOn || window.__sonorisStreamStats !== stStats) return;
    const nowW = performance.now(), cur = au.currentTime || 0;
    let leadMs = stStats.leadMs;
    if (au.buffered.length) {
      leadMs = Math.max(0, Math.round((au.buffered.end(au.buffered.length - 1) - cur) * 1000));
      stStats.leadMs = leadMs;
    }
    stStats.currentTime = +cur.toFixed(3);
    let blip = 0;
    if (stStats.playing && !au.paused && prevW > 0) {
      const slip = (nowW - prevW) - (cur - prevCur) * 1000;
      if (slip >= 80) { blip = Math.round(slip); stStats.blips++; if (blip > stStats.maxSlipMs) stStats.maxSlipMs = blip; }
    }
    prevW = nowW; prevCur = cur;
    recordHiResSample(leadMs, 0, blip, stStats.targetMs);
  }, 250);
  updateAirPlayBtn(); renderPlayer(); renderAP(apList); updateMediaSession(S.tr);
  toast('Streaming 24-bit Lossless WAV (Mac muted)');
  return true;
}

async function toggleStream() {
  if (streamOn) { stopStream(); loadAirPlay(); return toast('Switched back to Mac'); }
  if (!streamMeta.permissionOK) { api('/api/stream', { method: 'POST', body: JSON.stringify({ requestPermission: true }) }).catch(() => {}); return toast('Allow Screen Recording on your Mac first'); }
  if (!window.__sonorisForceWAVStream && !window.__sonorisForcePCMStream) {
    const cands = buildLosslessCandidates();
    if (cands.length && await startLosslessFMP4Stream(cands, 0)) return;
  }
  if (!window.__sonorisForceWAVStream && await startPCMStream()) return;
  if (startWAVStream()) return;
  toast('Audio streaming unsupported');
}
const apIcon = k => (k || '').toLowerCase().includes('bluetooth') ? '<svg viewBox="0 0 24 24" width="18" height="18"><path d="M6.5 6.5l11 11L12 22V2l5.5 4.5-11 11" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/></svg>' : (k || '').toLowerCase().includes('computer') || (k || '').toLowerCase().includes('speaker') ? '<svg viewBox="0 0 24 24" width="18" height="18"><rect x="3" y="4" width="18" height="12" rx="2" fill="none" stroke="currentColor" stroke-width="1.8"/><path d="M2 20h20" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"/></svg>' : svgIcon('i-ap', 18);
function renderAP(list) {
  apList = list || []; updateAirPlayBtn();
  const isMob = /iPhone|iPad|iPod|Android/i.test(navigator.userAgent);
  const selfIc = isMob
    ? '<svg viewBox="0 0 24 24" width="18" height="18"><rect x="6" y="2.5" width="12" height="19" rx="2.5" fill="none" stroke="currentColor" stroke-width="1.8"/><path d="M10 18.5h4" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"/></svg>'
    : '<svg viewBox="0 0 24 24" width="18" height="18"><circle cx="12" cy="12" r="9" fill="none" stroke="currentColor" stroke-width="1.8"/><path d="M3.6 9h16.8M3.6 15h16.8M12 3a13.5 13.5 0 0 1 0 18M12 3a13.5 13.5 0 0 0 0 18" fill="none" stroke="currentColor" stroke-width="1.5"/></svg>';
  const devTgt = eqState?.deviceTargets?.[DEVICE_ID] || 'airpods';
  const selfSub = streamOn
    ? `${window.__sonorisStreamStats?.label || '24-bit Lossless'} · ${{ airpods: 'AirPods hi-fi', speaker: 'Speaker', iphone: 'Phone speaker', reference: 'Flat' }[devTgt] || 'AirPods hi-fi'}`
    : (streamMeta.permissionOK ? 'Stream 24-bit lossless from your Mac' : 'Allow Screen Recording on Mac');
  const devTuneRow = (streamOn || IS_IOS())
    ? `<div class="ap-dev-tune"><span class="ap-dev-tune-lab">Auto-EQ profile</span><div class="ap-dev-tune-pills"><button type="button" class="nq-chip ${devTgt === 'airpods' ? 'on' : ''}" data-ap-dt="airpods">AirPods</button><button type="button" class="nq-chip ${devTgt === 'iphone' ? 'on' : ''}" data-ap-dt="iphone">Phone speaker</button><button type="button" class="nq-chip ${devTgt === 'reference' ? 'on' : ''}" data-ap-dt="reference">Flat</button></div></div>`
    : '';
  const html = `<button type="button" class="ap-row ${streamOn ? 'sel' : ''}" data-stream="phone"><span class="ap-ic">${selfIc}</span><span class="ap-meta"><span class="ap-name">${SELF_LABEL()}</span><span class="ap-sub">${esc(selfSub)}</span></span><span class="ap-chk">${IC.check}</span></button>${devTuneRow}`
    + apList.map(d => `<button type="button" class="ap-row ${!streamOn && d.selected ? 'sel' : ''}" data-ap="${esc(d.name)}"><span class="ap-ic">${apIcon(d.kind)}</span><span class="ap-meta"><span class="ap-name">${esc(d.name)}</span><span class="ap-sub">${esc(d.kind)}${d.available ? '' : ' · unavailable'}</span></span><span class="ap-chk">${IC.check}</span></button>`).join('');
  ['#airplaysettings', '#airplaymodalbody'].forEach(sel => { const el = $(sel); if (el) el.innerHTML = html; });
}
const onAPClick = (_, b) => {
  const closeIfModal = () => { if (apDlg.open) setTimeout(() => apDlg.close(), 180); };
  if (b.dataset.stream) { toggleStream(); closeIfModal(); return; }
  if (streamOn) stopStream();
  api('/api/airplay', { method: 'POST', body: JSON.stringify({ name: b.dataset.ap, selected: true, exclusive: true }) }).then(u => { renderAP(u); toast(`Output: ${b.dataset.ap}`); closeIfModal(); }).catch(() => toast('Could not switch output'));
};
const onAPDevTune = (e, b) => {
  e.stopPropagation();
  const dt = b.dataset.apDt;
  if (eqState) eqState.deviceTargets = { ...(eqState.deviceTargets || {}), [DEVICE_ID]: dt };
  eqSend({ deviceId: DEVICE_ID, deviceTarget: dt });
  renderAP(apList);
  if (!$('#view-eq').hidden) renderEQ();
  toast(`Auto-EQ profile: ${b.textContent}`);
};
on($('#airplaysettings'), 'click', '.ap-row', onAPClick); on($('#airplaymodalbody'), 'click', '.ap-row', onAPClick);
on($('#airplaysettings'), 'click', 'button[data-ap-dt]', onAPDevTune); on($('#airplaymodalbody'), 'click', 'button[data-ap-dt]', onAPDevTune);
let lastAirPlayAt = 0, lastDevicesAt = 0;
async function loadAirPlay() {
  try { const [l, sm] = await Promise.all([api('/api/airplay'), api('/api/stream').catch(() => null)]); lastAirPlayAt = Date.now(); if (sm) streamMeta = sm; renderAP(l); } catch {}
}
$('#airplaydone').onclick = () => apDlg.close();
$('#npairplay').onclick = () => { loadAirPlay(); apDlg.showModal(); };

/* ============ Shortcuts & Boot ============ */
document.addEventListener('keydown', e => {
  if (!$('#auth').hidden || homeDlg.open || renDlg.open || apDlg.open) return;
  if (e.key === 'Escape' && activeTab === 'library' && !$('#searchpanel').hidden) { e.preventDefault(); $('#searchcancel').click(); return; }
  if (e.target.closest('input,textarea,select,[contenteditable]')) return e.key === 'Escape' && e.target.blur();
  if (e.metaKey || e.ctrlKey || e.altKey) return;
  if (e.code === 'Space') { e.preventDefault(); togglePlay(); }
  else if (e.key === 'ArrowRight') { e.preventDefault(); e.shiftKey && S.tr ? control('seek', Math.min(S.tr.d, S.s.pos + 10)) : skipTrack(1); }
  else if (e.key === 'ArrowLeft') { e.preventDefault(); e.shiftKey ? control('seek', Math.max(0, S.s.pos - 10)) : skipTrack(-1); }
  else if (e.key === 'ArrowUp' || e.key === 'ArrowDown') {
    e.preventDefault();
    const cur = streamOn ? localVol : (S.s.vol || 0);
    const v = Math.max(0, Math.min(100, cur + (e.key === 'ArrowUp' ? 5 : -5)));
    volLock = Date.now() + 900;
    const sl = $('#npvol'); if (sl) { sl.value = v; setFill(sl); volGL?.sync(); }
    if (streamOn) { localVol = v; localMute = v === 0; applyLocalStreamVol(); renderPlayer(); }
    else { S.s.vol = v; S.s.mute = v === 0; renderPlayer(); control('volume', v); }
  }
  else if (e.key === '/') { e.preventDefault(); nav.cat = nav.detail = nav.prev = null; activeTab = 'library'; $$('#tabbar button').forEach(b => b.classList.toggle('on', b.dataset.tab === 'library')); positionTabLens(1, true); showView($('#view-library')); syncMiniBar(); syncSidebar(); setSearchMode(true); runSearch(); setTimeout(() => $('#searchinput').focus(), 40); }
  else if (e.key === 'l' || e.key === 'L') { e.preventDefault(); if (activeTab !== 'now') switchTab('now'); setLyricsOpen(!lyricsOpen); }
  else if (e.key === 'Escape') { if (!$('#djacademy')?.hidden) closeDJAcademy(); else if (djOpen) setDJOpen(false, false); else if (lyricsOpen) setLyricsOpen(false); else if (!$('#sheet').hidden) closeSheet(); else if ($('#nowshell').classList.contains('focus')) setFocusMode(false); }
});

let bootSaveT = 0;
function saveBootSnapshot() {
  clearTimeout(bootSaveT);
  bootSaveT = setTimeout(() => {
    try {
      const snap = { s: S.s, tr: S.tr, q: S.q ? { label: S.q.label, ids: (S.q.ids || []).slice(0, 60), index: S.q.index, active: S.q.active, cat: S.q.cat || {} } : null, ap: apList, eq: eqState ? { enabled: eqState.enabled, autoEQ: eqState.autoEQ, preset: eqState.preset, profileName: eqState.profileName, preamp: eqState.preamp, bands: eqState.bands, outputTarget: eqState.outputTarget, resolvedTarget: eqState.resolvedTarget, autoReason: eqState.autoReason } : null };
      localStorage.setItem('sonoris_boot_v1', JSON.stringify(snap));
    } catch {}
  }, 150);
}
function hydrateBootSnapshot() {
  try {
    const snap = JSON.parse(localStorage.getItem('sonoris_boot_v1') || 'null');
    if (snap) {
      if (snap.s) S.s = { ...S.s, ...snap.s };
      if (snap.tr) { S.tr = snap.tr; lastTrackKey = tkeyOf(S.tr) || ''; }
      if (snap.q) S.q = snap.q;
      if (Array.isArray(snap.ap)) renderAP(snap.ap);
      if (snap.eq) eqState = { ...snap.eq, profiles: loadCachedEQProfiles('v42p') || [] };
      if (S.tr) { onTrackChange(); renderPlayer(); renderQueue(true); }
    }
  } catch {}
  // Defer heavy library index & hidden Library DOM build off critical first-paint / WS-connect path
  setTimeout(() => { hydrateCachedLibrary(); if (S.q) renderQueue(true); }, 60);
}

function boot() {
  $('#auth').hidden = true; $('#app').hidden = false; activeViewEl = $('#view-now'); applyAppearance(); syncMiniBar();
  // Open WebSocket FIRST so handshake runs in parallel with local snapshot hydration
  connect();
  hydrateBootSnapshot();
  requestAnimationFrame(() => { positionTabLens(TABS.indexOf(activeTab), false); LiquidGL.resizeAll(); checkAutoLandscapeDJ(); });
  if ('serviceWorker' in navigator && (location.protocol === 'https:' || location.hostname === 'localhost' || location.hostname === '127.0.0.1')) {
    navigator.serviceWorker.register('/sw.js').catch(() => {});
  }
}

if (IS_PWA()) document.documentElement.classList.add('is-pwa');
buildChrome(); applyAppearance();
seekGL = mountSlider($('#npseek-shell'), $('#npseek'));
lyrSeekGL = mountSlider($('#lyrseek-shell'), $('#lyrseek'));
volGL = mountSlider($('#npvol-shell'), $('#npvol'), { neutral: true });
preampGL = mountSlider($('#eqpreamp-shell'), $('#eqpreamp'), { bipolar: true });
crossfadeGL = mountSlider($('#crossfade-shell'), $('#crossfadesec'), { ticks: 11 });
mountOrb($('#nppp'));
mountOrb($('#lyrpp'));
mountSwitch($('#eqon').closest('.ui-switch'));
mountSwitch($('#autoeqon').closest('.ui-switch'));
mountSeg($('#authmode'), b => setAuthMode(b.dataset.mode));
mountSeg($('#themeseg'), b => { themePref = b.dataset.theme; localStorage.setItem('sonoris_theme', themePref); applyAppearance(); });
mountSeg($('#automixseg'), b => setAutoMix({ mode: b.dataset.am }));
/* ============ Pro 3-Zone Hardware Landscape DJ Station & Interactive DJ Academy ============ */
let djLatch = false, djVinylModeA = true, djWavePalette = 'rgb', djMixTab = 'eq', djPadModeB = 'cue', djSmpEdit = false;
let djPadUploadTarget = -1, djTapTimes = [], djCueBHeld = false;
let djAngleA = 0, djAngleB = 0, djSlipAngleB = 0, djAnimRAF = 0, djLastFrameAt = 0;
let djStepBtns = null, djLastXYSig = '', djActiveDrag = new Set();
let djSendTimer = 0, djSendQueue = {}, djLastSendAt = 0;
let djWaveABuf = new Uint8Array(600 * 3), djWaveAHead = 0, djWaveAFill = 0;
let djDeckBScroll = null, djDeckBOverview = null, djDeckBSig = '', djDeckBCps = 50;
let djPhaseA = 0, djAutoBpmA = 124, djEchoTailRMS = 0;
let djCoachOpen = false, djCoachIdx = 0, djBlindMode = false, djCoachPassed = new Set();

const DJ_PAD_DEFAULTS = ['Kick', 'Snare', 'Hat', 'Open', 'Clap', 'Bass', 'Riser', 'FX'];
const DJ_SEQ_LANES = ['Kick', 'Snare', 'Hat', 'Clap'];
const DJ_HC_COLORS = ['#ef4444', '#f97316', '#eab308', '#22c55e', '#06b6d4', '#3b82f6', '#a855f7', '#ec4899'];
const DJ_FX_DIVS = [
  { v: 0.125, l: '1/8' }, { v: 0.25, l: '1/4' }, { v: 0.5, l: '1/2' },
  { v: 0.75, l: '3/4' }, { v: 1, l: '1B' }, { v: 2, l: '2B' }, { v: 4, l: '4B' },
];
const DJ_XF_CURVES = ['smooth', 'cut', 'thru'];
const DJ_PITCH_RANGES = [0.08, 0.16, 0.50];

const DJ_DRILLS = [
  {
    col: 'djcol-mix', mtab: 'eq', title: 'The Club Bass-Swap',
    msg: 'Tap FRZ 4B, cut Deck B LOW down, slide Crossfader center, then swap Deck A LOW down & Deck B LOW to 12:00.',
    check: st => !!(st?.deckB?.loaded && Math.abs(st.crossfader ?? -1) < 0.45 && (st.eqLoA < 0.25 || st.killLoA) && (st.eqLoB >= 0.42 && !st.killLoB)),
  },
  {
    col: 'djcol-mix', mtab: 'fx', title: 'Post-Fader Echo Out',
    msg: 'Tap ECHO A (or turn BEAT FX ON in 3/4 Echo) and pull Fader A down — listen to the tail ring cleanly.',
    check: st => !!((st?.fxOn || st?.washOut) && (st.faderA ?? 1) < 0.35),
  },
  {
    col: 'djcol-a', title: 'Phrase-Locked Slip Roll',
    msg: 'Hold 1/4 or 1/8 on Deck A to trigger a clickless beat roll, then release seamlessly back onto the beat.',
    check: st => !!((st?.roll || 0) > 0),
  },
  {
    col: 'djcol-b', pmode: 'cue', title: 'Pioneer CDJ CUE & Hot Cues',
    msg: 'Load or FRZ 4B on Deck B, tap Pad 1 to drop a Hot Cue, then tap CUE (or hold CUE + PLAY to latch).',
    check: st => !!(st?.deckB?.loaded && (st.deckB.hotCues?.some(v => v >= 0) || st.deckB.playing)),
  },
  {
    col: 'djcol-mix', mtab: 'stem', title: 'Live Vocal Stem Mashup',
    msg: 'Drag Deck A BAS/DRM stems down (or tap VOC FX on Deck A) to isolate the vocal over Deck B.',
    check: st => !!(st?.vocEchoA || (st?.stemBassA ?? 1) < 0.4 || (st?.stemDrumsA ?? 1) < 0.4),
  },
];

// Leading + Trailing Flush DJ Command Dispatcher (never drops final pointerup value!)
function djSend(obj, immediate = false) {
  Object.assign(djSendQueue, obj);
  const flush = () => {
    clearTimeout(djSendTimer); djSendTimer = 0;
    const payload = djSendQueue;
    djSendQueue = {};
    if (!Object.keys(payload).length) return;
    djLastSendAt = performance.now();
    if (!wsCmd('dj', payload)) {
      api('/api/dj', { method: 'POST', body: JSON.stringify(payload) }).catch(() => {});
    }
  };
  if (immediate) { flush(); return; }
  const elapsed = performance.now() - djLastSendAt;
  if (elapsed >= 16) { flush(); }
  else if (!djSendTimer) { djSendTimer = setTimeout(flush, 16 - elapsed); }
}

function decodeB64Bytes(b64) {
  if (!b64) return null;
  try {
    const bin = atob(b64), out = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
    return out;
  } catch { return null; }
}

function onDJStatePush(st) {
  if (!st) return;
  djState = st;
  const db = st.deckB;
  const sig = db?.loaded ? `${db.name}|${db.durationSec}|${db.rgbScroll?.length || 0}` : '';
  if (sig !== djDeckBSig) {
    djDeckBSig = sig;
    djDeckBScroll = db?.rgbScroll ? decodeB64Bytes(db.rgbScroll) : null;
    djDeckBOverview = db?.rgbOverview ? decodeB64Bytes(db.rgbOverview) : null;
    djDeckBCps = db?.scrollColsPerSec || 50;
  }
  if (djOpen) { renderDJ(); evaluateDJCoach(); }
}

let djWaveSizes = { A: [600, 30], B: [600, 30], Bov: [600, 10] }, djWaveRO = null;
let djExtPosB = 0, djExtSlipPosB = 0, djLastMeterAt = 0;
function ensureDJWaveRO() {
  if (djWaveRO || !window.ResizeObserver) return;
  const map = [['A', $('#djwaveA')], ['B', $('#djwaveB')], ['Bov', $('#djwaveBov')]];
  djWaveRO = new ResizeObserver(() => {
    for (const [k, cv] of map) {
      if (!cv) continue;
      const w = cv.clientWidth || cv.offsetWidth, h = cv.clientHeight || cv.offsetHeight;
      if (w > 20 && h > 4) djWaveSizes[k] = [w, h];
    }
  });
  for (const [k, cv] of map) {
    if (!cv) continue;
    djWaveRO.observe(cv);
    const w = cv.clientWidth || cv.offsetWidth, h = cv.clientHeight || cv.offsetHeight;
    if (w > 20 && h > 4) djWaveSizes[k] = [w, h];
  }
}

function onDJMeterFrame(m) {
  if (!djOpen || !m) return;
  djPhaseA = m.ph || 0;
  djAutoBpmA = m.ab || djAutoBpmA;
  djEchoTailRMS = m.et || 0;
  djLastMeterAt = performance.now();
  // Pure compositor transforms (ZERO width/left layout recalculation at 30 Hz!)
  const setSX = (id, v) => { const el = $(id); if (el) el.style.transform = `scaleX(${Math.max(0, Math.min(1, v || 0)).toFixed(3)})`; };
  const setPk = (id, v) => { const el = $(id); if (el) el.style.transform = `translate3d(${(Math.max(0, Math.min(1, v || 0)) * 52).toFixed(1)}px, 0, 0)`; };
  setSX('#djvul', m.mL); setSX('#djvur', m.mR);
  setPk('#djvupkl', m.pL); setPk('#djvupkr', m.pR);
  setSX('#djvuA', Math.max(m.aL || 0, m.aR || 0));
  setSX('#djvuB', Math.max(m.bL || 0, m.bR || 0));
  $('#djclipled')?.classList.toggle('on', !!m.cl);
  if (djState?.deckB?.loaded) {
    djState.deckB.pos = m.bp ?? djState.deckB.pos;
    djState.deckB.slipPos = m.bs ?? djState.deckB.slipPos;
    djState.deckB.playing = !!m.bpl;
    djExtPosB = djState.deckB.pos || 0;
    djExtSlipPosB = djState.deckB.slipPos || 0;
  }
  if (djState) {
    djState.seqStep = m.sq ?? djState.seqStep;
    djState.autoBpmA = m.ab ?? djState.autoBpmA;
    if (djState.autoBpmLock && m.ab && $('#djbpmval')) $('#djbpmval').textContent = Number(m.ab).toFixed(1);
  }
  // Beat phase indicator: pure translate3d (zero layout)
  const pb = $('#djphasebar');
  if (pb) {
    let diff = 0;
    if (djState?.deckB?.loaded && djState.deckB.durationSec > 0 && (djState.deckB.bpm || 0) > 40) {
      const secB = (djState.deckB.pos || 0) * djState.deckB.durationSec;
      const bPeriod = 60 / djState.deckB.bpm;
      const phB = (((secB - (djState.deckB.beatOffset || 0)) / bPeriod) % 1 + 1) % 1;
      diff = phB - djPhaseA;
      if (diff > 0.5) diff -= 1;
      if (diff < -0.5) diff += 1;
    } else {
      diff = (djPhaseA - 0.5) * 0.25;
    }
    const px = Math.max(2, Math.min(44, 23 + diff * 40));
    pb.style.transform = `translate3d(${px.toFixed(1)}px, 0, 0)`;
    pb.style.background = Math.abs(diff) < 0.08 ? '#22c55e' : (Math.abs(diff) < 0.22 ? '#f59e0b' : '#ef4444');
  }
  // Update sequencer active column without full DOM thrash
  if (djState?.seqPlaying && djStepBtns && !$('#djseqdrawer')?.hidden) {
    const curS = m.sq ?? 0;
    for (let i = 0; i < djStepBtns.length; i++) djStepBtns[i].classList.toggle('now', (+djStepBtns[i].dataset.step) === curS);
  }
  // Push incoming 50 Hz RGB columns into Deck A scrolling ring buffer
  if (m.rgb) {
    const bytes = decodeB64Bytes(m.rgb);
    if (bytes && bytes.length >= 3) {
      const cols = Math.floor(bytes.length / 3);
      for (let i = 0; i < cols; i++) {
        const dst = djWaveAHead * 3;
        djWaveABuf[dst] = bytes[i * 3];
        djWaveABuf[dst + 1] = bytes[i * 3 + 1];
        djWaveABuf[dst + 2] = bytes[i * 3 + 2];
        djWaveAHead = (djWaveAHead + 1) % 600;
        if (djWaveAFill < 600) djWaveAFill++;
      }
    }
  }
  updateDJRemainAlarms();
}

function rgbColorForBand(lo, mid, hi) {
  if (djWavePalette === '3b') {
    // CDJ-3000 3Band: Dark Blue (Low) + Amber (Mid) + White (High)
    const r = Math.min(255, Math.round(lo * 0.14 + mid * 0.96 + hi * 0.95));
    const g = Math.min(255, Math.round(lo * 0.34 + mid * 0.62 + hi * 0.95));
    const b = Math.min(255, Math.round(lo * 1.00 + mid * 0.12 + hi * 1.00));
    return `rgb(${r},${g},${b})`;
  }
  // Classic RGB: Red (Bass) + Green (Mid) + Blue (High)
  const r = Math.min(255, Math.round(lo * 1.15 + mid * 0.18));
  const g = Math.min(255, Math.round(mid * 1.05 + hi * 0.32));
  const b = Math.min(255, Math.round(hi * 1.18 + lo * 0.10));
  return `rgb(${r},${g},${b})`;
}

function updateDJRemainAlarms() {
  const remA = $('#djremA');
  if (remA && S.tr?.d > 0) {
    const left = Math.max(0, S.tr.d - currentPosMs() / 1000);
    remA.textContent = `-${fmtT(left)}`;
    remA.classList.toggle('warn', left <= 30 && left > 15);
    remA.classList.toggle('crit', left <= 15 && S.s.state === 'playing');
  } else if (remA) {
    remA.textContent = '-0:00'; remA.classList.remove('warn', 'crit');
  }
  const remB = $('#djremB'), db = djState?.deckB;
  if (remB && db?.loaded && db.durationSec > 0) {
    const left = Math.max(0, db.durationSec * (1 - (db.pos || 0)));
    remB.textContent = `-${fmtT(left)}`;
    remB.classList.toggle('warn', !db.loop && left <= 30 && left > 15);
    remB.classList.toggle('crit', !db.loop && left <= 15 && db.playing);
  } else if (remB) {
    remB.textContent = ''; remB.classList.remove('warn', 'crit');
  }
}

function drawDJWaveforms() {
  ensureDJWaveRO();
  const dpr = Math.min(2, window.devicePixelRatio || 1);
  // 1. Deck A Live Scrolling 3-Band Waveform (zero getBoundingClientRect per frame!)
  const cvA = $('#djwaveA');
  if (cvA) {
    const W = Math.max(200, djWaveSizes.A[0]), H = Math.max(24, djWaveSizes.A[1]);
    if (cvA.width !== Math.round(W * dpr) || cvA.height !== Math.round(H * dpr)) { cvA.width = Math.round(W * dpr); cvA.height = Math.round(H * dpr); }
    const c = cvA.getContext('2d'); c.setTransform(dpr, 0, 0, dpr, 0, 0);
    c.clearRect(0, 0, W, H);
    const playX = Math.round(W * 0.5);
    const colW = 2.5, maxCols = Math.ceil(playX / colW);
    const avail = Math.min(djWaveAFill, maxCols);
    // Subtle beatgrid ticks on Deck A
    const beatPx = (60 / Math.max(60, djState?.bpm || 124)) * 50 * colW;
    c.strokeStyle = 'rgba(255,255,255,0.10)'; c.lineWidth = 1;
    const offPx = djPhaseA * beatPx;
    for (let x = playX - offPx; x >= 0; x -= beatPx) { c.beginPath(); c.moveTo(x, 0); c.lineTo(x, H); c.stroke(); }
    for (let x = playX + (beatPx - offPx); x <= W; x += beatPx) { c.beginPath(); c.moveTo(x, 0); c.lineTo(x, H); c.stroke(); }
    for (let k = 0; k < avail; k++) {
      const ringIdx = (djWaveAHead - 1 - k + 600) % 600;
      const lo = djWaveABuf[ringIdx * 3], mid = djWaveABuf[ringIdx * 3 + 1], hi = djWaveABuf[ringIdx * 3 + 2];
      const mag = Math.max(lo, mid, hi) / 255;
      if (mag < 0.015) continue;
      const bh = Math.max(2, mag * (H - 4));
      const x = playX - (k + 1) * colW;
      c.fillStyle = rgbColorForBand(lo, mid, hi);
      c.fillRect(x, (H - bh) * 0.5, Math.max(1.5, colW - 0.6), bh);
    }
    if (!avail) {
      c.strokeStyle = 'rgba(56,189,248,0.22)'; c.lineWidth = 1;
      c.beginPath(); c.moveTo(0, H * 0.5); c.lineTo(W, H * 0.5); c.stroke();
    }
    c.fillStyle = '#38bdf8'; c.fillRect(playX - 1, 0, 2, H);
  }

  // 2. Deck B Zoomed Scrolling Beatgrid Waveform + Hot Cues + Loop Bracket + Distinct Dashed Yellow Slip Ghost
  const cvB = $('#djwaveB'), db = djState?.deckB;
  const smoothPosB = db?.loaded ? (db.playing && !djActiveDrag.has('jogB') ? djExtPosB : (db.pos || 0)) : 0;
  const smoothSlipB = db?.loaded ? (db.playing && db.slip ? djExtSlipPosB : (db.slipPos || 0)) : 0;
  if (cvB) {
    const W = Math.max(200, djWaveSizes.B[0]), H = Math.max(24, djWaveSizes.B[1]);
    if (cvB.width !== Math.round(W * dpr) || cvB.height !== Math.round(H * dpr)) { cvB.width = Math.round(W * dpr); cvB.height = Math.round(H * dpr); }
    const c = cvB.getContext('2d'); c.setTransform(dpr, 0, 0, dpr, 0, 0);
    c.clearRect(0, 0, W, H);
    const playX = Math.round(W * 0.5);
    if (db?.loaded && djDeckBScroll && djDeckBScroll.length >= 3 && db.durationSec > 0) {
      const totalCols = Math.floor(djDeckBScroll.length / 3);
      const curCol = smoothPosB * totalCols;
      const colW = 2.5, halfCols = Math.ceil(playX / colW);
      // Loop highlight
      if (db.loop && db.loopEnd > db.loopStart) {
        const lx1 = playX + (db.loopStart * totalCols - curCol) * colW;
        const lx2 = playX + (db.loopEnd * totalCols - curCol) * colW;
        c.fillStyle = 'rgba(251,146,60,0.18)';
        c.fillRect(Math.max(0, lx1), 0, Math.min(W, lx2) - Math.max(0, lx1), H);
      }
      // Beatgrid lines
      const bPeriodSec = 60 / Math.max(60, db.bpm || 124);
      const bCols = bPeriodSec * djDeckBCps;
      const offCol = (db.beatOffset || 0) * djDeckBCps;
      const firstBeat = Math.floor((curCol - halfCols - offCol) / bCols);
      const lastBeat = Math.ceil((curCol + halfCols - offCol) / bCols);
      for (let bi = firstBeat; bi <= lastBeat; bi++) {
        const bx = playX + (offCol + bi * bCols - curCol) * colW;
        if (bx < 0 || bx > W) continue;
        const isDownbeat = ((bi % 4) + 4) % 4 === 0;
        c.strokeStyle = isDownbeat ? 'rgba(251,146,60,0.55)' : 'rgba(255,255,255,0.11)';
        c.lineWidth = isDownbeat ? 1.5 : 1;
        c.beginPath(); c.moveTo(bx, 0); c.lineTo(bx, H); c.stroke();
      }
      // 3-band RGB waveform bars
      const startI = Math.max(0, Math.floor(curCol - halfCols));
      const endI = Math.min(totalCols - 1, Math.ceil(curCol + halfCols));
      for (let i = startI; i <= endI; i++) {
        const lo = djDeckBScroll[i * 3], mid = djDeckBScroll[i * 3 + 1], hi = djDeckBScroll[i * 3 + 2];
        const mag = Math.max(lo, mid, hi) / 255;
        if (mag < 0.015) continue;
        const bh = Math.max(2, mag * (H - 4));
        const x = playX + (i - curCol) * colW;
        c.fillStyle = rgbColorForBand(lo, mid, hi);
        c.fillRect(x, (H - bh) * 0.5, Math.max(1.5, colW - 0.6), bh);
      }
      // Hot Cue vertical colored flags
      if (Array.isArray(db.hotCues)) {
        db.hotCues.forEach((hc, idx) => {
          if (hc == null || hc < 0) return;
          const hx = playX + (hc * totalCols - curCol) * colW;
          if (hx < 0 || hx > W) return;
          c.fillStyle = DJ_HC_COLORS[idx % 8];
          c.fillRect(hx - 1, 0, 2, H);
          c.fillRect(hx - 1, 0, 7, 7);
        });
      }
      // Distinct dashed yellow Slip ghost playhead
      if (db.slip) {
        const sx = playX + (smoothSlipB * totalCols - curCol) * colW;
        if (sx >= 0 && sx <= W) {
          c.save(); c.strokeStyle = '#facc15'; c.lineWidth = 2; c.setLineDash([4, 3]);
          c.beginPath(); c.moveTo(sx, 0); c.lineTo(sx, H); c.stroke();
          c.restore();
        }
      }
    } else {
      c.strokeStyle = 'rgba(251,146,60,0.18)'; c.lineWidth = 1;
      c.beginPath(); c.moveTo(0, H * 0.5); c.lineTo(W, H * 0.5); c.stroke();
      c.fillStyle = 'rgba(244,245,248,0.44)';
      c.font = '600 10px -apple-system, BlinkMacSystemFont, sans-serif';
      c.textAlign = 'center'; c.textBaseline = 'middle';
      c.fillText('Tap LOAD or FRZ 4B to load Deck B', W * 0.5, H * 0.5);
    }
    if (db?.loaded) { c.fillStyle = '#fb923c'; c.fillRect(playX - 1, 0, 2, H); }
  }

  // 3. Deck B Full-Track Overview Strip (#djwaveBov)
  const cvOv = $('#djwaveBov');
  if (cvOv) {
    const W = Math.max(200, djWaveSizes.Bov[0]), H = Math.max(8, djWaveSizes.Bov[1]);
    if (cvOv.width !== Math.round(W * dpr) || cvOv.height !== Math.round(H * dpr)) { cvOv.width = Math.round(W * dpr); cvOv.height = Math.round(H * dpr); }
    const c = cvOv.getContext('2d'); c.setTransform(dpr, 0, 0, dpr, 0, 0);
    c.clearRect(0, 0, W, H);
    if (db?.loaded && djDeckBOverview && djDeckBOverview.length >= 3) {
      const n = Math.floor(djDeckBOverview.length / 3), step = W / n;
      for (let i = 0; i < n; i++) {
        const lo = djDeckBOverview[i * 3], mid = djDeckBOverview[i * 3 + 1], hi = djDeckBOverview[i * 3 + 2];
        const mag = Math.max(lo, mid, hi) / 255;
        const bh = Math.max(1.5, mag * (H - 1));
        c.fillStyle = rgbColorForBand(lo, mid, hi);
        c.fillRect(i * step, H - bh, Math.max(1, step - 0.3), bh);
      }
      if (db.loop && db.loopEnd > db.loopStart) {
        c.fillStyle = 'rgba(251,146,60,0.34)';
        c.fillRect(db.loopStart * W, 0, (db.loopEnd - db.loopStart) * W, H);
      }
      if (Array.isArray(db.hotCues)) {
        db.hotCues.forEach((hc, idx) => {
          if (hc == null || hc < 0) return;
          c.fillStyle = DJ_HC_COLORS[idx % 8];
          c.fillRect(hc * W - 1, 0, 2, H);
        });
      }
      const px = Math.max(0, Math.min(W - 2, smoothPosB * W));
      c.fillStyle = '#ffffff'; c.fillRect(px, 0, 2, H);
    }
  }
}

function tickDJLoop(now) {
  djAnimRAF = 0;
  if (!djOpen) return;
  if (!djManual && !isMobileLandscape()) { setDJOpen(false, true); return; }
  const dt = djLastFrameAt ? Math.min(0.06, (now - djLastFrameAt) / 1000) : 0.016;
  djLastFrameAt = now;
  // Smooth 33.3 RPM hardware jog platter needles (200 deg/sec) + 60 Hz Deck B extrapolation!
  if (!djActiveDrag.has('jogA') && S.s.state === 'playing' && !djState?.brake) {
    djAngleA = (djAngleA + (djState?.reverse ? -200 : 200) * dt) % 360;
    const na = $('#djneedleA'); if (na) na.style.transform = `rotate(${djAngleA.toFixed(1)}deg)`;
  }
  const db = djState?.deckB;
  if (db?.loaded && db.playing) {
    const rate = (db.rate || 1) * (db.reverse ? -1 : 1);
    if (!djActiveDrag.has('jogB')) {
      djAngleB = (djAngleB + 200 * rate * dt) % 360;
      const nb = $('#djneedleB'); if (nb) nb.style.transform = `rotate(${djAngleB.toFixed(1)}deg)`;
      if (db.durationSec > 0) {
        djExtPosB += (dt * rate) / db.durationSec;
        if (db.loop && db.loopEnd > db.loopStart) {
          if (djExtPosB >= db.loopEnd) djExtPosB = db.loopStart + (djExtPosB - db.loopEnd);
          else if (djExtPosB < db.loopStart) djExtPosB = db.loopEnd - (db.loopStart - djExtPosB);
        } else {
          djExtPosB = ((djExtPosB % 1) + 1) % 1;
        }
      }
    }
    // Slip ghost needle ALWAYS keeps spinning independently even while scratching Deck B!
    if (db.slip) {
      djSlipAngleB = (djSlipAngleB + 200 * (db.rate || 1) * dt) % 360;
      const sb = $('#djslipneedleB'); if (sb) { sb.hidden = false; sb.style.transform = `rotate(${djSlipAngleB.toFixed(1)}deg)`; }
      if (db.durationSec > 0) djExtSlipPosB = (((djExtSlipPosB + (dt * (db.rate || 1)) / db.durationSec) % 1) + 1) % 1;
    }
  }
  drawDJWaveforms();
  djAnimRAF = requestAnimationFrame(tickDJLoop);
}

function syncDJTrackHeader() {
  const t = S.tr;
  const trEl = $('#djtrack'); if (trEl) trEl.textContent = t ? `${t.n} — ${t.a}` : 'No track playing';
  const art = $('#djart');
  if (art) {
    if (t) { art.src = artURL(t.pl, t.id, 300); art.hidden = false; }
    else { art.removeAttribute('src'); art.hidden = true; }
  }
  const pp = $('#djppicon'); if (pp) pp.innerHTML = `<use href="#${S.s.state === 'playing' ? 'i-pause' : 'i-play'}"/>`;
  $('#djpp')?.classList.toggle('on', S.s.state === 'playing');
  updateDJRemainAlarms();
}

function drawDJXY(fx = 0, fy = 0, active = false, force = false) {
  const cv = $('#djxy'); if (!cv) return;
  const sig = `${fx.toFixed(3)}|${fy.toFixed(3)}|${active ? 1 : 0}|${accentPref}`;
  if (!force && sig === djLastXYSig) return;
  djLastXYSig = sig;
  const r = cv.getBoundingClientRect();
  const dpr = Math.min(2, window.devicePixelRatio || 1);
  const w = Math.max(120, Math.round(r.width || 220)), h = Math.max(68, Math.round(r.height || 92));
  if (cv.width !== Math.round(w * dpr) || cv.height !== Math.round(h * dpr)) { cv.width = Math.round(w * dpr); cv.height = Math.round(h * dpr); }
  const c = cv.getContext('2d'); c.setTransform(dpr, 0, 0, dpr, 0, 0);
  c.clearRect(0, 0, w, h);
  const acc = normHex(accentPref) || '#e83b4a';
  c.strokeStyle = 'rgba(255,255,255,0.10)'; c.lineWidth = 1;
  c.beginPath(); c.moveTo(w * 0.5, 0); c.lineTo(w * 0.5, h); c.moveTo(0, h * 0.5); c.lineTo(w, h * 0.5); c.stroke();
  const pad = 10;
  const px = pad + (fx * 0.5 + 0.5) * (w - pad * 2);
  const py = pad + (1 - Math.max(0, Math.min(1, fy))) * (h - pad * 2);
  if (active || Math.abs(fx) > 0.02 || fy > 0.04) {
    const grd = c.createRadialGradient(px, py, 3, px, py, Math.max(w, h) * 0.42);
    grd.addColorStop(0, `rgba(${accentNorm.map(v => Math.round(v * 255)).join(',')}, .34)`);
    grd.addColorStop(1, 'transparent');
    c.fillStyle = grd; c.fillRect(0, 0, w, h);
    c.strokeStyle = acc; c.globalAlpha = 0.55;
    c.beginPath(); c.moveTo(px, 0); c.lineTo(px, h); c.moveTo(0, py); c.lineTo(w, py); c.stroke();
    c.globalAlpha = 1;
  }
  c.fillStyle = active ? acc : 'rgba(244,245,248,0.60)';
  c.beginPath(); c.arc(px, py, active ? 8 : 5.5, 0, Math.PI * 2); c.fill();
  c.strokeStyle = '#090a0e'; c.lineWidth = 2; c.stroke();
}

function buildDJSeqGrid() {
  const box = $('#djseq'); if (!box || box.childElementCount) return;
  let html = '<span class="dj-seq-lab"></span>';
  for (let s = 0; s < 16; s++) {
    html += `<span class="dj-seq-num ${s % 4 === 0 ? 'beat' : ''} ${s > 0 && s % 4 === 0 ? 'bar-gap' : ''}">${s + 1}</span>`;
  }
  for (let l = 0; l < 4; l++) {
    html += `<span class="dj-seq-lab">${DJ_SEQ_LANES[l]}</span>`;
    for (let s = 0; s < 16; s++) {
      html += `<button type="button" class="dj-step ${s % 4 === 0 ? 'beat' : ''} ${s > 0 && s % 4 === 0 ? 'bar-gap' : ''}" data-lane="${l}" data-step="${s}" aria-label="${DJ_SEQ_LANES[l]} step ${s + 1}"></button>`;
    }
  }
  box.innerHTML = html;
  djStepBtns = [...box.querySelectorAll('.dj-step')];
}

function setKnobVisual(box, val) {
  const min = +(box.dataset.min ?? 0), max = +(box.dataset.max ?? 1);
  const norm = Math.max(0, Math.min(1, (val - min) / Math.max(0.001, max - min)));
  const deg = -135 + norm * 270;
  box.querySelector('.dj-knob')?.style.setProperty('--deg', `${deg.toFixed(1)}deg`);
}

function formatKnobTip(key, val) {
  if (key.startsWith('eq')) {
    if (Math.abs(val - 0.5) < 0.02) return '0.0 dB';
    if (val > 0.5) return `+${(6 * (val * 2 - 1)).toFixed(1)} dB`;
    if (val < 0.03 && djState?.isoMode !== false) return '-∞ KILL';
    return `${(-26 * (1 - val * 2)).toFixed(1)} dB`;
  }
  if (key.startsWith('filter')) {
    if (Math.abs(val) < 0.03) return 'FLAT';
    return val < 0 ? `LPF ${Math.round(-val * 100)}%` : `HPF ${Math.round(val * 100)}%`;
  }
  if (key.startsWith('stem')) return `${Math.round(val * 100)}%`;
  return `${Math.round(val * 100)}%`;
}

function syncVerticalFader(el, val) {
  if (!el) return;
  const v = Math.max(0, Math.min(1, val ?? 1));
  const fill = el.querySelector('.dj-vf-fill'), thumb = el.querySelector('.dj-vf-thumb');
  if (thumb) thumb.style.top = `calc(8px + (100% - 16px) * ${(1 - v).toFixed(4)})`;
  if (fill) fill.style.height = `calc((100% - 14px) * ${v.toFixed(4)})`;
}

function syncCrossfader(val) {
  const th = $('#djxfthumb'), tr = $('#djxftrack');
  const v = Math.max(-1, Math.min(1, val ?? -1));
  const u = (v + 1) * 0.5;
  if (th) th.style.left = `calc(12px + (100% - 24px) * ${u.toFixed(4)})`;
  if (tr) tr.setAttribute('aria-valuenow', String(Math.round(v * 100)));
}

function syncPitchFader(rate, range = 0.08) {
  const th = $('#djpitchthumb');
  const delta = (rate ?? 1) - 1;
  // Club polarity: DOWN = faster (+), UP = slower (-), pixel-clamped strictly inside track borders!
  const norm = Math.max(-1, Math.min(1, delta / Math.max(0.01, range)));
  const u = 0.5 + norm * 0.5;
  if (th) th.style.top = `calc(7px + (100% - 14px) * ${u.toFixed(4)})`;
  const rst = $('#djpitchreset');
  if (rst) rst.textContent = `${delta >= 0 ? '+' : ''}${(delta * 100).toFixed(1)}%`;
  const rng = $('#djpitchrange');
  if (rng) rng.textContent = `±${Math.round(range * 100)}%`;
}

function renderDeckBPads() {
  const box = $('#djpadsB'); if (!box) return;
  const db = djState?.deckB || { loaded: false };
  const editBtn = $('#djsmpedit');
  if (editBtn) { editBtn.hidden = djPadModeB !== 'smp'; editBtn.classList.toggle('on', djSmpEdit); }
  if (djPadModeB === 'cue') {
    const hcs = db.hotCues || [];
    box.innerHTML = Array.from({ length: 8 }, (_, i) => {
      const set = hcs[i] != null && hcs[i] >= 0;
      const st = set ? ` style="background:${DJ_HC_COLORS[i]}"` : '';
      return `<button type="button" class="dj-p8 ${set ? 'hc-set' : ''}" data-bpad="cue" data-idx="${i}"${st}>${set ? `HC ${i + 1}` : `SET ${i + 1}`}</button>`;
    }).join('');
  } else if (djPadModeB === 'loop') {
    const defs = [
      { l: '1/4', b: 0.25 }, { l: '1/2', b: 0.5 }, { l: '1B', b: 1 }, { l: '2B', b: 2 },
      { l: '4B', b: 4 }, { l: '8B', b: 8 }, { l: '/2', sc: 0.5 }, { l: '×2', sc: 2 },
    ];
    box.innerHTML = defs.map(d => {
      const on = d.b != null && db.loop && Math.abs((db.loopBeats || 0) - d.b) < 0.01;
      return `<button type="button" class="dj-p8 ${on ? 'on' : ''}" data-bpad="${d.sc ? 'lscale' : 'loop'}" data-val="${d.sc ?? d.b}">${d.l}</button>`;
    }).join('');
  } else if (djPadModeB === 'jump') {
    const jumps = [-8, -4, -2, -1, 1, 2, 4, 8];
    box.innerHTML = jumps.map(j => `<button type="button" class="dj-p8" data-bpad="jump" data-val="${j}">${j > 0 ? `+${j}B` : `${j}B`}</button>`).join('');
  } else {
    const customMap = new Map((djState?.customPads || []).map(p => [p.pad, p.name]));
    box.innerHTML = Array.from({ length: 8 }, (_, i) => {
      const cn = customMap.get(i);
      const lbl = djSmpEdit ? (cn ? `✕ ${cn.slice(0, 6)}` : `LOAD ${i + 1}`) : (cn ? cn.slice(0, 8) : DJ_PAD_DEFAULTS[i]);
      return `<button type="button" class="dj-p8 ${djSmpEdit ? 'edit-armed' : (cn ? 'accent' : '')}" data-bpad="smp" data-idx="${i}">${esc(lbl)}</button>`;
    }).join('');
  }
}

function renderDJ() {
  if (!djState) return;
  syncDJTrackHeader();
  const bpmDisp = djState.autoBpmLock ? (djState.autoBpmA || djState.bpm || 124) : (djState.bpm || 124);
  if ($('#djbpmval')) $('#djbpmval').textContent = Number(bpmDisp).toFixed(1);
  $('#djsyncA')?.classList.toggle('on', !!djState.autoBpmLock);
  $('#djautobpm')?.classList.toggle('on', !!djState.autoBpmLock);
  $('#djpflsplit')?.classList.toggle('on', !!djState.pflSplit);
  $('#djpflA')?.classList.toggle('on', !!djState.pflA);
  $('#djpflB')?.classList.toggle('on', !!djState.pflB);
  $('#djisomode')?.classList.toggle('on', djState.isoMode !== false);
  if ($('#djisomode')) $('#djisomode').textContent = djState.isoMode !== false ? 'ISO' : 'EQ';
  $('#djrev')?.classList.toggle('on', !!djState.reverse);
  $('#djbrake')?.classList.toggle('on', !!djState.brake);
  $('#djvocecho')?.classList.toggle('on', !!djState.vocEchoA);
  $('#djwash')?.classList.toggle('on', !!djState.washOut);
  $('#djjogmodeA')?.classList.toggle('on', djVinylModeA);
  if ($('#djjogmodeA')) $('#djjogmodeA').textContent = djVinylModeA ? 'VNL' : 'CDJ';
  $$('[data-roll]').forEach(b => b.classList.toggle('on', Math.abs((+b.dataset.roll) - (djState.roll || 0)) < 0.005));
  const stA = $('#djjogstateA');
  if (stA) stA.textContent = djState.brake ? 'BRK' : djState.reverse ? 'REV' : djState.roll ? `${djState.roll}B` : 'LIVE';

  // Knobs (skip actively dragged knob so user finger stays butter-smooth)
  $$('#djlayer .dj-knob-box[data-knob]').forEach(box => {
    const k = box.dataset.knob;
    if (!djActiveDrag.has(k)) setKnobVisual(box, djState[k] ?? +(box.dataset.def ?? 0.5));
    const killK = box.dataset.kill;
    if (killK) box.classList.toggle('killed', !!djState[killK]);
    else if (box.dataset.mute) box.classList.toggle('killed', (djState[k] ?? 1) < 0.04);
  });
  if (!djActiveDrag.has('faderA')) syncVerticalFader($('#djfaderA'), djState.faderA ?? 1);
  if (!djActiveDrag.has('faderB')) syncVerticalFader($('#djfaderB'), djState.faderB ?? 1);
  if (!djActiveDrag.has('crossfader')) syncCrossfader(djState.crossfader ?? -1);

  // Beat FX rack
  $$('#djfxassign button').forEach(b => b.classList.toggle('on', b.dataset.fxa === (djState.fxAssign || 'A')));
  $$('#djfxtypes button').forEach(b => b.classList.toggle('on', b.dataset.fxt === (djState.fxType || 'echo')));
  $$('#djfxbands button').forEach(b => b.classList.toggle('on', djState['fxBand' + b.dataset.fxb] !== false));
  const divObj = DJ_FX_DIVS.reduce((a, b) => Math.abs(b.v - (djState.echoBeats || 0.75)) < Math.abs(a.v - (djState.echoBeats || 0.75)) ? b : a, DJ_FX_DIVS[3]);
  if ($('#djfxdivval')) $('#djfxdivval').textContent = divObj.l;
  $('#djfxon')?.classList.toggle('on', !!djState.fxOn);
  $$('#djxytarget button').forEach(b => b.classList.toggle('on', b.dataset.xyt === (djState.xyTarget || 'A')));
  $('#djfilterlatch')?.classList.toggle('on', djLatch);
  if (djMixTab === 'xy') drawDJXY(djState.filterX || 0, djState.filterY || 0, !!djState.filterActive);

  // Crossfader curve label
  const xfBtn = $('#djxfcurve');
  if (xfBtn) xfBtn.textContent = `XF: ${(djState.xfCurve || 'smooth').toUpperCase()}`;

  // Deck B Full CDJ state
  const db = djState.deckB || { loaded: false };
  $('#djcol-b')?.classList.toggle('is-empty', !db.loaded);
  if ($('#djdeckb-name')) $('#djdeckb-name').textContent = db.loaded ? db.name : 'Load or Freeze 4B';
  const keyB = $('#djkeyB');
  if (keyB) { keyB.hidden = !(db.loaded && db.key); if (db.key) keyB.textContent = db.key; }
  $('#djloadlock')?.classList.toggle('on', db.loadLock !== false);
  $('#djkeylock')?.classList.toggle('on', !!db.keyLock);
  $('#djslipB')?.classList.toggle('on', !!db.slip);
  $('#djrevB')?.classList.toggle('on', !!db.reverse);
  $('#djquantB')?.classList.toggle('on', db.quantize !== false);
  $('#djppB')?.classList.toggle('on', !!db.playing);
  const ppB = $('#djppBicon'); if (ppB) ppB.innerHTML = `<use href="#${db.playing ? 'i-pause' : 'i-play'}"/>`;
  if ($('#djslipneedleB')) $('#djslipneedleB').hidden = !db.slip;
  if ($('#djjogstateB')) $('#djjogstateB').textContent = db.loaded ? (db.bpm ? `${Math.round(db.bpm * (db.rate || 1))}` : 'CDJ') : 'CDJ';
  if (!djActiveDrag.has('pitchB')) syncPitchFader(db.rate ?? 1, db.pitchRange ?? 0.08);
  renderDeckBPads();

  // 16-Step Sequencer drawer
  const sqBtn = $('#djseqplay');
  if (sqBtn) { sqBtn.textContent = djState.seqPlaying ? 'Stop beat' : 'Play beat'; sqBtn.classList.toggle('on', !!djState.seqPlaying); }
  $('#djseqopen')?.classList.toggle('on', !$('#djseqdrawer')?.hidden || !!djState.seqPlaying);
  buildDJSeqGrid();
  const grid = djState.seqGrid || [];
  const steps = djStepBtns || [...$$('#djseq .dj-step')];
  for (let i = 0; i < steps.length; i++) {
    const btn = steps[i], l = +btn.dataset.lane, s = +btn.dataset.step;
    btn.classList.toggle('on', !!grid[l]?.[s]);
    btn.classList.toggle('now', !!djState.seqPlaying && s === (djState.seqStep || 0));
  }
  updateDJRemainAlarms();
}

function setDJMixTab(tab) {
  djMixTab = tab;
  $$('.dj-mtab').forEach(b => b.classList.toggle('on', b.dataset.mtab === tab));
  ['eq', 'stem', 'fx', 'xy'].forEach(t => { const el = $(`#djmp-${t}`); if (el) el.hidden = t !== tab; });
  if ($('#djisomode')) $('#djisomode').hidden = tab !== 'eq';
  if (tab === 'xy') requestAnimationFrame(() => drawDJXY(djState?.filterX || 0, djState?.filterY || 0, !!djState?.filterActive, true));
}

function showDJAcademy(idx = 0) {
  djCoachOpen = true;
  djCoachIdx = Math.max(0, Math.min(DJ_DRILLS.length - 1, idx));
  const d = DJ_DRILLS[djCoachIdx];
  $$('.dj-col.coach-hi').forEach(c => c.classList.remove('coach-hi'));
  if (d.col) $(`#${d.col}`)?.classList.add('coach-hi');
  if (d.mtab) setDJMixTab(d.mtab);
  if (d.pmode) { djPadModeB = d.pmode; $$('#djpadmodesB button[data-pm]').forEach(b => b.classList.toggle('on', b.dataset.pm === d.pmode)); renderDeckBPads(); }
  const passed = djCoachPassed.has(djCoachIdx);
  const el = $('#djacademy');
  if (el) { el.hidden = false; el.classList.toggle('passed', passed); }
  if ($('#djcoachstep')) $('#djcoachstep').textContent = passed ? `PASS ${djCoachIdx + 1}/${DJ_DRILLS.length}` : `DRILL ${djCoachIdx + 1}/${DJ_DRILLS.length}`;
  if ($('#djcoachtitle')) $('#djcoachtitle').textContent = d.title;
  if ($('#djcoachmsg')) $('#djcoachmsg').textContent = d.msg;
  if ($('#djcoachnext')) $('#djcoachnext').textContent = djCoachIdx === DJ_DRILLS.length - 1 ? 'Done' : 'Next';
  $('#djtutbtn')?.classList.add('on');
}
function evaluateDJCoach() {
  if (!djCoachOpen || !djState) return;
  const d = DJ_DRILLS[djCoachIdx];
  if (d?.check && !djCoachPassed.has(djCoachIdx) && d.check(djState)) {
    djCoachPassed.add(djCoachIdx);
    showDJAcademy(djCoachIdx);
    toast(`Drill passed: ${d.title}`);
  }
}
function closeDJAcademy() {
  djCoachOpen = false;
  if ($('#djacademy')) $('#djacademy').hidden = true;
  $$('.dj-col.coach-hi').forEach(c => c.classList.remove('coach-hi'));
  $('#djtutbtn')?.classList.remove('on');
  try { localStorage.setItem('sonoris_dj_tut_v2', '1'); } catch {}
}

function setDJOpen(open, fromOrientation = false) {
  const next = !!open;
  if (next && lyricsOpen) setLyricsOpen(false);
  djOpen = next;
  if (!fromOrientation) djManual = next;
  $('#view-now')?.classList.toggle('dj-open', djOpen);
  document.body.classList.toggle('dj-open', djOpen);
  if ($('#djlayer')) $('#djlayer').hidden = !djOpen;
  $('#npdjbtn')?.classList.toggle('on', djOpen);
  if (djAnimRAF) { cancelAnimationFrame(djAnimRAF); djAnimRAF = 0; }
  if (djOpen) {
    buildDJSeqGrid();
    djSend({ enabled: true }, true);
    syncDJTrackHeader();
    api('/api/dj').then(onDJStatePush).catch(() => {});
    djLastFrameAt = performance.now();
    djAnimRAF = requestAnimationFrame(tickDJLoop);
    requestAnimationFrame(() => { if (djMixTab === 'xy') drawDJXY(djState?.filterX || 0, djState?.filterY || 0, !!djState?.filterActive, true); });
  } else {
    closeDJAcademy();
    if ($('#djbpmpop')) $('#djbpmpop').hidden = true;
    if ($('#djseqdrawer')) $('#djseqdrawer').hidden = true;
    djSend({ enabled: false }, true);
    requestAnimationFrame(() => LiquidGL.resizeAll());
  }
}

$('#npdjbtn')?.addEventListener('click', () => setDJOpen(!djOpen, false));
$('#djclose')?.addEventListener('click', () => setDJOpen(false, false));
$('#rgopendj')?.addEventListener('click', () => {
  if (activeTab !== 'now') switchTab('now', 'none');
  djManual = false;
  setDJOpen(true, true);
});
$('#djtutbtn')?.addEventListener('click', () => djCoachOpen ? closeDJAcademy() : showDJAcademy(djCoachIdx));
$('#djcoachclose')?.addEventListener('click', closeDJAcademy);
$('#djcoachprev')?.addEventListener('click', () => showDJAcademy(djCoachIdx - 1));
$('#djcoachnext')?.addEventListener('click', () => djCoachIdx < DJ_DRILLS.length - 1 ? showDJAcademy(djCoachIdx + 1) : closeDJAcademy());
$('#djblindbtn')?.addEventListener('click', () => {
  djBlindMode = !djBlindMode;
  document.body.classList.toggle('dj-blind', djBlindMode);
  $('#djblindbtn')?.classList.toggle('on', djBlindMode);
});

// Strict Mobile Landscape Routing: Now tab rotates into DJ Deck; other tabs show #rotateguard
const landscapeDJMQ = matchMedia('(orientation: landscape) and (max-height: 500px)');
function isMobileLandscape() {
  return window.innerWidth > window.innerHeight && window.innerHeight <= 500;
}
function checkAutoLandscapeDJ() {
  if (!$('#auth').hidden) return;
  const isLand = isMobileLandscape();
  if (isLand && activeTab === 'now' && !lyricsOpen && !djOpen && !apDlg.open && !homeDlg.open && !renDlg.open && $('#sheet').hidden) {
    setDJOpen(true, true);
  } else if (!isLand && djOpen && !djManual) {
    setDJOpen(false, true);
  }
}
landscapeDJMQ.addEventListener?.('change', checkAutoLandscapeDJ);
addEventListener('resize', checkAutoLandscapeDJ, { passive: true });
window.visualViewport?.addEventListener?.('resize', checkAutoLandscapeDJ, { passive: true });
if (window.ResizeObserver) new ResizeObserver(checkAutoLandscapeDJ).observe(document.documentElement);
addEventListener('orientationchange', () => setTimeout(checkAutoLandscapeDJ, 120));

// Zone 1A / 1B Controls: BPM Popover, Waveform Palette, PFL Split, Load Lock
$('#djbpmbtn')?.addEventListener('click', () => {
  const pop = $('#djbpmpop'); if (!pop) return;
  pop.hidden = !pop.hidden;
  $('#djbpmbtn')?.classList.toggle('on', !pop.hidden);
});
on($('#djbpmpop'), 'click', 'button[data-bpm]', (_, b) => {
  const next = Math.max(60, Math.min(200, Math.round(((djState?.bpm || 124) + (+b.dataset.bpm)) * 10) / 10));
  if (djState) { djState.bpm = next; djState.autoBpmLock = false; }
  djSend({ bpm: next }, true); renderDJ();
});
on($('#djbpmpop'), 'click', 'button[data-bpmmul]', (_, b) => {
  const next = Math.max(60, Math.min(200, Math.round(((djState?.bpm || 124) * (+b.dataset.bpmmul)) * 10) / 10));
  if (djState) { djState.bpm = next; djState.autoBpmLock = false; }
  djSend({ bpm: next }, true); renderDJ();
});
const toggleAutoBpm = () => {
  const v = !djState?.autoBpmLock;
  if (djState) djState.autoBpmLock = v;
  djSend({ autoBpmLock: v }, true); renderDJ();
};
$('#djautobpm')?.addEventListener('click', toggleAutoBpm);
$('#djsyncA')?.addEventListener('click', toggleAutoBpm);
$('#djtap')?.addEventListener('click', () => {
  const now = performance.now();
  djTapTimes = djTapTimes.filter(t => now - t < 2500);
  djTapTimes.push(now);
  if (djTapTimes.length >= 2) {
    let sum = 0; for (let i = 1; i < djTapTimes.length; i++) sum += djTapTimes[i] - djTapTimes[i - 1];
    const bpm = Math.max(60, Math.min(200, Math.round((60000 / (sum / (djTapTimes.length - 1))) * 10) / 10));
    if (djState) { djState.bpm = bpm; djState.autoBpmLock = false; }
    djSend({ bpm }, true); renderDJ();
  }
});
$('#djwavemode')?.addEventListener('click', () => {
  djWavePalette = djWavePalette === 'rgb' ? '3b' : 'rgb';
  $('#djwavemode').textContent = djWavePalette === 'rgb' ? 'RGB' : '3B';
  drawDJWaveforms();
});
$('#djpflsplit')?.addEventListener('click', () => {
  const v = !djState?.pflSplit; if (djState) djState.pflSplit = v;
  djSend({ pflSplit: v }, true); renderDJ();
  toast(v ? 'Split-Cue on (L=Cue / R=Master)' : 'Split-Cue off');
});
$('#djpflA')?.addEventListener('click', () => { const v = !djState?.pflA; if (djState) djState.pflA = v; djSend({ pflA: v }, true); renderDJ(); });
$('#djpflB')?.addEventListener('click', () => { const v = !djState?.pflB; if (djState) djState.pflB = v; djSend({ pflB: v }, true); renderDJ(); });
$('#djloadlock')?.addEventListener('click', () => {
  const v = !(djState?.deckB?.loadLock !== false);
  if (djState?.deckB) djState.deckB.loadLock = v;
  djSend({ deckBLoadLock: v }, true); renderDJ();
});

// Deck B Full-Track Overview Needle-Drop (protected by LOAD LOCK)
$('#djwaveBov')?.addEventListener('pointerdown', e => {
  const db = djState?.deckB; if (!db?.loaded) return;
  if (db.loadLock !== false && db.playing && (djState.crossfader ?? -1) > -0.95) {
    return toast('Deck B Load Lock active (pause or unlock to needle-drop)');
  }
  const r = e.currentTarget.getBoundingClientRect();
  const frac = Math.max(0, Math.min(1, (e.clientX - r.left) / Math.max(20, r.width)));
  db.pos = frac; drawDJWaveforms(); djSend({ deckBSeek: frac }, true);
});

// Tactile Vertical-Drag Rotary Knobs (110px sweep, ±4% center detent, double-tap reset, floating tip, tap-label Kill/Mute!)
(() => {
  const tip = $('#djknobtip');
  let lastTap = { k: '', at: 0 };
  $$('#djlayer .dj-knob-box[data-knob]').forEach(box => {
    const key = box.dataset.knob;
    const min = +(box.dataset.min ?? 0), max = +(box.dataset.max ?? 1), def = +(box.dataset.def ?? 0.5);
    const killKey = box.dataset.kill || '', isStemMute = box.dataset.mute === '1';
    const lab = box.querySelector('button.dj-klab');
    if (lab) {
      lab.addEventListener('click', e => {
        e.stopPropagation();
        if (killKey) {
          const next = !djState?.[killKey];
          if (djState) djState[killKey] = next;
          djSend({ [killKey]: next }, true); renderDJ(); evaluateDJCoach();
        } else if (isStemMute) {
          const next = (djState?.[key] ?? 1) > 0.05 ? 0 : 1;
          if (djState) djState[key] = next;
          djSend({ [key]: next }, true); renderDJ(); evaluateDJCoach();
        }
      });
    }
    let down = false, startY = 0, startVal = def, curVal = def, anchorX = 0, anchorY = 0, tipFlashT = 0;
    const knobEl = box.querySelector('.dj-knob') || box;
    const showTipAtAnchor = val => {
      if (!tip) return;
      tip.textContent = formatKnobTip(key, val);
      tip.style.left = `${Math.max(46, Math.min(innerWidth - 46, anchorX))}px`;
      const above = anchorY > 44;
      tip.style.top = `${above ? (anchorY - 6) : (anchorY + 34)}px`;
      tip.style.transform = above ? 'translate(-50%, -100%)' : 'translate(-50%, 0)';
      tip.hidden = false;
    };
    box.addEventListener('pointerdown', e => {
      if (e.target.closest('button.dj-klab')) return;
      e.preventDefault();
      const kr = knobEl.getBoundingClientRect();
      anchorX = kr.left + kr.width * 0.5;
      anchorY = kr.top;
      const now = performance.now();
      if (lastTap.k === key && now - lastTap.at < 270) {
        lastTap = { k: '', at: 0 };
        if (djState) { djState[key] = def; if (killKey) djState[killKey] = false; }
        setKnobVisual(box, def);
        djSend(killKey ? { [key]: def, [killKey]: false } : { [key]: def }, true);
        showTipAtAnchor(def);
        clearTimeout(tipFlashT);
        tipFlashT = setTimeout(() => { if (!down && tip) tip.hidden = true; }, 550);
        renderDJ(); evaluateDJCoach();
        return;
      }
      lastTap = { k: key, at: now };
      clearTimeout(tipFlashT);
      down = true; startY = e.clientY;
      startVal = djState?.[key] ?? def; curVal = startVal;
      djActiveDrag.add(key); box.classList.add('dragging');
      showTipAtAnchor(curVal);
      try { box.setPointerCapture(e.pointerId); } catch {}
    });
    box.addEventListener('pointermove', e => {
      if (!down) return;
      const dy = startY - e.clientY;
      let v = startVal + (dy / 110) * (max - min);
      v = Math.max(min, Math.min(max, v));
      // ±4% magnetic center detent at default unity (12:00)
      if (Math.abs(v - def) < (max - min) * 0.04) v = def;
      curVal = Math.round(v * 1000) / 1000;
      if (djState) djState[key] = curVal;
      setKnobVisual(box, curVal); showTipAtAnchor(curVal);
      djSend({ [key]: curVal }, false);
    });
    const end = () => {
      if (!down) return;
      down = false; djActiveDrag.delete(key); box.classList.remove('dragging');
      if (tip) tip.hidden = true;
      djSend({ [key]: curVal }, true); evaluateDJCoach();
    };
    box.addEventListener('pointerup', end); box.addEventListener('pointercancel', end);
  });
})();

// Dual Vertical Channel Upfaders (#djfaderA, #djfaderB)
$$('.dj-vfader').forEach(el => {
  const key = el.dataset.fader;
  let down = false, curVal = 1;
  const apply = (e, imm) => {
    const r = el.getBoundingClientRect();
    curVal = Math.round(Math.max(0, Math.min(1, 1 - (e.clientY - r.top) / Math.max(20, r.height))) * 1000) / 1000;
    if (djState) djState[key] = curVal;
    syncVerticalFader(el, curVal);
    djSend({ [key]: curVal }, imm);
  };
  el.addEventListener('pointerdown', e => { e.preventDefault(); down = true; djActiveDrag.add(key); try { el.setPointerCapture(e.pointerId); } catch {} apply(e, true); });
  el.addEventListener('pointermove', e => { if (down) apply(e, false); });
  const end = () => { if (!down) return; down = false; djActiveDrag.delete(key); djSend({ [key]: curVal }, true); evaluateDJCoach(); };
  el.addEventListener('pointerup', end); el.addEventListener('pointercancel', end);
});

// Permanent Hardware Crossfader (#djxftrack) with double-tap center snap
(() => {
  const tr = $('#djxftrack'); if (!tr) return;
  let down = false, curVal = -1, lastTap = 0;
  const apply = (e, imm) => {
    const r = tr.getBoundingClientRect();
    let v = Math.max(-1, Math.min(1, ((e.clientX - r.left) / Math.max(20, r.width)) * 2 - 1));
    if (Math.abs(v) < 0.04) v = 0;
    curVal = Math.round(v * 1000) / 1000;
    if (djState) djState.crossfader = curVal;
    syncCrossfader(curVal);
    djSend({ crossfader: curVal }, imm);
  };
  tr.addEventListener('pointerdown', e => {
    e.preventDefault();
    const now = performance.now();
    if (now - lastTap < 270) { lastTap = 0; curVal = 0; if (djState) djState.crossfader = 0; syncCrossfader(0); djSend({ crossfader: 0 }, true); evaluateDJCoach(); return; }
    lastTap = now; down = true; djActiveDrag.add('crossfader');
    try { tr.setPointerCapture(e.pointerId); } catch {}
    apply(e, true);
  });
  tr.addEventListener('pointermove', e => { if (down) apply(e, false); });
  const end = () => { if (!down) return; down = false; djActiveDrag.delete('crossfader'); djSend({ crossfader: curVal }, true); evaluateDJCoach(); };
  tr.addEventListener('pointerup', end); tr.addEventListener('pointercancel', end);
})();

// Club-Polarity Vertical Pitch Fader on Deck B (DOWN = Faster +, UP = Slower -)
(() => {
  const tr = $('#djpitchtrack'); if (!tr) return;
  let down = false, curRate = 1;
  const apply = (e, imm) => {
    const range = djState?.deckB?.pitchRange ?? 0.08;
    const r = tr.getBoundingClientRect();
    let norm = Math.max(-1, Math.min(1, ((e.clientY - r.top) / Math.max(20, r.height)) * 2 - 1));
    if (Math.abs(norm) < 0.05) norm = 0;
    curRate = Math.round((1 + norm * range) * 10000) / 10000;
    if (djState?.deckB) djState.deckB.rate = curRate;
    syncPitchFader(curRate, range);
    djSend({ deckBRate: curRate }, imm);
  };
  tr.addEventListener('pointerdown', e => { e.preventDefault(); down = true; djActiveDrag.add('pitchB'); try { tr.setPointerCapture(e.pointerId); } catch {} apply(e, true); });
  tr.addEventListener('pointermove', e => { if (down) apply(e, false); });
  const end = () => { if (!down) return; down = false; djActiveDrag.delete('pitchB'); djSend({ deckBRate: curRate }, true); };
  tr.addEventListener('pointerup', end); tr.addEventListener('pointercancel', end);
})();
$('#djpitchrange')?.addEventListener('click', () => {
  const cur = djState?.deckB?.pitchRange ?? 0.08;
  const idx = DJ_PITCH_RANGES.findIndex(v => Math.abs(v - cur) < 0.01);
  const next = DJ_PITCH_RANGES[(idx + 1) % DJ_PITCH_RANGES.length];
  if (djState?.deckB) djState.deckB.pitchRange = next;
  djSend({ deckBPitchRange: next }, true); renderDJ();
});
$('#djpitchreset')?.addEventListener('click', () => {
  if (djState?.deckB) djState.deckB.rate = 1;
  djSend({ deckBRate: 1 }, true); renderDJ();
});
$('#djkeylock')?.addEventListener('click', () => {
  const v = !djState?.deckB?.keyLock; if (djState?.deckB) djState.deckB.keyLock = v;
  djSend({ deckBKeyLock: v }, true); renderDJ();
});

// Dual-Zone Hardware Jog Wheels (Inner <72% = Vinyl Scratch/Backspin; Outer >=72% = Pitch Bend)
function bindDualZoneJog(el, isDeckB) {
  if (!el) return;
  const dragKey = isDeckB ? 'jogB' : 'jogA';
  let down = false, innerZone = false, lastAng = 0, lastAt = 0;
  const angOf = e => { const r = el.getBoundingClientRect(); return Math.atan2(e.clientY - (r.top + r.height * 0.5), e.clientX - (r.left + r.width * 0.5)); };
  el.addEventListener('pointerdown', e => {
    e.preventDefault(); down = true; djActiveDrag.add(dragKey); el.classList.add('active');
    const r = el.getBoundingClientRect();
    const dist = Math.hypot(e.clientX - (r.left + r.width * 0.5), e.clientY - (r.top + r.height * 0.5)) / (r.width * 0.5);
    innerZone = isDeckB ? (dist < 0.72) : (djVinylModeA && dist < 0.72);
    lastAng = angOf(e); lastAt = performance.now();
    if (innerZone) djSend(isDeckB ? { deckBJogTouch: true, deckBJogVel: 0 } : { jogTouchA: true, jogVelA: 0 }, true);
    try { el.setPointerCapture(e.pointerId); } catch {}
  });
  el.addEventListener('pointermove', e => {
    if (!down) return;
    const now = performance.now(), a = angOf(e);
    let da = a - lastAng;
    if (da > Math.PI) da -= Math.PI * 2;
    if (da < -Math.PI) da += Math.PI * 2;
    const dt = Math.max(0.008, (now - lastAt) / 1000);
    lastAng = a; lastAt = now;
    const degDelta = da * 180 / Math.PI;
    if (isDeckB) {
      djAngleB = (djAngleB + degDelta) % 360;
      const nb = $('#djneedleB'); if (nb) nb.style.transform = `rotate(${djAngleB.toFixed(1)}deg)`;
      const vel = Math.max(-4, Math.min(4, (da / dt) / 3.4));
      if (innerZone) djSend({ deckBJogVel: +vel.toFixed(3) }, false);
      else djSend({ deckBPitchBend: +Math.max(-0.06, Math.min(0.06, vel * 0.025)).toFixed(4) }, false);
    } else if (innerZone) {
      djAngleA = (djAngleA + degDelta) % 360;
      const na = $('#djneedleA'); if (na) na.style.transform = `rotate(${djAngleA.toFixed(1)}deg)`;
      const vel = Math.max(-4, Math.min(1, (da / dt) / 3.4));
      djSend({ jogVelA: +vel.toFixed(3) }, false);
    }
  });
  const end = () => {
    if (!down) return; down = false; djActiveDrag.delete(dragKey); el.classList.remove('active');
    if (isDeckB) {
      if (innerZone && djState?.deckB?.slip) {
        djAngleB = djSlipAngleB;
        djExtPosB = djExtSlipPosB;
        const nb = $('#djneedleB'); if (nb) nb.style.transform = `rotate(${djAngleB.toFixed(1)}deg)`;
      }
      djSend(innerZone ? { deckBJogTouch: false, deckBJogVel: 0 } : { deckBPitchBend: 0 }, true);
    } else if (innerZone) {
      djSend({ jogTouchA: false }, true);
    }
  };
  el.addEventListener('pointerup', end); el.addEventListener('pointercancel', end);
}
bindDualZoneJog($('#djjogA'), false);
bindDualZoneJog($('#djjogB'), true);

// Deck A Performance Controls (Freeze 4B/8B, REV, VNL, Slip Loop Roll 1/8–1B, Brake, Backspin, VOC FX, WASH)
async function doFreezeLoop(beats) {
  try {
    const r = await api('/api/dj/freeze', { method: 'POST', body: JSON.stringify({ beats }) });
    if (!r?.ok) return toast(r?.error === 'no_audio_buffered' ? 'Play audio first to capture a loop' : 'Could not freeze loop');
    api('/api/dj').then(onDJStatePush).catch(() => {});
    toast(`Frozen ${beats}-beat loop to Deck B`);
  } catch { toast('Could not freeze loop'); }
}
$('#djfreeze4')?.addEventListener('click', () => doFreezeLoop(4));
$('#djfreeze8')?.addEventListener('click', () => doFreezeLoop(8));
$('#djrev')?.addEventListener('click', () => { const v = !djState?.reverse; if (djState) djState.reverse = v; djSend({ reverse: v }, true); renderDJ(); });
$('#djjogmodeA')?.addEventListener('click', () => { djVinylModeA = !djVinylModeA; renderDJ(); });
$('#djbackspin')?.addEventListener('click', () => { djSend({ backspinA: true }, true); toast('Backspin!'); });
$('#djvocecho')?.addEventListener('click', () => { const v = !djState?.vocEchoA; if (djState) djState.vocEchoA = v; djSend({ vocEchoA: v }, true); renderDJ(); evaluateDJCoach(); });
$('#djwash')?.addEventListener('click', () => { const v = !djState?.washOut; if (djState) djState.washOut = v; djSend({ washOut: v }, true); renderDJ(); evaluateDJCoach(); });
(() => {
  const b = $('#djbrake'); if (!b) return;
  const setB = v => { if (djState) djState.brake = v; djSend({ brake: v }, true); renderDJ(); };
  b.addEventListener('pointerdown', e => { e.preventDefault(); setB(true); });
  const off = () => { if (djState?.brake) setB(false); };
  b.addEventListener('pointerup', off); b.addEventListener('pointercancel', off); b.addEventListener('pointerleave', off);
})();
$$('[data-roll]').forEach(btn => {
  const rb = +btn.dataset.roll;
  const onR = e => { e.preventDefault(); if (djState) djState.roll = rb; djSend({ roll: rb }, true); renderDJ(); evaluateDJCoach(); };
  const offR = () => { if (djState && Math.abs((djState.roll || 0) - rb) < 0.005) { djState.roll = 0; djSend({ roll: 0 }, true); renderDJ(); } };
  btn.addEventListener('pointerdown', onR);
  btn.addEventListener('pointerup', offR); btn.addEventListener('pointercancel', offR); btn.addEventListener('pointerleave', offR);
});

// Center Mixer Mode Switcher, ISO/EQ Toggle, Post-Fader Beat FX Rack, XY Pad & Footer Utilities
on($('#djcol-mix'), 'click', '.dj-mtab', (_, b) => setDJMixTab(b.dataset.mtab));
$('#djisomode')?.addEventListener('click', () => { const v = !(djState?.isoMode !== false); if (djState) djState.isoMode = v; djSend({ isoMode: v }, true); renderDJ(); });
on($('#djfxassign'), 'click', 'button[data-fxa]', (_, b) => { if (djState) djState.fxAssign = b.dataset.fxa; djSend({ fxAssign: b.dataset.fxa }, true); renderDJ(); });
on($('#djfxtypes'), 'click', 'button[data-fxt]', (_, b) => { if (djState) djState.fxType = b.dataset.fxt; djSend({ fxType: b.dataset.fxt }, true); renderDJ(); });
on($('#djfxbands'), 'click', 'button[data-fxb]', (_, b) => {
  const k = 'fxBand' + b.dataset.fxb;
  const v = !(djState?.[k] !== false);
  if (djState) djState[k] = v;
  djSend({ [k]: v }, true); renderDJ();
});
const stepFXDiv = dir => {
  const cur = djState?.echoBeats || 0.75;
  let idx = DJ_FX_DIVS.reduce((bi, d, i) => Math.abs(d.v - cur) < Math.abs(DJ_FX_DIVS[bi].v - cur) ? i : bi, 3);
  idx = Math.max(0, Math.min(DJ_FX_DIVS.length - 1, idx + dir));
  const v = DJ_FX_DIVS[idx].v;
  if (djState) djState.echoBeats = v;
  djSend({ echoBeats: v }, true); renderDJ();
};
$('#djfxdivdn')?.addEventListener('click', () => stepFXDiv(-1));
$('#djfxdivup')?.addEventListener('click', () => stepFXDiv(1));
$('#djfxon')?.addEventListener('click', () => { const v = !djState?.fxOn; if (djState) djState.fxOn = v; djSend({ fxOn: v }, true); renderDJ(); evaluateDJCoach(); });
$('#djresetfx')?.addEventListener('click', () => {
  djLatch = false;
  djSend({ resetFX: true }, true);
  toast('Mixer & FX reset');
});
on($('#djxytarget'), 'click', 'button[data-xyt]', (_, b) => { if (djState) djState.xyTarget = b.dataset.xyt; djSend({ xyTarget: b.dataset.xyt }, true); renderDJ(); });
(() => {
  const cv = $('#djxy'); if (!cv) return;
  let down = false, lastX = 0, lastY = 0;
  const applyXY = (e, imm = false) => {
    const r = cv.getBoundingClientRect();
    lastX = Math.max(-1, Math.min(1, ((e.clientX - r.left) / Math.max(20, r.width)) * 2 - 1));
    lastY = Math.max(0, Math.min(1, 1 - (e.clientY - r.top) / Math.max(20, r.height)));
    if (djState) { djState.filterX = lastX; djState.filterY = lastY; djState.filterActive = true; }
    drawDJXY(lastX, lastY, true);
    djSend({ filterX: +lastX.toFixed(3), filterY: +lastY.toFixed(3), filterActive: true }, imm);
  };
  cv.addEventListener('pointerdown', e => { e.preventDefault(); down = true; try { cv.setPointerCapture(e.pointerId); } catch {} applyXY(e, true); });
  cv.addEventListener('pointermove', e => { if (down) applyXY(e, false); });
  const end = () => {
    if (!down) return; down = false;
    if (!djLatch) {
      if (djState) { djState.filterX = 0; djState.filterY = 0; djState.filterActive = false; }
      drawDJXY(0, 0, false);
      djSend({ filterX: 0, filterY: 0, filterActive: false }, true);
    }
  };
  cv.addEventListener('pointerup', end); cv.addEventListener('pointercancel', end);
})();
$('#djfilterlatch')?.addEventListener('click', () => {
  djLatch = !djLatch;
  if (!djLatch && djState?.filterActive) {
    djState.filterX = 0; djState.filterY = 0; djState.filterActive = false;
    djSend({ filterX: 0, filterY: 0, filterActive: false }, true);
  }
  renderDJ();
});

// Zone 3 Hardware Transport & 1-Tap Club Echo Out Macros
$('#djprev')?.addEventListener('click', () => skipTrack(-1));
$('#djpp')?.addEventListener('click', togglePlay);
$('#djnext')?.addEventListener('click', () => skipTrack(1));
$('#djxfcurve')?.addEventListener('click', () => {
  const cur = djState?.xfCurve || 'smooth';
  const next = DJ_XF_CURVES[(DJ_XF_CURVES.indexOf(cur) + 1) % DJ_XF_CURVES.length];
  if (djState) djState.xfCurve = next;
  djSend({ xfCurve: next }, true); renderDJ();
});
const triggerEchoOut = deck => {
  const fKey = deck === 'A' ? 'faderA' : 'faderB';
  if (djState) { djState.fxAssign = deck; djState.fxType = 'echo'; djState.echoBeats = 0.75; djState.echoFeedback = 0.72; djState.fxDepth = 0.74; djState.fxOn = true; }
  djSend({ fxAssign: deck, fxType: 'echo', echoBeats: 0.75, echoFeedback: 0.72, fxDepth: 0.74, fxOn: true }, true);
  setTimeout(() => {
    if (djState) djState[fKey] = 0;
    djSend({ [fKey]: 0 }, true); renderDJ(); evaluateDJCoach();
  }, 140);
  renderDJ(); toast(`Echo Out Deck ${deck}`);
};
$('#djechooutA')?.addEventListener('click', () => triggerEchoOut('A'));
$('#djechooutB')?.addEventListener('click', () => triggerEchoOut('B'));

// Authentic 4-State Pioneer CDJ CUE + PLAY Latch on Deck B
(() => {
  const cueBtn = $('#djcueB'); if (!cueBtn) return;
  cueBtn.addEventListener('pointerdown', e => {
    e.preventDefault(); djCueBHeld = true; cueBtn.classList.add('on');
    djSend({ deckBCue: 'down' }, true);
  });
  const rel = () => {
    if (!djCueBHeld) return;
    djCueBHeld = false; cueBtn.classList.remove('on');
    djSend({ deckBCue: 'up' }, true);
  };
  cueBtn.addEventListener('pointerup', rel); cueBtn.addEventListener('pointercancel', rel);
})();
$('#djppB')?.addEventListener('click', () => {
  if (djCueBHeld) {
    djCueBHeld = false; $('#djcueB')?.classList.remove('on');
    if (djState?.deckB) djState.deckB.playing = true;
    djSend({ deckBCue: 'latchPlay' }, true); renderDJ(); evaluateDJCoach();
    return;
  }
  const v = !djState?.deckB?.playing;
  if (djState?.deckB) djState.deckB.playing = v;
  djSend({ deckBPlaying: v }, true); renderDJ(); evaluateDJCoach();
});
$('#djsyncB')?.addEventListener('click', () => { djSend({ deckBSync: true }, true); toast('Deck B BPM synced'); });
$('#djquantB')?.addEventListener('click', () => {
  const v = !(djState?.deckB?.quantize !== false);
  if (djState?.deckB) djState.deckB.quantize = v;
  djSend({ deckBQuantize: v }, true); renderDJ();
});
$('#djslipB')?.addEventListener('click', () => {
  const v = !djState?.deckB?.slip; if (djState?.deckB) djState.deckB.slip = v;
  djSend({ deckBSlip: v }, true); renderDJ();
});
$('#djrevB')?.addEventListener('click', () => {
  const v = !djState?.deckB?.reverse; if (djState?.deckB) djState.deckB.reverse = v;
  djSend({ deckBReverse: v }, true); renderDJ();
});
$('#djdeckb-clr')?.addEventListener('click', () => {
  const db = djState?.deckB;
  if (db?.loadLock !== false && db?.playing && (djState.crossfader ?? -1) > -0.95) {
    return toast('Deck B Load Lock active');
  }
  djSend({ deckBClear: true }, true);
});

// Deck B 8-Pad Multi-Mode Bank (CUE / LOOP / JUMP / SMP + safe EDIT mode!)
on($('#djpadmodesB'), 'click', 'button[data-pm]', (_, b) => {
  djPadModeB = b.dataset.pm;
  if (djPadModeB !== 'smp') djSmpEdit = false;
  $$('#djpadmodesB button[data-pm]').forEach(x => x.classList.toggle('on', x.dataset.pm === djPadModeB));
  renderDeckBPads();
});
$('#djsmpedit')?.addEventListener('click', () => { djSmpEdit = !djSmpEdit; renderDeckBPads(); });
(() => {
  const box = $('#djpadsB'); if (!box) return;
  let hcTimer = 0, hcCleared = false;
  box.addEventListener('pointerdown', e => {
    const btn = e.target.closest('.dj-p8'); if (!btn) return;
    e.preventDefault();
    const kind = btn.dataset.bpad;
    btn.classList.add('hit'); setTimeout(() => btn.classList.remove('hit'), 100);
    if (kind === 'cue') {
      const idx = +btn.dataset.idx;
      hcCleared = false;
      clearTimeout(hcTimer);
      if (btn.classList.contains('hc-set')) {
        hcTimer = setTimeout(() => {
          hcCleared = true;
          djSend({ hotCue: idx, hotCueClear: true }, true);
          toast(`Cleared Hot Cue ${idx + 1}`);
        }, 550);
      }
      djSend({ hotCue: idx }, true); evaluateDJCoach();
    } else if (kind === 'loop') {
      const b = +btn.dataset.val;
      const active = djState?.deckB?.loop && Math.abs((djState.deckB.loopBeats || 0) - b) < 0.01;
      djSend({ deckBAutoLoop: active ? 0 : b }, true);
    } else if (kind === 'lscale') {
      djSend({ deckBLoopScale: +btn.dataset.val }, true);
    } else if (kind === 'jump') {
      djSend({ deckBBeatJump: +btn.dataset.val }, true);
    } else if (kind === 'smp') {
      const idx = +btn.dataset.idx;
      if (djSmpEdit) {
        const hasCustom = (djState?.customPads || []).some(p => p.pad === idx);
        if (hasCustom) {
          api('/api/dj/pad-clear', { method: 'POST', body: JSON.stringify({ pad: idx }) }).then(() => toast(`Cleared Pad ${idx + 1}`)).catch(() => {});
        } else {
          djPadUploadTarget = idx;
          $('#djpadfilein')?.click();
        }
      } else {
        djSend({ triggerPad: idx, velocity: 1.0 }, true);
      }
    }
  });
  const clr = () => clearTimeout(hcTimer);
  box.addEventListener('pointerup', clr); box.addEventListener('pointercancel', clr); box.addEventListener('pointerleave', clr);
})();

async function uploadDJAudio(file, pad = null) {
  if (!file) return;
  toast(`Loading ${file.name}…`);
  try {
    const q = `/api/dj/upload?name=${encodeURIComponent(file.name)}${pad != null ? `&pad=${pad}` : ''}`;
    const res = await fetch(qs(q), { method: 'POST', headers: { ...authHeaders() }, body: file });
    const d = await res.json();
    if (!d?.ok) return toast(d?.error === 'load_locked' ? 'Deck B Load Lock active' : (d?.error || 'Could not load audio file'));
    api('/api/dj').then(onDJStatePush).catch(() => {});
    toast(pad != null ? `Loaded "${d.name}" to Pad ${pad + 1}` : `Loaded "${d.name}" (${d.bpm ? Math.round(d.bpm) + ' BPM · ' + d.key : 'ready'})`);
  } catch { toast('Upload failed'); }
}
$('#djfilein')?.addEventListener('change', e => { const f = e.target.files?.[0]; e.target.value = ''; if (f) uploadDJAudio(f, null); });
$('#djpadfilein')?.addEventListener('change', e => { const f = e.target.files?.[0]; e.target.value = ''; if (f && djPadUploadTarget >= 0) uploadDJAudio(f, djPadUploadTarget); djPadUploadTarget = -1; });

// Expandable Full-Width 16-Step Sequencer Drawer
$('#djseqopen')?.addEventListener('click', () => {
  const dr = $('#djseqdrawer'); if (!dr) return;
  dr.hidden = !dr.hidden;
  if (!dr.hidden) { buildDJSeqGrid(); renderDJ(); }
  $('#djseqopen')?.classList.toggle('on', !dr.hidden || !!djState?.seqPlaying);
});
$('#djseqclose')?.addEventListener('click', () => {
  if ($('#djseqdrawer')) $('#djseqdrawer').hidden = true;
  $('#djseqopen')?.classList.toggle('on', !!djState?.seqPlaying);
});
$('#djseqplay')?.addEventListener('click', () => { const v = !djState?.seqPlaying; if (djState) djState.seqPlaying = v; djSend({ seqPlaying: v }, true); renderDJ(); });
on($('#djseqpresets'), 'click', 'button[data-seqp]', (_, b) => { djSend({ seqPreset: b.dataset.seqp }, true); });
on($('#djseq'), 'click', '.dj-step', (_, b) => {
  const l = +b.dataset.lane, s = +b.dataset.step;
  const on = !b.classList.contains('on');
  b.classList.toggle('on', on);
  if (djState?.seqGrid?.[l]) djState.seqGrid[l][s] = on;
  djSend({ seqLane: l, seqStep: s, seqOn: on }, true);
});

mountSeg($('#eqtargetseg'), b => { const t = b.dataset.target; if (eqState) eqState.outputTarget = t; syncSeg($('#eqtargetseg'), t, 'target'); eqSend({ outputTarget: t }); renderEQ(); });
document.fonts?.ready?.then(() => { positionTabLens(TABS.indexOf(activeTab), false); LiquidGL.resizeAll(); });
KEY ? boot() : showAuth();
})();
