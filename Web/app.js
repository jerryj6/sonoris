/* Sonoris — Liquid Glass Apple Music Remote PWA */
(() => {
'use strict';

/* ============ Helpers & Identity ============ */
const $ = s => document.querySelector(s);
const $$ = s => [...document.querySelectorAll(s)];
const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const fmtT = s => {
  s = Math.max(0, Math.round(s || 0));
  return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, '0')}`;
};
const fmtTotalDur = secs => {
  const mins = Math.max(0, Math.round((secs || 0) / 60));
  if (mins < 60) return `${mins} min`;
  const h = Math.floor(mins / 60), m = mins % 60;
  return m ? `${h}h ${m}m` : `${h}h`;
};
const plural = (n, word) => `${n} ${word}${n === 1 ? '' : 's'}`;

const qp = new URLSearchParams(location.search);
let KEY = qp.get('key') || localStorage.getItem('sonoris_key') || localStorage.getItem('mr_key') || '';
if (qp.get('key')) {
  localStorage.setItem('sonoris_key', KEY);
}
let DEVICE_ID = localStorage.getItem('sonoris_dev_id') || '';
if (!DEVICE_ID) {
  DEVICE_ID = (crypto.randomUUID ? crypto.randomUUID() : 'dev-' + Math.random().toString(36).slice(2) + Date.now().toString(36));
  localStorage.setItem('sonoris_dev_id', DEVICE_ID);
}
const IS_PWA = () => matchMedia('(display-mode: standalone)').matches || navigator.standalone === true;

const authHeaders = () => ({
  'X-Sonoris-Key': KEY,
  'X-Device-Id': DEVICE_ID,
  'X-Device-PWA': IS_PWA() ? '1' : '0',
});
const qs = p => p + (p.includes('?') ? '&' : '?') + 'key=' + encodeURIComponent(KEY);
const api = async (path, opts = {}) => {
  const headers = { ...authHeaders(), ...(opts.headers || {}) };
  const r = await fetch(qs(path), { ...opts, headers });
  if (r.status === 401) { showAuth('Session expired or unpaired. Re-enter PIN or key.'); throw new Error('unauthorized'); }
  if (!r.ok) throw new Error('http ' + r.status);
  return r.json();
};
const artURL = (pl, id, w = 160) =>
  `/art?pl=${encodeURIComponent(pl)}&id=${encodeURIComponent(id)}&w=${w}&key=${encodeURIComponent(KEY)}`;

/* ============ Toast ============ */
let toastT = null;
function toast(msg, ms = 2500) {
  const t = $('#toast');
  t.textContent = msg; t.hidden = false; t.style.opacity = 1;
  clearTimeout(toastT);
  toastT = setTimeout(() => { t.style.opacity = 0; setTimeout(() => { t.hidden = true; }, 320); }, ms);
}

/* ============ Procedural Liquid Glass Chromatic Refraction ============ */
function buildLiquidDisplacementMap() {
  const imgEl = $('#lg-disp-map');
  if (!imgEl) return;
  const w = 192, h = 192;
  const c = document.createElement('canvas');
  c.width = w; c.height = h;
  const ctx = c.getContext('2d');
  const img = ctx.createImageData(w, h);
  const d = img.data;
  const r = 46;
  const bevel = 36;
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < w; x++) {
      const px = x - w / 2, py = y - h / 2;
      const bx = w / 2 - r, by = h / 2 - r;
      const qx = Math.abs(px) - bx, qy = Math.abs(py) - by;
      const sdf = Math.min(Math.max(qx, qy), 0) + Math.hypot(Math.max(qx, 0), Math.max(qy, 0)) - r;
      let dx = 0, dy = 0;
      if (sdf < 0 && sdf > -bevel) {
        const t = 1 - (-sdf / bevel);
        const mag = Math.pow(t, 1.45);
        const nx = qx > 0 ? Math.sign(px) * (qx / (Math.hypot(Math.max(qx, 0), Math.max(qy, 0)) || 1)) : (qx > qy ? Math.sign(px) : 0);
        const ny = qy > 0 ? Math.sign(py) * (qy / (Math.hypot(Math.max(qx, 0), Math.max(qy, 0)) || 1)) : (qy >= qx ? Math.sign(py) : 0);
        const nLen = Math.hypot(nx, ny) || 1;
        dx = -(nx / nLen) * mag;
        dy = -(ny / nLen) * mag;
      }
      const idx = (y * w + x) * 4;
      d[idx] = Math.max(0, Math.min(255, Math.round(128 + dx * 124)));
      d[idx + 1] = Math.max(0, Math.min(255, Math.round(128 + dy * 124)));
      d[idx + 2] = 128;
      d[idx + 3] = 255;
    }
  }
  ctx.putImageData(img, 0, 0);
  imgEl.setAttribute('href', c.toDataURL('image/png'));
  $('#lg-disp-r')?.setAttribute('scale', '28.0');
  $('#lg-disp-g')?.setAttribute('scale', '21.0');
  $('#lg-disp-b')?.setAttribute('scale', '14.0');
  if (CSS.supports && CSS.supports('backdrop-filter', 'url(#lg-refract) blur(2px)')) {
    document.documentElement.classList.add('has-backdrop-svg');
  }
}

/* ============ WebGL Liquid Glass Slider (from uikit.even.how / Entrain) ============ */
class LiquidSliderGL {
  constructor(shell, input) {
    this.shell = shell;
    this.input = input;
    this.canvas = shell.querySelector('canvas');
    this.fraction = 0;
    this.target = 0;
    this.pressed = 0;
    this.dragging = false;
    this.dirty = true;
    this.width = 1;
    this.height = 44;
    if (!this.canvas) return;
    this.initGL();
    if (this.gl) {
      new ResizeObserver(() => this.resize()).observe(this.canvas);
      this.resize();
      requestAnimationFrame(this.loop);
    }
  }
  initGL() {
    const gl = this.canvas.getContext('webgl', { alpha: true, antialias: true, powerPreference: 'low-power' });
    if (!gl) return;
    const vsSrc = `attribute vec2 a_pos; varying vec2 uv; void main(){uv=a_pos*.5+.5;gl_Position=vec4(a_pos,0.,1.);}`;
    const fsSrc = `precision highp float;
      varying vec2 uv; uniform vec2 size; uniform float pos; uniform float press; uniform float dark; uniform vec3 accent;
      float rounded(vec2 p, vec2 b, float r){ vec2 q=abs(p)-b+r; return min(max(q.x,q.y),0.)+length(max(q,0.))-r; }
      vec4 scene(vec2 p){
        float padX = 14.0;
        float railD = length(vec2(max(abs(p.x)-(size.x*.5-padX-6.),0.), p.y));
        float track = 1.-smoothstep(2.1, 3.1, railD);
        vec3 rail = mix(vec3(.78,.79,.82), vec3(.32,.33,.36), dark);
        float fillM = 1.-smoothstep(pos-1., pos+1., p.x);
        vec3 col = mix(rail, accent, fillM);
        float alpha = track * mix(.72, .94, fillM);
        return vec4(col * track, alpha);
      }
      void main(){
        vec2 p = (uv-.5)*size;
        vec2 halfS = mix(vec2(17.,10.5), vec2(22.,13.5), press);
        vec2 loc = p - vec2(pos, 0.);
        float d = rounded(loc, halfS, halfS.y);
        vec4 base = scene(p);
        float sh = exp(-max(rounded(loc-vec2(0.,-2.5), halfS, halfS.y),0.)*.30)*(1.-smoothstep(0.,1.,-d));
        base.rgb *= 1.-sh*.16;
        base.a = max(base.a, sh*.22);
        if (d < 1.2) {
          float inside = max(-d, 0.);
          float bevel = 1.-smoothstep(0., 8.5, inside);
          float e = 0.6;
          vec2 n = vec2(rounded(loc+vec2(e,0.),halfS,halfS.y)-rounded(loc-vec2(e,0.),halfS,halfS.y),
                        rounded(loc+vec2(0.,e),halfS,halfS.y)-rounded(loc-vec2(0.,e),halfS,halfS.y));
          // Spectral RGB chromatic dispersion along the curved bevel while active/pressed
          vec4 refrR = scene(p - n*bevel*7.2 - loc*0.08);
          vec4 refrG = scene(p - n*bevel*5.6 - loc*0.06);
          vec4 refrB = scene(p - n*bevel*4.1 - loc*0.04);
          vec3 refrRGB = vec3(refrR.r, refrG.g, refrB.b);
          float refrA = clamp((refrR.a + refrG.a + refrB.a) / 3.0, 0., 1.);
          // Crisp pure-white pill at rest; translucent liquid glass lens when pressed
          vec3 tintRest = vec3(1.0);
          vec3 tintGlass = mix(vec3(0.98, 0.99, 1.0), vec3(0.90, 0.94, 1.0), dark);
          vec3 dispersed = mix(tintGlass * 0.88, refrRGB, refrA);
          float dispersionTint = bevel * press * 0.16;
          dispersed += vec3(max(0., n.x)*dispersionTint, 0., max(0., -n.x)*dispersionTint);
          vec3 glass = mix(tintRest, dispersed, press * 0.88);
          float rim = 1.-smoothstep(0.25, 1.9, inside);
          float topArc = clamp(.5 + n.y*.5, 0., 1.);
          glass += vec3(rim * mix(0.0, 0.24 + 0.44*topArc, press));
          float cov = 1.-smoothstep(-.75, .75, d);
          base.rgb = mix(base.rgb, glass, cov);
          base.a = mix(base.a, mix(1.0, mix(0.46, 0.78, refrA) + rim * 0.24, press), cov);
        }
        gl_FragColor = vec4(base.rgb * base.a, base.a);
      }`;
    const compile = (type, src) => {
      const sh = gl.createShader(type); gl.shaderSource(sh, src); gl.compileShader(sh);
      if (!gl.getShaderParameter(sh, gl.COMPILE_STATUS)) { gl.deleteShader(sh); return null; }
      return sh;
    };
    const vs = compile(gl.VERTEX_SHADER, vsSrc), fs = compile(gl.FRAGMENT_SHADER, fsSrc);
    if (!vs || !fs) return;
    const prog = gl.createProgram();
    gl.attachShader(prog, vs); gl.attachShader(prog, fs); gl.linkProgram(prog);
    if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) return;
    gl.useProgram(prog);
    const buf = gl.createBuffer(); gl.bindBuffer(gl.ARRAY_BUFFER, buf);
    gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1,-1, 1,-1, -1,1, 1,1]), gl.STATIC_DRAW);
    const loc = gl.getAttribLocation(prog, 'a_pos');
    gl.enableVertexAttribArray(loc); gl.vertexAttribPointer(loc, 2, gl.FLOAT, false, 0, 0);
    this.gl = gl; this.prog = prog;
    this.u = Object.fromEntries(['size','pos','press','dark','accent'].map(k => [k, gl.getUniformLocation(prog, k)]));
    this.shell.dataset.gl = 'true';
  }
  resize() {
    if (!this.canvas) return;
    const r = this.canvas.getBoundingClientRect(), dpr = Math.min(devicePixelRatio || 1, 3);
    this.width = r.width || 1; this.height = r.height || 44;
    const w = Math.max(1, Math.round(this.width * dpr)), h = Math.max(1, Math.round(this.height * dpr));
    if (this.canvas.width !== w || this.canvas.height !== h) {
      this.canvas.width = w; this.canvas.height = h; this.dirty = true;
    }
  }
  sync() {
    const min = Number(this.input.min) || 0, max = Number(this.input.max) || 100;
    this.target = max > min ? (Number(this.input.value) - min) / (max - min) : 0;
    this.dirty = true;
  }
  loop = () => {
    requestAnimationFrame(this.loop);
    if (!this.gl || !this.width) return;
    const dFrac = this.target - this.fraction;
    const dPress = (this.dragging ? 1 : 0) - this.pressed;
    if (Math.abs(dFrac) > 0.0005 || Math.abs(dPress) > 0.001 || this.dirty) {
      this.fraction += dFrac * (this.dragging ? 0.55 : 0.28);
      this.pressed += dPress * 0.24;
      this.dirty = Math.abs(dFrac) > 0.0005 || Math.abs(dPress) > 0.001;
      const dark = isDarkMode() ? 1 : 0;
      const gl = this.gl;
      gl.viewport(0, 0, this.canvas.width, this.canvas.height);
      gl.clearColor(0, 0, 0, 0); gl.clear(gl.COLOR_BUFFER_BIT);
      gl.useProgram(this.prog);
      gl.uniform2f(this.u.size, this.width, this.height);
      gl.uniform1f(this.u.pos, (this.fraction - 0.5) * Math.max(10, this.width - 28 - 36));
      gl.uniform1f(this.u.press, this.pressed);
      gl.uniform1f(this.u.dark, dark);
      gl.uniform3f(this.u.accent, accentRGBNorm[0], accentRGBNorm[1], accentRGBNorm[2]);
      gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
    }
  };
}

let seekGL = null, volGL = null;

/* ============ Theme & Full Accent Color Customization ============ */
const ACCENTS = [
  { id: 'crimson', label: 'Apple Red', hex: '#FC3C44' },
  { id: 'cobalt',  label: 'Cobalt',    hex: '#007AFF' },
  { id: 'violet',  label: 'Violet',    hex: '#8B5CF6' },
  { id: 'emerald', label: 'Emerald',   hex: '#10B981' },
  { id: 'amber',   label: 'Amber',     hex: '#F59E0B' },
  { id: 'rose',    label: 'Rose',      hex: '#EC4899' },
];
let themePref = localStorage.getItem('sonoris_theme') || 'system';
let accentPref = localStorage.getItem('sonoris_accent') || '#FC3C44';
let accentRGBNorm = [252 / 255, 60 / 255, 68 / 255];

function normalizeHex(val) {
  const raw = String(val || '').trim();
  const preset = ACCENTS.find(a => a.id === raw.toLowerCase());
  if (preset) return preset.hex;
  const clean = raw.replace(/^#/, '');
  if (/^[0-9a-fA-F]{6}$/.test(clean)) return '#' + clean.toUpperCase();
  if (/^[0-9a-fA-F]{3}$/.test(clean)) {
    return '#' + clean.split('').map(c => c + c).join('').toUpperCase();
  }
  return null;
}

function hexToRGB(hex) {
  const h = hex.replace('#', '');
  return [parseInt(h.slice(0, 2), 16), parseInt(h.slice(2, 4), 16), parseInt(h.slice(4, 6), 16)];
}

function relativeLuminance(r, g, b) {
  const lin = c => {
    const s = c / 255;
    return s <= 0.03928 ? s / 12.92 : Math.pow((s + 0.055) / 1.055, 2.4);
  };
  return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b);
}

function isDarkMode() {
  if (themePref === 'dark') return true;
  if (themePref === 'light') return false;
  return matchMedia('(prefers-color-scheme: dark)').matches;
}
function applyAppearance() {
  const root = document.documentElement;
  if (themePref === 'system') root.removeAttribute('data-theme');
  else root.setAttribute('data-theme', themePref);
  const hex = normalizeHex(accentPref) || '#FC3C44';
  const [r, g, b] = hexToRGB(hex);
  accentRGBNorm = [r / 255, g / 255, b / 255];
  const lum = relativeLuminance(r, g, b);
  const ink = lum > 0.56 ? '#111114' : '#ffffff';
  root.style.setProperty('--accent', hex);
  root.style.setProperty('--accent-rgb', `${r}, ${g}, ${b}`);
  root.style.setProperty('--accent-ink', ink);
  root.style.setProperty('--accentsoft', `rgba(${r}, ${g}, ${b}, 0.16)`);
  document.querySelector('meta[name="apple-mobile-web-app-status-bar-style"]')
    .content = isDarkMode() ? 'black-translucent' : 'default';
  syncSeg($('#themeseg'), themePref, 'theme');
  $$('#accentswatches .swatch').forEach(sw => sw.classList.toggle('on', sw.dataset.hex === hex));
  if ($('#accentpicker')) $('#accentpicker').value = hex.toLowerCase();
  if ($('#accenthex') && document.activeElement !== $('#accenthex')) $('#accenthex').value = hex.slice(1);
  if ($('#accenthexlabel')) $('#accenthexlabel').textContent = hex;
  if ($('#accentwheelring')) $('#accentwheelring').style.boxShadow = `inset 0 0 0 2px ${hex}, 0 1px 4px rgba(0, 0, 0, 0.2)`;
  if (seekGL) seekGL.dirty = true;
  if (volGL) volGL.dirty = true;
}
matchMedia('(prefers-color-scheme: dark)').addEventListener('change', applyAppearance);

function syncSeg(segEl, activeVal, attr) {
  if (!segEl) return;
  const btns = [...segEl.querySelectorAll('button')];
  let target = btns.find(b => b.dataset[attr] === activeVal) || btns[0];
  btns.forEach(b => b.classList.toggle('on', b === target));
  const thumb = segEl.querySelector('.seg-thumb');
  if (thumb && target && target.offsetWidth) {
    thumb.style.width = target.offsetWidth + 'px';
    thumb.style.transform = `translateX(${target.offsetLeft - 3}px)`;
  }
}

/* ============ Auth Gate ============ */
let authMode = 'pin';
function showAuth(msg) {
  $('#app').hidden = true;
  $('#auth').hidden = false;
  if (msg) $('#authmsg').textContent = msg;
  requestAnimationFrame(() => syncSeg($('#authmode'), authMode, 'mode'));
}
$('#authmode').addEventListener('click', e => {
  const b = e.target.closest('button[data-mode]');
  if (!b) return;
  authMode = b.dataset.mode;
  syncSeg($('#authmode'), authMode, 'mode');
  const inp = $('#authkey');
  inp.value = '';
  if (authMode === 'pin') {
    inp.inputMode = 'numeric'; inp.placeholder = '6-digit pairing PIN';
  } else {
    inp.inputMode = 'text'; inp.placeholder = 'Paste access key';
  }
  inp.focus();
});
$('#authform').addEventListener('submit', async e => {
  e.preventDefault();
  const val = $('#authkey').value.trim();
  if (!val) return;
  if (authMode === 'pin') {
    try {
      const r = await fetch('/api/pair', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', ...authHeaders() },
        body: JSON.stringify({ code: val, deviceId: DEVICE_ID, pwa: IS_PWA() })
      });
      if (!r.ok) { toast('Invalid pairing PIN'); return; }
      const d = await r.json();
      if (d.key) {
        KEY = d.key;
        localStorage.setItem('sonoris_key', KEY);
        boot();
      }
    } catch { toast('Could not reach Mac'); }
  } else {
    KEY = val;
    localStorage.setItem('sonoris_key', KEY);
    boot();
  }
});

/* ============ State ============ */
const S = {
  s: { connected: false, state: 'stopped', pos: 0, vol: 50, mute: false, shuffle: false, repeat: 'off', eq: false, autoEQ: true, eqProfile: 'harman-warmth', eqProfileName: 'Harman Balanced', eqReason: '' },
  tr: null,
  q: null,
};
const lib = { tracks: {}, library: [], playlists: [], loaded: false };
let libScope = localStorage.getItem('sonoris_lib_scope') || 'library';
let quickMixKeys = [];
let eqState = null;
let eqCatFilter = 'All';

const tkeyOf = t => t ? `${t.pl}|${t.id}` : null;
const meta = key => {
  if (!key) return null;
  if (key.startsWith('cat|')) return S.q?.cat?.[key] || null;
  return lib.tracks[key] || lib.tracks['library|' + key.split('|')[1]] || null;
};
const ghost = m => !m || !(m.n || '').trim() || /^mzaf_\d+/i.test(m.n || '') || (!m.a && !m.al && /^\d+$/.test(m.n || ''));

const IC = {
  note: '<svg viewBox="0 0 24 24" width="20" height="20"><path d="M9.5 18.4V6.9l9.4-2.2v11.4" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linejoin="round" stroke-linecap="round"/><circle cx="6.7" cy="18.4" r="2.6" fill="currentColor"/><circle cx="16.1" cy="16.1" r="2.6" fill="currentColor"/></svg>',
  chev: '<svg viewBox="0 0 24 24" width="18" height="18"><path d="M9 5l7 7-7 7" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/></svg>',
  check: '<svg viewBox="0 0 24 24" width="17" height="17"><path d="M5 12.5l4.6 4.6L19.5 7.5" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round"/></svg>',
  heart: f => `<svg viewBox="0 0 24 24" width="22" height="22"><path d="M12 20.4C7 16.9 3.6 13.9 2.5 10.6 1.5 7.7 3.4 4.6 6.6 4.6c2 0 3.7 1.1 5.4 3 1.7-1.9 3.4-3 5.4-3 3.2 0 5.1 3.1 4.1 6-1.1 3.3-4.5 6.3-9.5 9.8z" fill="${f ? 'currentColor' : 'none'}" stroke="currentColor" stroke-width="1.6" stroke-linejoin="round"/></svg>`,
  speaker: mute => mute
    ? '<svg viewBox="0 0 24 24" width="20" height="20"><path d="M4 9v6h4l5 4V5L8 9z" fill="currentColor"/><path d="M16.5 9.5l5 5m0-5-5 5" stroke="currentColor" stroke-width="1.7" stroke-linecap="round"/></svg>'
    : '<svg viewBox="0 0 24 24" width="20" height="20"><path d="M4 9v6h4l5 4V5L8 9z" fill="currentColor"/></svg>',
  dots: '<svg viewBox="0 0 24 24" width="18" height="18"><circle cx="6" cy="12" r="1.7" fill="currentColor"/><circle cx="12" cy="12" r="1.7" fill="currentColor"/><circle cx="18" cy="12" r="1.7" fill="currentColor"/></svg>',
  grip: '<svg viewBox="0 0 24 24" width="20" height="20"><path d="M7 7h10M7 12h10M7 17h10" stroke="currentColor" stroke-width="2" stroke-linecap="round"/></svg>',
  eqbars: '<span class="eqbars"><i></i><i></i><i></i></span>',
  cloud: '<svg class="cloudic" viewBox="0 0 24 24" width="17" height="17"><path d="M6.7 18.5a4.2 4.2 0 01-.5-8.4 5.6 5.6 0 0111-1 3.8 3.8 0 01-.9 9.4z" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linejoin="round"/></svg>',
  catPlaylists: '<svg viewBox="0 0 24 24" width="25" height="25"><path d="M9.2 16.9V6.4l8.3-1.9v10.2" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linejoin="round" stroke-linecap="round"/><circle cx="6.7" cy="16.9" r="2.4" fill="currentColor"/><circle cx="15" cy="14.7" r="2.4" fill="currentColor"/><path d="M3.5 7.5h3M3.5 10.5h3" stroke="currentColor" stroke-width="1.6" stroke-linecap="round"/></svg>',
  catArtists: '<svg viewBox="0 0 24 24" width="25" height="25"><rect x="8" y="4" width="8" height="10" rx="4" fill="none" stroke="currentColor" stroke-width="1.7"/><path d="M5 11a7 7 0 0 0 14 0M12 18v3M9 21h6" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round"/></svg>',
  catAlbums: '<svg viewBox="0 0 24 24" width="25" height="25"><rect x="3.5" y="6.5" width="13" height="13" rx="2.5" fill="none" stroke="currentColor" stroke-width="1.7"/><path d="M7.5 3.5h10A2.5 2.5 0 0 1 20 6v10" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round"/><circle cx="10" cy="13" r="2.6" fill="none" stroke="currentColor" stroke-width="1.5"/></svg>',
  catSongs: '<svg viewBox="0 0 24 24" width="25" height="25"><path d="M9.8 17.4V7l8.7-2v10.4" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linejoin="round" stroke-linecap="round"/><circle cx="7.3" cy="17.4" r="2.5" fill="currentColor"/><circle cx="16" cy="15.4" r="2.5" fill="currentColor"/></svg>',
};
const THUMB = `<span class="thumb">${IC.note}</span>`;
const MOREBTN = `<button class="more" aria-label="More">${IC.dots}</button>`;

document.addEventListener('error', e => {
  const t = e.target;
  if (t.tagName !== 'IMG' || t.dataset.fb === 'done') return;
  t.dataset.fb = 'done';
  if (t.closest('.np-artwrap')) { t.style.visibility = 'hidden'; return; }
  if (t.closest('.album-cell, .hero-art, .mini-art, .sheet-art, .h-card')) {
    t.style.display = 'none';
    if (!t.parentElement.querySelector('.art-ph')) {
      const ph = document.createElement('span');
      ph.className = 'art-ph'; ph.innerHTML = IC.note;
      t.parentElement.insertBefore(ph, t);
    }
    return;
  }
  const s = document.createElement('span');
  s.className = 'thumb'; s.innerHTML = IC.note;
  t.replaceWith(s);
}, true);

function resetImg(img) {
  img.style.visibility = ''; img.style.display = ''; delete img.dataset.fb;
  img.parentElement.querySelector('.art-ph')?.remove();
}

/* ============ WebSocket ============ */
let ws = null, backoff = 500, wsOpen = false;
function connect() {
  const proto = location.protocol === 'https:' ? 'wss' : 'ws';
  ws = new WebSocket(`${proto}://${location.host}/ws?key=${encodeURIComponent(KEY)}&did=${encodeURIComponent(DEVICE_ID)}&pwa=${IS_PWA() ? '1' : '0'}`);
  ws.onopen = () => {
    wsOpen = true; backoff = 500;
    $('#connbar').hidden = true;
    $('#sbstatus').textContent = 'Connected to Mac';
    ws.send(JSON.stringify({ t: 'hello', deviceId: DEVICE_ID, pwa: IS_PWA() }));
  };
  ws.onmessage = e => {
    if (typeof e.data !== 'string') return;
    const m = JSON.parse(e.data);
    if (m.t === 'state') onState(m);
    else if (m.t === 'library') loadLibrary();
    else if (m.t === 'eq' && m.eq) { eqState = m.eq; renderEQ(); }
    else if (m.t === 'pos') { S.s.pos = m.p; if (m.st) S.s.state = m.st; }
  };
  ws.onclose = () => {
    wsOpen = false;
    $('#connbar').hidden = false;
    $('#conntext').textContent = 'Reconnecting… Tap to retry';
    $('#sbstatus').textContent = 'Reconnecting…';
    setTimeout(connect, backoff);
    backoff = Math.min(backoff * 1.7, 8000);
  };
  ws.onerror = () => ws.close();
}
$('#connbar').onclick = () => {
  if (wsOpen) return;
  backoff = 500;
  $('#conntext').textContent = 'Connecting…';
  connect();
};

/* ============ State Application ============ */
let lastTrackKey = '';
let playStateLockUntil = 0;
let trackLockUntil = 0;
function onState(m) {
  const prevState = S.s.state;
  const incoming = m.s || S.s;
  if (Date.now() < playStateLockUntil) {
    incoming.state = S.s.state;
  }
  S.s = incoming;
  if (Date.now() < trackLockUntil && S.tr) {
    if (m.tr && (m.tr.id === S.tr.id || m.tr.n === S.tr.n)) {
      trackLockUntil = 0;
      S.tr = m.tr;
    }
  } else {
    S.tr = m.tr;
  }
  S.q = m.q;
  const key = tkeyOf(S.tr) || '';
  if (key !== lastTrackKey) { lastTrackKey = key; onTrackChange(); }
  renderPlayer();
  if (prevState !== S.s.state) renderPlaybackState();
  renderQueue();
  markPlayingRows();
  if (eqState) {
    eqState.enabled = !!S.s.eq;
    eqState.autoEQ = !!S.s.autoEQ;
    if (S.s.eqProfile) eqState.preset = S.s.eqProfile;
    if (S.s.eqProfileName) eqState.profileName = S.s.eqProfileName;
    if (S.s.eqReason !== undefined) eqState.autoReason = S.s.eqReason;
    if (!$('#view-eq').hidden) renderEQ();
  }
}

function onTrackChange() {
  const t = S.tr;
  $('#mininote').classList.toggle('show', !t);
  if (!t) {
    $('#npart').src = ''; $('#miniart').src = ''; $('#npbg').style.backgroundImage = '';
    updateMediaSession(null);
    return;
  }
  const url = artURL(t.pl, t.id, 600);
  const img = new Image();
  img.onload = () => { $('#npbg').style.backgroundImage = `url("${url}")`; };
  img.src = url;
  const art = $('#npart'); resetImg(art); art.src = url;
  const mini = $('#miniart'); resetImg(mini); mini.src = artURL(t.pl, t.id, 96);
  updateMediaSession(t);
}

function updateMediaSession(t) {
  if (!('mediaSession' in navigator)) return;
  try {
    if (t) {
      navigator.mediaSession.metadata = new MediaMetadata({
        title: t.n, artist: t.a, album: t.al,
        artwork: [{ src: artURL(t.pl, t.id, 600), sizes: '600x600', type: 'image/jpeg' }],
      });
    }
    navigator.mediaSession.playbackState = S.s.state === 'playing' ? 'playing' : (S.s.state === 'paused' ? 'paused' : 'none');
    if (t && t.d > 0 && navigator.mediaSession.setPositionState) {
      navigator.mediaSession.setPositionState({
        duration: Math.max(0.1, t.d),
        playbackRate: S.s.state === 'playing' ? 1 : 0,
        position: Math.max(0, Math.min(t.d, S.s.pos || 0))
      });
    }
    navigator.mediaSession.setActionHandler('play', () => control('play'));
    navigator.mediaSession.setActionHandler('pause', () => control('pause'));
    navigator.mediaSession.setActionHandler('previoustrack', () => control('previous'));
    navigator.mediaSession.setActionHandler('nexttrack', () => control('next'));
    navigator.mediaSession.setActionHandler('seekto', e => { if (e.seekTime != null) control('seek', e.seekTime); });
  } catch {}
}

/* ============ Player Rendering ============ */
let localPosTimer = null;
let lastTitleSig = '';
let seekLockUntil = 0;
let volLockUntil = 0;

function ensurePosTimer() {
  if (localPosTimer) return;
  localPosTimer = setInterval(() => {
    if (scrubbing) return;
    if (S.s.state === 'playing' && S.tr) S.s.pos = Math.min(S.s.pos + 0.25, S.tr.d + 1);
    renderSeek();
  }, 250);
}

function renderPlayer() {
  const t = S.tr, s = S.s;
  $('#minibar').hidden = false;
  $('#minititle').textContent = t ? t.n : (s.connected ? 'Not Playing' : 'Music not running');
  $('#minisub').textContent = t ? t.a : 'Tap to open player';

  const npName = $('#npname');
  const titleText = t ? t.n : '—';
  const titleSig = `${t ? t.id : ''}|${titleText}`;
  if (titleSig !== lastTitleSig) {
    lastTitleSig = titleSig;
    npName.innerHTML = `<span>${esc(titleText)}</span>`;
    npName.classList.remove('marquee');
    requestAnimationFrame(() => {
      if (npName.scrollWidth > npName.clientWidth + 6) {
        npName.innerHTML = `<span>${esc(titleText)} &nbsp;&nbsp;&nbsp;&nbsp; ${esc(titleText)}</span>`;
        npName.classList.add('marquee');
      }
    });
  }
  const npSub = $('#npsub');
  npSub.textContent = t ? `${t.a} — ${t.al}` : '';
  npSub.classList.toggle('clickable', !!t);
  $('#npartph').style.display = 'flex';

  const eqPill = $('#npeqpill');
  if (s.eq && s.eqProfileName) {
    eqPill.hidden = false;
    eqPill.textContent = (s.autoEQ ? 'Auto-EQ · ' : 'EQ · ') + s.eqProfileName;
  } else {
    eqPill.hidden = true;
  }

  renderPlaybackState();

  $('#qshuffle').classList.toggle('on', !!s.shuffle);
  $('#qrepeat').classList.toggle('on', s.repeat !== 'off');
  $('#nprepeat1').style.display = s.repeat === 'one' ? 'block' : 'none';

  const favBtn = $('#npfav');
  favBtn.innerHTML = IC.heart(!!t?.fav);
  favBtn.classList.toggle('on', !!t?.fav);
  favBtn.style.visibility = t ? 'visible' : 'hidden';
  $('#npmute').innerHTML = IC.speaker(s.mute || s.vol === 0);
  $('#npmute').classList.toggle('muted', !!s.mute);

  const vol = $('#npvol');
  if (!held(vol) && Date.now() > volLockUntil) {
    vol.value = s.mute ? 0 : s.vol;
    setFill(vol);
    volGL?.sync();
  }

  ensurePosTimer();
  renderSeek();
  syncAutoMixUI();
  updateMediaSession(t);
}

function renderPlaybackState() {
  const playing = S.s.state === 'playing';
  $('#npart')?.closest('.np-artwrap')?.classList.toggle('paused', !playing);
  $('#npppicon').innerHTML = playing
    ? '<path d="M6.5 5h3.8v14H6.5zM13.7 5h3.8v14h-3.8z" fill="currentColor"/>'
    : '<path d="M8 5.2v13.6L19 12z" fill="currentColor"/>';
  $('#minipp').innerHTML = playing
    ? '<svg viewBox="0 0 24 24"><path d="M6 4h4v16H6zM14 4h4v16h-4z" fill="currentColor"/></svg>'
    : '<svg viewBox="0 0 24 24"><path d="M7 4.5v15l13-7.5z" fill="currentColor"/></svg>';
  markPlayingRows();
}

const dragging = new Set();
document.addEventListener('pointerdown', e => {
  if (e.target.type === 'range') {
    dragging.add(e.target);
    if (e.target.id === 'npseek' && seekGL) seekGL.dragging = true;
    if (e.target.id === 'npvol' && volGL) volGL.dragging = true;
  }
}, true);
const releaseDrag = e => {
  dragging.delete(e.target);
  if (e.target.id === 'npseek' && seekGL) seekGL.dragging = false;
  if (e.target.id === 'npvol' && volGL) volGL.dragging = false;
};
document.addEventListener('pointerup', releaseDrag, true);
document.addEventListener('pointercancel', releaseDrag, true);
const held = el => dragging.has(el) || document.activeElement === el;

function renderSeek() {
  const t = S.tr, pos = Math.min(S.s.pos, t ? t.d : 0);
  const sl = $('#npseek');
  if (t) {
    const frac = t.d ? Math.min(1, pos / t.d) : 0;
    const showFull = t.d > 0 && (t.d - pos) <= 0.8;
    if (!held(sl) && Date.now() > seekLockUntil) {
      sl.value = showFull ? 1000 : frac * 1000;
      setFill(sl);
      seekGL?.sync();
    }
    $('#npelapsed').textContent = fmtT(showFull ? t.d : pos);
    $('#npremain').textContent = '-' + fmtT(Math.max(0, showFull ? 0 : t.d - pos));
  } else {
    sl.value = 0; setFill(sl); seekGL?.sync();
    $('#npelapsed').textContent = '0:00'; $('#npremain').textContent = '-0:00';
  }
}

function setFill(sl) {
  const min = Number(sl.min) || 0, max = Number(sl.max) || 100;
  const pct = max > min ? (sl.value - min) / (max - min) * 100 : 0;
  sl.style.setProperty('--attr-min', min);
  sl.style.setProperty('--attr-max', max);
  sl.style.setProperty('--control-value', sl.value);
  sl.style.setProperty('--fill', pct + '%');
}
document.addEventListener('input', e => {
  if (e.target.type !== 'range') return;
  setFill(e.target);
  if (e.target.id === 'npseek') seekGL?.sync();
  if (e.target.id === 'npvol') volGL?.sync();
});

/* ============ Up Next & Drag-to-Reorder ============ */
let lastQueueSig = '';
let queueDragging = false;
function renderQueue(force = false) {
  if (queueDragging && !force) return;
  const q = S.q, list = $('#npqueue'), src = $('#qsource');
  const curKey = tkeyOf(S.tr) || '';
  const qSig = `${curKey}|${q?.active ? 1 : 0}|${q?.index ?? -1}|${q?.label || ''}|${(q?.ids || []).slice(0, 65).join(',')}`;
  if (!force && qSig === lastQueueSig) return;
  lastQueueSig = qSig;

  let html = '';
  if (curKey && S.tr) {
    html += `<div class="q-sec">Now Playing</div>
      <div class="row qrow cur" data-key="${esc(curKey)}">
      <img loading="lazy" decoding="async" src="${artURL(S.tr.pl, S.tr.id, 96)}" alt="">
      <div class="rmeta"><div class="rt playing">${esc(S.tr.n)}</div><div class="rs">${esc(S.tr.a)} — ${esc(S.tr.al)}</div></div>
      ${IC.eqbars}</div>`;
  }
  if (q && q.active && q.ids.length) {
    src.textContent = q.label ? `Playing from ${q.label}` : '';
    const start = Math.max(0, q.index);
    const up = q.ids.slice(start, start + 60);
    const nextRows = [];
    up.forEach((k, offset) => {
      const qIdx = start + offset;
      if (qIdx === q.index) return;
      const m = meta(k);
      const isCat = k.startsWith('cat|');
      const [pl, id] = k.split('|');
      const imgSrc = isCat ? esc(m?.art || '') : artURL(pl, id, 96);
      const title = m ? m.n : '…';
      const sub = m ? `${m.a}${m.al ? ' — ' + m.al : ''}` : '';
      nextRows.push(`<div class="row qrow" data-key="${esc(k)}" data-qidx="${qIdx}" data-inq="1">
        ${imgSrc ? `<img loading="lazy" decoding="async" src="${imgSrc}" alt="">` : THUMB}
        <div class="rmeta"><div class="rt">${esc(title)}</div><div class="rs">${esc(sub)}</div></div>
        <span class="grip" aria-label="Reorder">${IC.grip}</span></div>`);
    });
    if (nextRows.length) {
      html += `<div class="q-sec-row"><div class="q-sec">Playing Next</div><button type="button" class="q-clear-btn" id="qclear">Clear</button></div>` + nextRows.join('');
    }
  } else if (!curKey) {
    src.textContent = '';
    html = `<div class="q-hint">Start a song, album, or playlist — your queue appears here.</div>`;
  }
  list.innerHTML = html;
  const clearBtn = $('#qclear');
  if (clearBtn) {
    clearBtn.onclick = e => {
      e.stopPropagation();
      if (S.q && S.tr) {
        S.q = { ...S.q, ids: [curKey], index: 0, active: true };
      } else {
        S.q = null;
      }
      renderQueue(true);
      api('/api/queue/clear', { method: 'POST' }).catch(() => toast('Could not clear queue'));
      toast('Queue cleared');
    };
  }
  list.querySelectorAll('.row').forEach(r => r.onclick = e => {
    if (e.target.closest('.more, .grip') || r.classList.contains('cur')) return;
    playKey(r.dataset.key, q ? q.ids : [r.dataset.key], q ? q.label : '');
  });
  bindQueueDrag(list);
  markPlayingRows(true);
}

function bindQueueDrag(list) {
  list.querySelectorAll('.grip').forEach(grip => {
    grip.addEventListener('pointerdown', e => {
      e.preventDefault(); e.stopPropagation();
      const row = grip.closest('.qrow');
      if (!row) return;
      queueDragging = true;
      const qScroll = $('#qscroll');
      if (qScroll) qScroll.style.overflowY = 'hidden';
      const fromIdx = Number(row.dataset.qidx);
      const rows = [...list.querySelectorAll('.qrow[data-qidx]')];
      row.classList.add('dragging-row');
      const startY = e.clientY;
      let targetIdx = fromIdx;

      const clearDropMarks = () => rows.forEach(r => r.classList.remove('drop-before', 'drop-after'));

      const onMove = ev => {
        const dy = ev.clientY - startY;
        row.style.transform = `translateY(${dy}px)`;
        row.style.zIndex = '5';
        const rRect = row.getBoundingClientRect();
        const midY = rRect.top + rRect.height / 2;
        clearDropMarks();
        targetIdx = fromIdx;
        for (const other of rows) {
          if (other === row) continue;
          const oRect = other.getBoundingClientRect();
          if (midY > oRect.top && midY < oRect.bottom) {
            targetIdx = Number(other.dataset.qidx);
            other.classList.add(targetIdx < fromIdx ? 'drop-before' : 'drop-after');
            break;
          }
        }
      };
      const onUp = () => {
        window.removeEventListener('pointermove', onMove);
        window.removeEventListener('pointerup', onUp);
        window.removeEventListener('pointercancel', onUp);
        queueDragging = false;
        if (qScroll) qScroll.style.overflowY = '';
        clearDropMarks();
        row.classList.remove('dragging-row');
        row.style.transform = '';
        row.style.zIndex = '';
        if (targetIdx !== fromIdx && S.q?.ids) {
          const [moved] = S.q.ids.splice(fromIdx, 1);
          if (moved !== undefined) {
            S.q.ids.splice(targetIdx, 0, moved);
            renderQueue(true);
          }
          api('/api/queue/reorder', { method: 'POST', body: JSON.stringify({ from: fromIdx, to: targetIdx }) })
            .catch(() => toast('Reorder failed'));
        }
      };
      window.addEventListener('pointermove', onMove);
      window.addEventListener('pointerup', onUp);
      window.addEventListener('pointercancel', onUp);
    });
  });
}

let lastCurMarkSig = '';
function markPlayingRows(force = false) {
  const curID = S.tr?.id || '';
  const playing = S.s.state === 'playing';
  const sig = `${curID}|${playing ? 1 : 0}`;
  if (!force && sig === lastCurMarkSig) return;
  lastCurMarkSig = sig;
  $$('.row[data-key]').forEach(r => {
    const k = r.dataset.key;
    const cur_row = !!curID && (k.split('|')[1] === curID);
    r.querySelector('.rt')?.classList.toggle('playing', cur_row);
    r.classList.toggle('is-cur', cur_row);
    const bars = r.querySelector('.eqbars');
    if (bars) {
      bars.classList.toggle('on', cur_row);
      bars.classList.toggle('live', cur_row && playing);
    }
  });
}

/* ============ Controls ============ */
const control = (action, value, key) =>
  api('/api/control', { method: 'POST', body: JSON.stringify({ action, value, key }) })
    .catch(() => toast('Control failed'));

const playKey = (key, ids, label, catalog = null) => {
  const m = meta(key);
  if (m) {
    const [pl, id] = key.split('|');
    S.tr = { id, pl, n: m.n, a: m.a || '', al: m.al || '', aa: m.aa || '', d: m.d || 0, g: m.g || '', fav: false };
    S.s.state = 'playing';
    S.s.pos = 0;
    playStateLockUntil = Date.now() + 2000;
    trackLockUntil = Date.now() + 4500;
    lastTrackKey = key;
    onTrackChange();
    renderPlayer();
    $('#minisub').textContent = `${m.a || ''} · Starting…`;
  }
  return api('/api/play', { method: 'POST', body: JSON.stringify({ key, ids, label, catalog }) })
    .catch(() => { trackLockUntil = 0; playStateLockUntil = 0; renderPlayer(); toast('Play failed'); });
};

function togglePlaypause() {
  playStateLockUntil = Date.now() + 1100;
  S.s.state = S.s.state === 'playing' ? 'paused' : 'playing';
  renderPlaybackState();
  control('playpause');
}
$('#minipp').onclick = e => { e.stopPropagation(); togglePlaypause(); };
$('#mininext').onclick = e => { e.stopPropagation(); control('next'); };
$('#npfav').onclick = () => {
  if (!S.tr) return;
  S.tr.fav = !S.tr.fav;
  $('#npfav').innerHTML = IC.heart(S.tr.fav);
  $('#npfav').classList.toggle('on', S.tr.fav);
  control('favorite', S.tr.fav ? 1 : 0);
};
$('#npmute').onclick = () => {
  S.s.mute = !S.s.mute;
  $('#npmute').innerHTML = IC.speaker(S.s.mute);
  $('#npmute').classList.toggle('muted', S.s.mute);
  control('mute', S.s.mute ? 1 : 0);
};
$('#minibar').onclick = () => $('#npsheet').classList.add('open');
$('#npcollapse').onclick = () => $('#npsheet').classList.remove('open');
$('#nppp').onclick = togglePlaypause;
$('#npnext').onclick = () => control('next');
$('#npprev').onclick = () => control('previous');
$('#npsub').onclick = () => {
  if (!S.tr) return;
  const alNorm = normStr(S.tr.al);
  const aaNorm = normStr(S.tr.aa || S.tr.a);
  const albumHit = groupAlbums('all').find(a => normStr(a.al) === alNorm && (!aaNorm || normStr(a.aa) === aaNorm))
    || groupAlbums('all').find(a => normStr(a.al) === alNorm);
  const artistHit = !albumHit ? groupArtists('all').find(ar => normStr(ar.n) === aaNorm) : null;
  if (!albumHit && !artistHit) return;
  $('#npsheet').classList.remove('open');
  switchTab('library');
  if (albumHit) openAlbum(albumHit);
  else openArtist(artistHit);
};
$('#npmore').onclick = () => { if (S.tr) openSheet({ dataset: { key: tkeyOf(S.tr) } }); };
$('#npeq').onclick = () => { $('#npsheet').classList.remove('open'); switchTab('eq'); };
$('#npeqpill').onclick = () => { $('#npsheet').classList.remove('open'); switchTab('eq'); };
$('#npqbtn').onclick = () => { $('#qsheet').hidden = false; requestAnimationFrame(() => $('#qsheet').classList.add('open')); };
$('#qback').onclick = () => closeQueue();
$('#qshuffle').onclick = () => {
  S.s.shuffle = !S.s.shuffle;
  $('#qshuffle').classList.toggle('on', S.s.shuffle);
  control('shuffle', S.s.shuffle ? 1 : 0);
};
$('#qrepeat').onclick = () => {
  S.s.repeat = { off: 'all', all: 'one', one: 'off' }[S.s.repeat] ?? 'off';
  $('#qrepeat').classList.toggle('on', S.s.repeat !== 'off');
  $('#nprepeat1').style.display = S.s.repeat === 'one' ? 'block' : 'none';
  control('repeat', { off: 0, one: 1, all: 2 }[S.s.repeat]);
};
function closeQueue() {
  $('#qsheet').classList.remove('open');
  setTimeout(() => { $('#qsheet').hidden = true; }, 320);
}

let scrubbing = false;
$('#npseek').addEventListener('input', e => {
  scrubbing = true;
  seekLockUntil = Date.now() + 1400;
  if (S.tr) {
    const pos = (e.target.value / 1000) * S.tr.d;
    $('#npelapsed').textContent = fmtT(pos);
    $('#npremain').textContent = '-' + fmtT(Math.max(0, S.tr.d - pos));
  }
});
$('#npseek').addEventListener('change', e => {
  seekLockUntil = Date.now() + 1400;
  if (S.tr) {
    S.s.pos = (e.target.value / 1000) * S.tr.d;
    control('seek', S.s.pos);
    renderSeek();
  }
  setTimeout(() => scrubbing = false, 450);
});
let volT = null;
$('#npvol').addEventListener('input', e => {
  const val = +e.target.value;
  S.s.vol = val;
  S.s.mute = val === 0;
  volLockUntil = Date.now() + 1000;
  $('#npmute').innerHTML = IC.speaker(S.s.mute);
  $('#npmute').classList.toggle('muted', S.s.mute);
  clearTimeout(volT);
  volT = setTimeout(() => control('volume', val), 80);
});

/* ============ Action Sheet ============ */
let sheetRow = null, sheetCat = null, lpT = null;

function openSheet(row) {
  sheetRow = row; sheetCat = null;
  $$('#sheet .sheet-btn').forEach(b => { b.hidden = false; });
  $('#sheetaddlib').hidden = true;
  const key = row.dataset.key;
  const m = meta(key);
  const cur = !!S.tr?.id && key.split('|')[1] === S.tr.id;
  const favd = cur ? !!S.tr?.fav : !!m?.fav;
  $('#sheettitle').textContent = m?.n || 'Track';
  $('#sheetsub').textContent = m ? `${m.a}${m.al ? ' — ' + m.al : ''}` : '';
  $('#sheetfavlab').textContent = favd ? 'Unfavorite' : 'Favorite';
  $('#sheetfavlab').parentElement.dataset.favon = favd ? '1' : '';
  const sa = $('#sheetart');
  sa.innerHTML = '';
  if (m) {
    const [pl, id] = key.split('|');
    const im = new Image();
    im.src = key.startsWith('cat|') ? (m.art || '') : artURL(pl, id, 96);
    sa.appendChild(im);
  } else sa.innerHTML = IC.note;
  $('#sheetremove').hidden = !row.dataset.inq;
  $('#sheet').hidden = false;
  requestAnimationFrame(() => $('#sheet').classList.add('open'));
  navigator.vibrate?.(8);
}

function openCatSheet(t) {
  if (!t) return;
  sheetRow = null; sheetCat = t;
  $('#sheettitle').textContent = t.n || 'Track';
  $('#sheetsub').textContent = t.a ? `${t.a}${t.al ? ' — ' + t.al : ''}` : '';
  const sa = $('#sheetart');
  sa.innerHTML = '';
  if (t.art) { const im = new Image(); im.src = t.art; sa.appendChild(im); }
  else sa.innerHTML = IC.note;
  $$('#sheet .sheet-btn').forEach(b => {
    const act = b.dataset.act;
    b.hidden = !['play', 'next', 'later', 'addlib'].includes(act);
  });
  $('#sheet').hidden = false;
  requestAnimationFrame(() => $('#sheet').classList.add('open'));
  navigator.vibrate?.(8);
}

function closeSheet() {
  $('#sheet').classList.remove('open');
  setTimeout(() => { $('#sheet').hidden = true; }, 260);
  sheetRow = null; sheetCat = null;
}

document.addEventListener('touchstart', e => {
  const r = e.target.closest('.row[data-key], .row[data-cat]');
  clearTimeout(lpT);
  if (r) lpT = setTimeout(() => {
    if (r.dataset.cat !== undefined) openCatSheet(lastCat[+r.dataset.cat]);
    else openSheet(r);
  }, 420);
}, { passive: true });
document.addEventListener('touchmove', () => clearTimeout(lpT), { passive: true });
document.addEventListener('touchend', () => clearTimeout(lpT), { passive: true });
document.addEventListener('contextmenu', e => {
  const r = e.target.closest('.row[data-key], .row[data-cat]');
  if (!r) return;
  e.preventDefault();
  if (r.dataset.cat !== undefined) openCatSheet(lastCat[+r.dataset.cat]);
  else openSheet(r);
});

document.addEventListener('click', e => {
  const b = e.target.closest('.more');
  if (!b) return;
  e.stopPropagation();
  const r = b.closest('.row[data-key], .row[data-cat]');
  if (!r) return;
  if (r.dataset.cat !== undefined) openCatSheet(lastCat[+r.dataset.cat]);
  else openSheet(r);
});

function runCatalogAction(mode, cat, pendingMsg) {
  toast(pendingMsg);
  api('/api/catalog', { method: 'POST', body: JSON.stringify({ mode, track: cat }) })
    .then(res => {
      if (!res.ok) {
        toast(res.error === 'accessibility_required'
          ? 'Grant Accessibility access on your Mac to play or queue catalog tracks'
          : 'Catalog action failed');
      } else if (res.error === 'preview_fallback') {
        toast(mode === 'play' ? 'Playing preview in Music (grant Accessibility for full tracks)' : 'Queued preview');
      } else if (mode === 'add') {
        toast('Added to Library');
      }
    })
    .catch(() => toast('Catalog action failed'));
}

$('#sheetcancel').onclick = closeSheet;
$('#sheet').querySelector('.sheet-scrim').onclick = closeSheet;
$$('#sheet .sheet-btn').forEach(b => b.onclick = () => {
  const row = sheetRow, key = row?.dataset.key, cat = sheetCat;
  const act = b.dataset.act;
  closeSheet();
  if (cat) {
    const mode = act === 'addlib' ? 'add' : act;
    const msg = mode === 'play' ? 'Starting in Music…' : mode === 'next' ? 'Added to Play Next' : mode === 'later' ? 'Added to end of queue' : 'Adding to Library…';
    runCatalogAction(mode, cat, msg);
    return;
  }
  if (!key) return;
  if (act === 'play') { row.onclick ? row.onclick() : playKey(key, [key], ''); return; }
  if (act === 'fav') {
    control('favorite', b.dataset.favon ? 0 : 1, key);
    toast(b.dataset.favon ? 'Unfavorited' : 'Favorited');
    return;
  }
  api('/api/play', { method: 'POST', body: JSON.stringify({ key, mode: act }) }).catch(() => toast('Queue update failed'));
  toast(act === 'next' ? 'Playing next' : act === 'later' ? 'Added to end of queue' : 'Removed');
});

/* Drag-to-dismiss & Artwork Swipe Skip in Now Playing */
(() => {
  const sheet = $('#npsheet');
  const artWrap = $('#npart')?.closest('.np-artwrap');
  let startY = 0, startT = 0, isDrag = false, dy = 0;
  let artSX = 0, artSY = 0, artSwipe = false;
  if (artWrap) {
    artWrap.addEventListener('touchstart', e => {
      artSX = e.touches[0].clientX; artSY = e.touches[0].clientY; artSwipe = true;
    }, { passive: true });
    artWrap.addEventListener('touchend', e => {
      if (!artSwipe) return;
      artSwipe = false;
      const t = e.changedTouches[0];
      if (!t) return;
      const dx = t.clientX - artSX, ady = Math.abs(t.clientY - artSY);
      if (Math.abs(dx) > 54 && Math.abs(dx) > ady * 1.4) {
        control(dx < 0 ? 'next' : 'previous');
      }
    }, { passive: true });
  }
  sheet.addEventListener('touchstart', e => {
    if (e.target.closest('.np-seek,.np-volume,#npqbtn,#npmore,#npfav,#npeq,#npeqpill,#npairplay')) return;
    startY = e.touches[0].clientY; startT = performance.now(); isDrag = true; dy = 0;
    sheet.style.transition = 'none';
  }, { passive: true });
  sheet.addEventListener('touchmove', e => {
    if (!isDrag) return;
    dy = Math.max(0, e.touches[0].clientY - startY);
    sheet.style.transform = `translateY(${dy}px)`;
  }, { passive: true });
  sheet.addEventListener('touchend', () => {
    if (!isDrag) return;
    isDrag = false;
    const elapsed = Math.max(16, performance.now() - startT);
    const vel = dy / elapsed;
    sheet.style.transition = '';
    sheet.style.transform = '';
    if (dy > 95 || (dy > 28 && vel > 0.45)) sheet.classList.remove('open');
  });
})();

/* ============ Morphing Floating Tab Bar & Navigation ============ */
const TABS = ['library', 'search', 'eq', 'settings'];
let activeTab = 'library';
const nav = { cat: null, detail: null };

function positionTabLens(idx, animate = true) {
  const bar = $('#tabbar'), lens = $('#tab-lens');
  const btns = [...bar.querySelectorAll('button')];
  const btn = btns[idx];
  if (!btn || !btn.offsetWidth) return;
  if (!animate) lens.style.transition = 'none';
  lens.style.width = btn.offsetWidth + 'px';
  lens.style.transform = `translateX(${btn.offsetLeft - 4}px)`;
  if (!animate) requestAnimationFrame(() => { lens.style.transition = ''; });
}

(() => {
  const bar = $('#tabbar'), lens = $('#tab-lens');
  const tabBtns = () => [...bar.querySelectorAll('button[data-tab]')];
  let draggingBar = false, startX = 0, lastX = 0, lastT = 0, moved = false, activePointer = null;

  const updateLensDrag = (clientX, vx) => {
    const rect = bar.getBoundingClientRect();
    const lw = lens.offsetWidth || (rect.width / TABS.length);
    const x = Math.max(0, Math.min(rect.width - lw - 8, clientX - rect.left - lw / 2));
    const speed = Math.min(1, Math.abs(vx) * 0.45);
    const sx = (1.08 + speed * 0.14).toFixed(3);
    const sy = (1.24 - speed * 0.08).toFixed(3);
    const sheenX = Math.max(10, Math.min(90, 50 + vx * 20)).toFixed(1);
    bar.style.setProperty('--drag-x', `translateX(${x}px)`);
    bar.style.setProperty('--drag-sx', sx);
    bar.style.setProperty('--drag-sy', sy);
    bar.style.setProperty('--sheen-x', `${sheenX}%`);

    const frac = Math.max(0, Math.min(0.999, (clientX - rect.left) / rect.width));
    const hoverIdx = Math.floor(frac * TABS.length);
    tabBtns().forEach((b, i) => b.classList.toggle('on', i === hoverIdx));
  };

  bar.addEventListener('pointerdown', e => {
    const b = e.target.closest('button[data-tab]');
    if (!b) return;
    draggingBar = true;
    moved = false;
    startX = e.clientX;
    lastX = e.clientX;
    lastT = performance.now();
    activePointer = e.pointerId;
    try { bar.setPointerCapture(activePointer); } catch {}
    bar.classList.add('pressed');
    updateLensDrag(e.clientX, 0);
  });
  bar.addEventListener('pointermove', e => {
    if (!draggingBar) return;
    const now = performance.now();
    const dt = Math.max(8, now - lastT);
    const vx = (e.clientX - lastX) / dt;
    lastX = e.clientX; lastT = now;
    if (Math.abs(e.clientX - startX) > 4) {
      moved = true;
      bar.classList.add('dragging');
    }
    updateLensDrag(e.clientX, vx);
  });
  bar.addEventListener('touchmove', e => {
    if (draggingBar) e.preventDefault();
  }, { passive: false });

  const finishBar = e => {
    if (!draggingBar) return;
    draggingBar = false;
    bar.classList.remove('pressed', 'dragging');
    bar.style.removeProperty('--drag-sx');
    bar.style.removeProperty('--drag-sy');
    const rect = bar.getBoundingClientRect();
    const frac = Math.max(0, Math.min(0.999, (e.clientX - rect.left) / rect.width));
    const idx = Math.floor(frac * TABS.length);
    if (idx >= 0 && TABS[idx]) switchTab(TABS[idx]);
    moved = false;
  };
  bar.addEventListener('pointerup', finishBar);
  bar.addEventListener('pointercancel', finishBar);
  window.addEventListener('resize', () => positionTabLens(TABS.indexOf(activeTab), false));
})();

function showView(el) { $$('.view').forEach(v => v.hidden = true); el.hidden = false; }

function switchTab(name) {
  const reclick = activeTab === name;
  activeTab = name;
  $$('#tabbar button').forEach(b => b.classList.toggle('on', b.dataset.tab === name));
  $$('#sidebar .sb-item').forEach(b => b.classList.toggle('on', b.dataset.nav === name));
  positionTabLens(TABS.indexOf(name), true);

  if (name === 'library') {
    if (reclick) {
      if (nav.detail || nav.cat) {
        nav.detail = null; nav.cat = null;
        showView($('#view-library'));
      } else {
        $('#libscroll')?.scrollTo({ top: 0, behavior: 'smooth' });
      }
      return;
    }
    if (nav.detail) showView($('#view-detail'));
    else if (nav.cat) { showView($('#view-libcat')); renderCat(nav.cat); }
    else showView($('#view-library'));
  } else if (name === 'search') {
    showView($('#view-search'));
    if (reclick) $('#view-search .scroll')?.scrollTo({ top: 0, behavior: 'smooth' });
    else renderRecentSearches();
    setTimeout(() => $('#searchinput').focus(), 40);
  } else if (name === 'eq') {
    showView($('#view-eq'));
    if (reclick) $('#view-eq .scroll')?.scrollTo({ top: 0, behavior: 'smooth' });
    else loadEQ();
  } else if (name === 'settings') {
    showView($('#view-settings'));
    if (reclick) $('#view-settings .scroll')?.scrollTo({ top: 0, behavior: 'smooth' });
    else { renderSettings(); loadDevices(); loadAirPlay($('#airplaysettings')); }
  }
}

$$('#sidebar .sb-item[data-nav]').forEach(b => b.onclick = () => switchTab(b.dataset.nav));
$$('#sidebar .sb-item[data-cat]').forEach(b => b.onclick = () => {
  switchTab('library');
  openCategory(b.dataset.cat);
});

function openCategory(c) {
  nav.cat = c;
  nav.detail = null;
  $('#cattitle').textContent = { playlists: 'Playlists', artists: 'Artists', albums: 'Albums', songs: 'Songs' }[c];
  renderCat(c);
  showView($('#view-libcat'));
}
$('#catback').onclick = () => { nav.cat = null; nav.detail = null; showView($('#view-library')); };

function openDetail(kind, payload) {
  nav.detail = { kind, payload };
  $('#detailbacklabel').textContent = nav.cat
    ? { playlists: 'Playlists', artists: 'Artists', albums: 'Albums', songs: 'Songs' }[nav.cat]
    : 'Library';
  showView($('#view-detail'));
  $('#detailscroll').scrollTop = 0;
}
$('#detailback').onclick = () => {
  nav.detail = null;
  if (nav.cat) showView($('#view-libcat'));
  else showView($('#view-library'));
};

/* ============ Customizable Home Layout ============ */
const DEFAULT_HOME_LAYOUT = [
  { id: 'categories', label: 'Categories (Playlists, Artists, Albums, Songs)', visible: true },
  { id: 'recent', label: 'Recently Added', visible: true },
  { id: 'favorites', label: 'Favorites', visible: true },
  { id: 'quickmix', label: 'Quick Mix', visible: true },
];
let homeLayout = (() => {
  try {
    const saved = JSON.parse(localStorage.getItem('sonoris_home_layout') || 'null');
    if (Array.isArray(saved) && saved.length) {
      const map = new Map(saved.map(x => [x.id, x]));
      return DEFAULT_HOME_LAYOUT.map(d => map.get(d.id) ? { ...d, visible: !!map.get(d.id).visible } : d)
        .sort((a, b) => {
          const ia = saved.findIndex(x => x.id === a.id), ib = saved.findIndex(x => x.id === b.id);
          return (ia < 0 ? 99 : ia) - (ib < 0 ? 99 : ib);
        });
    }
  } catch {}
  return DEFAULT_HOME_LAYOUT.map(x => ({ ...x }));
})();

function saveHomeLayout() {
  localStorage.setItem('sonoris_home_layout', JSON.stringify(homeLayout.map(x => ({ id: x.id, visible: x.visible }))));
  renderHome();
  renderHomeEditor($('#homeeditor'));
  renderHomeEditor($('#homeeditorlist'));
}

function renderHomeEditor(container) {
  if (!container) return;
  container.innerHTML = homeLayout.map((sec, idx) => `
    <div class="he-row" data-idx="${idx}">
      <div class="he-move">
        <button type="button" data-dir="-1" aria-label="Move up" ${idx === 0 ? 'disabled' : ''}>↑</button>
        <button type="button" data-dir="1" aria-label="Move down" ${idx === homeLayout.length - 1 ? 'disabled' : ''}>↓</button>
      </div>
      <span class="he-name">${esc(sec.label)}</span>
      <label class="ui-switch">
        <input type="checkbox" ${sec.visible ? 'checked' : ''} data-sec="${esc(sec.id)}">
        <span class="ui-switch-track"><span class="ui-switch-thumb"></span></span>
      </label>
    </div>`).join('');
  container.querySelectorAll('input[type=checkbox]').forEach(cb => {
    cb.onchange = () => {
      const item = homeLayout.find(x => x.id === cb.dataset.sec);
      if (item) { item.visible = cb.checked; saveHomeLayout(); }
    };
  });
  container.querySelectorAll('.he-move button').forEach(btn => {
    btn.onclick = () => {
      const idx = Number(btn.closest('.he-row').dataset.idx);
      const dir = Number(btn.dataset.dir);
      const next = idx + dir;
      if (next < 0 || next >= homeLayout.length) return;
      const [moved] = homeLayout.splice(idx, 1);
      homeLayout.splice(next, 0, moved);
      saveHomeLayout();
    };
  });
}

const homeDialog = $('#homemodal');
$('#libedit').onclick = () => {
  renderHomeEditor($('#homeeditor'));
  homeDialog.showModal();
};
$('#homedone').onclick = () => homeDialog.close();
if (!('closedBy' in HTMLDialogElement.prototype)) {
  homeDialog.addEventListener('click', e => {
    if (e.target !== homeDialog) return;
    const r = homeDialog.getBoundingClientRect();
    if (e.clientY < r.top || e.clientY > r.bottom || e.clientX < r.left || e.clientX > r.right) {
      homeDialog.close();
    }
  });
}

/* ============ Library ============ */
async function loadLibrary(force = false) {
  if (!lib.loaded) {
    try {
      const cached = JSON.parse(localStorage.getItem('sonoris_lib_v1') || 'null');
      if (cached && cached.tracks) {
        lib.tracks = cached.tracks; lib.library = cached.library || []; lib.playlists = cached.playlists || [];
        lib.loaded = true;
        buildLibIndex();
        renderHome();
      } else {
        renderSkeleton();
      }
    } catch { renderSkeleton(); }
  }
  try {
    const d = await api('/api/library' + (force ? '?r=1' : ''));
    lib.tracks = d.tracks || {}; lib.library = d.library || []; lib.playlists = d.playlists || [];
    lib.loaded = true;
    buildLibIndex();
    try {
      if (Object.keys(lib.tracks).length < 4000) {
        localStorage.setItem('sonoris_lib_v1', JSON.stringify(d));
      }
    } catch {}
  } catch { if (!lib.loaded) toast('Could not load library'); }
  renderHome();
  if (nav.cat) renderCat(nav.cat);
  if (!$('#view-settings').hidden) renderSettings();
}

$('#librefresh').onclick = () => { toast('Refreshing library…'); loadLibrary(true); };

function renderSkeleton() {
  $('#libsections').innerHTML = `<div class="album-grid">${Array.from({ length: 6 }, () => `
    <div class="album-cell skel"><div class="skel-art"></div>
    <div class="skel-line w70"></div><div class="skel-line w45"></div></div>`).join('')}</div>`;
}

const CATS = [
  { id: 'playlists', label: 'Playlists', ic: IC.catPlaylists },
  { id: 'artists',   label: 'Artists',   ic: IC.catArtists },
  { id: 'albums',    label: 'Albums',    ic: IC.catAlbums },
  { id: 'songs',     label: 'Songs',     ic: IC.catSongs },
];

function dedupedTracks(scope = 'all') {
  const seen = new Set();
  const out = [];
  const hasLib = scope === 'library' && Object.keys(lib.tracks).some(k => k.startsWith('library|'));
  // Prioritize library| keys before playlist keys
  const keys = Object.keys(lib.tracks)
    .filter(k => !hasLib || k.startsWith('library|'))
    .sort((a, b) => (b.startsWith('library|') ? 1 : 0) - (a.startsWith('library|') ? 1 : 0));
  for (const k of keys) {
    const m = lib.tracks[k];
    if (ghost(m)) continue;
    const id = k.split('|')[1];
    if (seen.has(id)) continue;
    seen.add(id);
    out.push(k);
  }
  return out;
}

function playlistArtKeys(p) {
  const seenArt = new Set();
  const keys = [];
  for (const id of (p?.t || [])) {
    const k = `${p.i}|${id}`;
    const m = lib.tracks[k] || lib.tracks['library|' + id];
    if (!m) continue;
    const sig = normStr(m.al) ? `${normStr(m.al)}|${normStr(m.c ? 'va' : (m.aa || m.a))}` : id;
    if (seenArt.has(sig)) continue;
    seenArt.add(sig);
    keys.push(k);
    if (keys.length === 4) break;
  }
  return keys;
}

function refreshQuickMixKeys() {
  const all = dedupedTracks('all');
  quickMixKeys = all.slice().sort(() => 0.5 - Math.random()).slice(0, 10);
}

function renderHome() {
  const hasTracks = Object.keys(lib.tracks).length > 0;
  $('#lib-empty').hidden = !(lib.loaded && !hasTracks);
  if (!lib.loaded && !hasTracks) return;

  const container = $('#libsections');
  let html = '';

  const recentAlbums = groupAlbums('library').filter(a => a.da > 0).sort((x, y) => y.da - x.da).slice(0, 8);
  if (!quickMixKeys.length || !quickMixKeys.some(k => lib.tracks[k])) refreshQuickMixKeys();
  const quickMix = quickMixKeys.filter(k => lib.tracks[k]);

  for (const sec of homeLayout) {
    if (!sec.visible) continue;
    if (sec.id === 'categories') {
      html += `<div class="catlist">` + CATS.map(c => `
        <div class="catrow" data-c="${c.id}">
          <span class="catic">${c.ic}</span>
          <span class="catlab">${c.label}</span>
          <span class="rchev">${IC.chev}</span>
        </div>`).join('') + `</div>`;
    } else if (sec.id === 'recent' && recentAlbums.length) {
      html += `<div class="sechead">Recently Added</div><div class="album-grid" id="lib-recent">`
        + recentAlbums.map((a, i) => albumCell(a, i)).join('') + `</div>`;
    } else if (sec.id === 'favorites') {
      const favPlaylist = lib.playlists.find(p => p.n.toLowerCase().includes('favorite'));
      const favKeys = favPlaylist ? favPlaylist.t.slice(0, 12).map(id => `${favPlaylist.i}|${id}`) : [];
      if (favKeys.length) {
        html += `<div class="sechead">Favorites <button class="glass-pill-btn sm" id="playallfav">Play</button></div>
          <div class="h-strip" id="lib-favstrip">` + favKeys.map(k => {
            const m = lib.tracks[k]; if (!m) return '';
            const [pl, id] = k.split('|');
            return `<div class="h-card" data-key="${esc(k)}">
              <img loading="lazy" decoding="async" src="${artURL(pl, id, 300)}" alt="">
              <div class="at">${esc(m.n)}</div><div class="aa">${esc(m.a)}</div></div>`;
          }).join('') + `</div>`;
      }
    } else if (sec.id === 'quickmix' && quickMix.length) {
      html += `<div class="sechead">Quick Mix <button class="glass-pill-btn sm" id="playquickmix">Shuffle</button></div>
        <div class="rows grouped-card" id="lib-quickmix">` + quickMix.slice(0, 5).map(k => songRow(k)).join('') + `</div>`;
    }
  }

  container.innerHTML = html;
  container.querySelectorAll('.catrow').forEach(r => r.onclick = () => openCategory(r.dataset.c));
  const recentGrid = $('#lib-recent');
  if (recentGrid) bindAlbumCells(recentGrid, recentAlbums);

  const favStrip = $('#lib-favstrip');
  if (favStrip) {
    const keys = [...favStrip.querySelectorAll('.h-card')].map(c => c.dataset.key);
    favStrip.querySelectorAll('.h-card').forEach(c => c.onclick = () => playKey(c.dataset.key, keys, 'Favorites'));
    const pbtn = $('#playallfav');
    if (pbtn) pbtn.onclick = () => keys.length && playKey(keys[0], keys, 'Favorites');
  }
  const qm = $('#lib-quickmix');
  if (qm) {
    const keys = [...qm.querySelectorAll('.row')].map(r => r.dataset.key);
    qm.querySelectorAll('.row').forEach(r => r.onclick = e => {
      if (e.target.closest('.more')) return;
      playKey(r.dataset.key, keys, 'Quick Mix');
    });
    const qbtn = $('#playquickmix');
    if (qbtn) qbtn.onclick = () => keys.length && playKey(keys[0], keys, 'Quick Mix');
  }
  markPlayingRows(true);
}

function groupAlbums(scope = libScope) {
  const map = new Map();
  for (const k of dedupedTracks(scope)) {
    const m = lib.tracks[k]; if (ghost(m)) continue;
    const single = !m.al;
    const artistLabel = m.c ? 'Various Artists' : (m.aa || m.a || 'Unknown Artist');
    const ak = single
      ? `single|${normStr(m.n)}|${normStr(artistLabel)}`
      : `${normStr(m.al)}|${normStr(artistLabel)}`;
    if (!map.has(ak)) map.set(ak, { al: single ? (m.n || 'Unknown') : m.al, aa: artistLabel, y: m.y, da: 0, keys: [], seen: new Set() });
    const cell = map.get(ak), id = k.split('|')[1];
    if (m.da > cell.da) cell.da = m.da;
    if (!cell.seen.has(id)) { cell.seen.add(id); cell.keys.push(k); }
  }
  return [...map.values()].sort((x, y) => (x.aa || '').localeCompare(y.aa || '') || (x.y - y.y));
}

function groupArtists(scope = libScope) {
  const map = new Map();
  const seenPerArtist = new Map();
  for (const k of dedupedTracks(scope)) {
    const m = lib.tracks[k]; if (ghost(m)) continue;
    const name = m.aa || m.a;
    if (!name) continue;
    const nk = normStr(name) || name.toLowerCase();
    const id = k.split('|')[1];
    if (!map.has(nk)) { map.set(nk, { n: name, keys: [] }); seenPerArtist.set(nk, new Set()); }
    if (!seenPerArtist.get(nk).has(id)) {
      seenPerArtist.get(nk).add(id);
      map.get(nk).keys.push(k);
    }
  }
  return [...map.values()].sort((a, b) => a.n.localeCompare(b.n));
}

function albumCell(a, i) {
  const first = a.keys.find(k => k.startsWith('library|')) || a.keys[0];
  const [pl, id] = first.split('|');
  return `<div class="album-cell" data-i="${i}">
    <img loading="lazy" decoding="async" src="${artURL(pl, id, 300)}" alt="">
    <div class="at">${esc(a.al)}</div><div class="aa">${esc(a.aa)}</div></div>`;
}
function bindAlbumCells(el, albums) {
  el.querySelectorAll('.album-cell').forEach(c => c.onclick = () => openAlbum(albums[+c.dataset.i]));
}

function scopeHeaderHTML(countLabel) {
  return `<div class="scope-wrap">
    <span class="secsub">${esc(countLabel)}</span>
    <div class="seg scope-seg" role="group" aria-label="Library scope">
      <div class="seg-thumb"></div>
      <button type="button" data-scope="library">Library</button>
      <button type="button" data-scope="all">All + Playlists</button>
    </div>
  </div>`;
}

function bindScopeToggle(el, c) {
  const seg = el.querySelector('.scope-seg');
  if (!seg) return;
  requestAnimationFrame(() => syncSeg(seg, libScope, 'scope'));
  seg.addEventListener('click', e => {
    const b = e.target.closest('button[data-scope]');
    if (!b || b.dataset.scope === libScope) return;
    libScope = b.dataset.scope;
    localStorage.setItem('sonoris_lib_scope', libScope);
    renderCat(c);
  });
}

function renderCat(c) {
  const el = $('#catcontent');
  if (c === 'playlists') {
    el.innerHTML = `<div class="rows grouped-card">` + lib.playlists.map((p, i) => {
      const mKeys = playlistArtKeys(p);
      let art = THUMB;
      if (p.ca) {
        art = `<img loading="lazy" decoding="async" src="${artURL(p.i, '__playlist__', 96)}" alt="">`;
      } else if (mKeys.length >= 4) {
        art = `<span class="mosaic">` + mKeys.map(mk => {
          const [pl, id] = mk.split('|');
          return `<img loading="lazy" decoding="async" src="${artURL(pl, id, 96)}" alt="">`;
        }).join('') + `</span>`;
      } else if (p.t[0]) {
        art = `<img loading="lazy" decoding="async" src="${artURL(p.i, p.t[0], 96)}" alt="">`;
      }
      const badge = p.s ? `<span class="pl-badge">Smart</span>` : '';
      return `<div class="row" data-i="${i}">${art}
        <div class="rmeta"><div class="rt">${esc((p.n || '').replace(/[\u200B-\u200D\uFEFF]/g, '').trim() || 'Playlist')}${badge}</div><div class="rs">${plural(p.t.length, 'song')}</div></div>
        <div class="rchev">${IC.chev}</div></div>`;
    }).join('') + `</div>`;
    el.querySelectorAll('.row').forEach(r => r.onclick = () => openPlaylist(lib.playlists[+r.dataset.i]));
  } else if (c === 'artists') {
    const artists = groupArtists(libScope);
    el.innerHTML = scopeHeaderHTML(plural(artists.length, 'artist')) + `<div class="rows grouped-card">` + artists.map((a, i) => {
      const [pl, id] = a.keys[0].split('|');
      return `<div class="row" data-i="${i}">
        <img loading="lazy" decoding="async" src="${artURL(pl, id, 96)}" alt="">
        <div class="rmeta"><div class="rt">${esc(a.n)}</div><div class="rs">${plural(a.keys.length, 'song')}</div></div>
        <div class="rchev">${IC.chev}</div></div>`;
    }).join('') + `</div>`;
    bindScopeToggle(el, c);
    el.querySelectorAll('.row').forEach(r => r.onclick = () => openArtist(artists[+r.dataset.i]));
  } else if (c === 'albums') {
    const albums = groupAlbums(libScope);
    el.innerHTML = scopeHeaderHTML(plural(albums.length, 'album')) + `<div class="album-grid">` + albums.map((a, i) => albumCell(a, i)).join('') + `</div>`;
    bindScopeToggle(el, c);
    bindAlbumCells(el, albums);
  } else {
    const keys = dedupedTracks(libScope).sort((x, y) => (lib.tracks[x]?.n || '').localeCompare(lib.tracks[y]?.n || ''));
    el.innerHTML = scopeHeaderHTML(plural(keys.length, 'Song')) + `<div class="rows grouped-card">` +
      keys.map(k => songRow(k)).join('') + `</div>`;
    bindScopeToggle(el, c);
    el.querySelectorAll('.row[data-key]').forEach(r => r.onclick = e => {
      if (e.target.closest('.more')) return;
      playKey(r.dataset.key, keys, 'Songs');
    });
  }
  markPlayingRows(true);
}

function songRow(k, extra = '') {
  const m = lib.tracks[k]; if (!m) return '';
  const [pl, id] = k.split('|');
  return `<div class="row" data-key="${esc(k)}" ${extra}>
    <img loading="lazy" decoding="async" src="${artURL(pl, id, 96)}" alt="">
    <div class="rmeta"><div class="rt">${esc(m.n)}</div><div class="rs">${esc(m.a)}${m.al ? ' — ' + esc(m.al) : ''}</div></div>
    <div class="rend">${fmtT(m.d)}${IC.eqbars}</div>${MOREBTN}</div>`;
}

function heroSetup(title, sub, cap, artKey, onSubClick = null, mosaicKeys = null) {
  const heroBox = $('.hero-art');
  heroBox.querySelector('.mosaic-hero')?.remove();
  const da = $('#detailart');
  resetImg(da);
  if (mosaicKeys && mosaicKeys.length >= 4) {
    da.style.display = 'none';
    const grid = document.createElement('div');
    grid.className = 'mosaic-hero';
    grid.innerHTML = mosaicKeys.slice(0, 4).map(mk => {
      const [pl, id] = mk.split('|');
      return `<img src="${artURL(pl, id, 300)}" alt="">`;
    }).join('');
    heroBox.insertBefore(grid, da);
  } else if (artKey) {
    const [pl, id] = artKey.split('|'); da.src = artURL(pl, id, 300);
  } else {
    da.src = '';
  }
  $('#detailtitle').textContent = title;
  const subEl = $('#detailsub');
  subEl.textContent = sub;
  subEl.classList.toggle('clickable', !!onSubClick);
  subEl.onclick = onSubClick || null;
  $('#detailcap').textContent = cap;
  $('#detailnavtitle').textContent = title;
}

function totalDurationOf(keys) {
  return keys.reduce((sum, k) => sum + ((lib.tracks[k]?.d) || 0), 0);
}

function openAlbum(a) {
  const tracks = a.keys.slice().sort((x, y) => {
    const A = lib.tracks[x], B = lib.tracks[y];
    return (A?.dn - B?.dn) || (A?.tn - B?.tn);
  });
  const artistObj = groupArtists('all').find(ar => ar.n.toLowerCase() === (a.aa || '').toLowerCase());
  const dur = fmtTotalDur(totalDurationOf(tracks));
  heroSetup(
    a.al,
    a.aa,
    `${a.y ? a.y + ' · ' : ''}${plural(tracks.length, 'song')} · ${dur}`,
    tracks[0],
    artistObj ? () => openArtist(artistObj) : null
  );
  $('#detailplay').onclick = () => playKey(tracks[0], tracks, a.al);
  $('#detailshuffle').onclick = () => { const s = tracks.slice().sort(() => Math.random() - .5); playKey(s[0], s, a.al); };
  renderTrackRows($('#detailbody'), tracks, { numbered: true });
  openDetail('album', a);
}

function openPlaylist(p) {
  const tracks = p.t.map(id => `${p.i}|${id}`);
  const cleanName = (p.n || '').replace(/[\u200B-\u200D\uFEFF]/g, '').trim() || 'Playlist';
  const dur = fmtTotalDur(totalDurationOf(tracks));
  if (p.ca) {
    heroSetup(cleanName, p.s ? 'Smart Playlist' : 'Playlist', `${plural(tracks.length, 'song')} · ${dur}`, `${p.i}|__playlist__`, null, null);
  } else {
    const mKeys = playlistArtKeys(p);
    heroSetup(cleanName, p.s ? 'Smart Playlist' : 'Playlist', `${plural(tracks.length, 'song')} · ${dur}`, tracks[0], null, mKeys);
  }
  $('#detailplay').onclick = () => tracks.length && playKey(tracks[0], tracks, cleanName);
  $('#detailshuffle').onclick = () => { if (!tracks.length) return; const s = tracks.slice().sort(() => Math.random() - .5); playKey(s[0], s, cleanName); };
  renderTrackRows($('#detailbody'), tracks, { numbered: false });
  openDetail('playlist', p);
}

function openArtist(a) {
  const their = new Map();
  for (const k of a.keys) {
    const m = lib.tracks[k]; if (ghost(m)) continue;
    const ak = (m.al || '?') + ' ' + (m.aa || m.a || '?');
    if (!their.has(ak)) their.set(ak, { al: m.al || m.n, aa: m.aa || m.a, y: m.y, keys: [], seen: new Set() });
    const cell = their.get(ak), id = k.split('|')[1];
    if (!cell.seen.has(id)) { cell.seen.add(id); cell.keys.push(k); }
  }
  const albums = [...their.values()].sort((x, y) => (x.y - y.y));
  const songs = a.keys.filter(k => !ghost(lib.tracks[k]));
  heroSetup(a.n, 'Artist', `${plural(albums.length, 'album')} · ${plural(songs.length, 'song')}`, a.keys[0]);
  $('#detailplay').onclick = () => songs.length && playKey(songs[0], songs, a.n);
  $('#detailshuffle').onclick = () => { const s = songs.slice().sort(() => Math.random() - .5); playKey(s[0], s, a.n); };
  $('#detailbody').innerHTML =
    `<div class="sechead">Albums</div><div class="album-grid">${albums.map((al, i) => albumCell(al, i)).join('')}</div>` +
    `<div class="sechead">Songs</div><div class="rows grouped-card">${songs.map(k => songRow(k)).join('')}</div>`;
  const grid = $('#detailbody .album-grid');
  grid.querySelectorAll('.album-cell').forEach(c => c.onclick = () => openAlbum(albums[+c.dataset.i]));
  $('#detailbody .rows').querySelectorAll('.row[data-key]').forEach(r => r.onclick = e => {
    if (e.target.closest('.more')) return;
    playKey(r.dataset.key, songs, a.n);
  });
  openDetail('artist', a);
}

function renderTrackRows(el, keys, { numbered }) {
  el.innerHTML = `<div class="rows grouped-card ${numbered ? 'numbered' : ''}">` + keys.map((k, i) => {
    const m = lib.tracks[k];
    const [pl, id] = k.split('|');
    const left = numbered
      ? `<div class="num">${m ? (m.tn || i + 1) : i + 1}${IC.eqbars}</div>`
      : `<img loading="lazy" decoding="async" src="${artURL(pl, id, 96)}" alt="">`;
    const cls = numbered ? 'row noart' : 'row';
    return `<div class="${cls}" data-key="${esc(k)}">${left}
      <div class="rmeta"><div class="rt">${esc(m ? m.n : '…')}</div>
      ${numbered && m ? `<div class="rs">${esc(m.a)}${m.dn > 1 ? ' · Disc ' + m.dn : ''}</div>` : `<div class="rs">${esc(m ? m.a + ' — ' + m.al : '')}</div>`}</div>
      <div class="rend">${fmtT(m ? m.d : 0)}${numbered ? '' : IC.eqbars}</div>${MOREBTN}</div>`;
  }).join('') + `</div>`;
  el.querySelectorAll('.row').forEach(r => r.onclick = e => {
    if (e.target.closest('.more')) return;
    playKey(r.dataset.key, keys, $('#detailtitle').textContent);
  });
  markPlayingRows(true);
}

/* ============ Search (All Tracks + Apple Music Catalog) ============ */
let searchT = null, catAbort = null, lastCat = [];
let libIdx = new Map(), libNameIdx = new Map();

function normStr(s) {
  return (s || '').toLowerCase()
    .replace(/\(.*?\)|\[.*?\]/g, '')
    .normalize('NFD').replace(/[\u0300-\u036f]/g, '')
    .replace(/&/g, ' and ')
    .replace(/[^\p{L}\p{N} ]/gu, '')
    .replace(/\s+/g, ' ').trim();
}
function normArtist(s) { return normStr(s).replace(/ (feat|ft|featuring|with) .*/, ''); }

function buildLibIndex() {
  libIdx.clear(); libNameIdx.clear();
  for (const k of dedupedTracks()) {
    const m = lib.tracks[k];
    const nk = normStr(m.n) + '|' + normArtist(m.a);
    if (!libIdx.has(nk)) libIdx.set(nk, k);
    const nn = normStr(m.n);
    if (nn) {
      if (!libNameIdx.has(nn)) libNameIdx.set(nn, []);
      libNameIdx.get(nn).push(k);
    }
  }
}

function matchCatalog(t) {
  const nn = normStr(t.n), na = normArtist(t.a);
  const hit = libIdx.get(nn + '|' + na);
  if (hit) return hit;
  for (const k of libNameIdx.get(nn) || []) {
    const ka = normArtist(lib.tracks[k]?.a);
    const artistOK = ka === na || ka.startsWith(na) || na.startsWith(ka);
    const md = lib.tracks[k]?.d, durOK = !t.d || !md || Math.abs(t.d - md) < 4;
    if (artistOK && durOK) return k;
  }
  return null;
}

function loadRecentSearches() {
  try { return JSON.parse(localStorage.getItem('sonoris_recent_searches') || '[]').slice(0, 6); }
  catch { return []; }
}
function saveRecentSearch(q) {
  const clean = (q || '').trim();
  if (clean.length < 2) return;
  const next = [clean, ...loadRecentSearches().filter(x => x.toLowerCase() !== clean.toLowerCase())].slice(0, 6);
  localStorage.setItem('sonoris_recent_searches', JSON.stringify(next));
  renderRecentSearches();
}
function renderRecentSearches() {
  const box = $('#searchrecent');
  if (!box) return;
  const list = loadRecentSearches();
  box.hidden = !list.length;
  box.innerHTML = list.map(q => `<button type="button" class="recent-chip" data-q="${esc(q)}">${esc(q)}</button>`).join('');
  box.querySelectorAll('.recent-chip').forEach(b => {
    b.onclick = () => {
      $('#searchinput').value = b.dataset.q;
      $('#searchcancel').hidden = false;
      $('#searchclear').hidden = false;
      runSearch();
    };
  });
}

$('#searchinput').addEventListener('input', () => {
  const empty = $('#searchinput').value === '';
  $('#searchcancel').hidden = empty;
  $('#searchclear').hidden = empty;
  clearTimeout(searchT);
  searchT = setTimeout(runSearch, 200);
});
$('#searchinput').addEventListener('keydown', e => {
  if (e.key === 'Enter') { saveRecentSearch($('#searchinput').value); runSearch(); }
});
$('#searchinput').addEventListener('focus', () => {
  const empty = $('#searchinput').value === '';
  $('#searchcancel').hidden = empty;
  $('#searchclear').hidden = empty;
  if (empty) renderRecentSearches();
});
$('#searchclear').onclick = () => {
  $('#searchinput').value = '';
  $('#searchclear').hidden = true;
  runSearch();
  $('#searchinput').focus();
};
$('#searchcancel').onclick = () => {
  $('#searchinput').value = '';
  $('#searchcancel').hidden = true;
  $('#searchclear').hidden = true;
  $('#searchinput').blur(); runSearch();
};

async function runSearch() {
  const q = $('#searchinput').value.trim();
  const hint = $('#searchhint'), plWrap = $('#searchplwrap'), plEl = $('#searchpl'),
        artWrap = $('#searchartwrap'), artEl = $('#searchart'),
        albWrap = $('#searchalbwrap'), albEl = $('#searchalb'),
        locWrap = $('#searchlocalwrap'), loc = $('#searchlocal'),
        catw = $('#searchcatwrap'), emptyEl = $('#searchempty'), spin = $('#searchspin');
  if (!q) {
    if (spin) spin.hidden = true;
    hint.hidden = false;
    plWrap.hidden = true; artWrap.hidden = true; albWrap.hidden = true;
    locWrap.hidden = true; catw.hidden = true; emptyEl.hidden = true;
    renderRecentSearches();
    return;
  }
  hint.hidden = true;
  const lq = q.toLowerCase();

  // Playlists
  const plHits = lib.playlists.filter(p => (p.n || '').toLowerCase().includes(lq)).slice(0, 8);
  plWrap.hidden = !plHits.length;
  plEl.innerHTML = plHits.map((p, i) => {
    const cleanName = (p.n || '').replace(/[\u200B-\u200D\uFEFF]/g, '').trim() || 'Playlist';
    const art = p.ca
      ? `<img loading="lazy" decoding="async" src="${artURL(p.i, '__playlist__', 96)}" alt="">`
      : (p.t[0] ? `<img loading="lazy" decoding="async" src="${artURL(p.i, p.t[0], 96)}" alt="">` : THUMB);
    return `<div class="row" data-pl="${i}">${art}<div class="rmeta"><div class="rt">${esc(cleanName)}</div><div class="rs">${plural(p.t.length, 'song')}</div></div><div class="rchev">${IC.chev}</div></div>`;
  }).join('');
  plEl.querySelectorAll('.row').forEach(r => r.onclick = () => {
    saveRecentSearch(q);
    switchTab('library');
    openPlaylist(plHits[+r.dataset.pl]);
  });

  // Artists
  const artHits = groupArtists('all').filter(a => (a.n || '').toLowerCase().includes(lq)).slice(0, 8);
  artWrap.hidden = !artHits.length;
  artEl.innerHTML = artHits.map((a, i) => {
    const [pl, id] = a.keys[0].split('|');
    return `<div class="row" data-art="${i}"><img loading="lazy" decoding="async" src="${artURL(pl, id, 96)}" alt=""><div class="rmeta"><div class="rt">${esc(a.n)}</div><div class="rs">${plural(a.keys.length, 'song')}</div></div><div class="rchev">${IC.chev}</div></div>`;
  }).join('');
  artEl.querySelectorAll('.row').forEach(r => r.onclick = () => {
    saveRecentSearch(q);
    switchTab('library');
    openArtist(artHits[+r.dataset.art]);
  });

  // Albums
  const albHits = groupAlbums('all').filter(a => (a.al + ' ' + a.aa).toLowerCase().includes(lq)).slice(0, 12);
  albWrap.hidden = !albHits.length;
  albEl.innerHTML = albHits.map((a, i) => {
    const first = a.keys.find(k => k.startsWith('library|')) || a.keys[0];
    const [pl, id] = first.split('|');
    return `<div class="h-card" data-alb="${i}"><img loading="lazy" decoding="async" src="${artURL(pl, id, 300)}" alt=""><div class="at">${esc(a.al)}</div><div class="aa">${esc(a.aa)}</div></div>`;
  }).join('');
  albEl.querySelectorAll('.h-card').forEach(c => c.onclick = () => {
    saveRecentSearch(q);
    switchTab('library');
    openAlbum(albHits[+c.dataset.alb]);
  });

  // Songs
  const hits = dedupedTracks().filter(k => {
    const m = lib.tracks[k];
    return (m.n + ' ' + m.a + ' ' + m.al).toLowerCase().includes(lq);
  }).slice(0, 40);

  locWrap.hidden = !hits.length;
  loc.innerHTML = hits.map(k => songRow(k)).join('');
  loc.querySelectorAll('.row').forEach(r => r.onclick = e => {
    if (e.target.closest('.more')) return;
    saveRecentSearch(q);
    playKey(r.dataset.key, hits, '"' + q + '"');
  });
  markPlayingRows(true);

  const anyLocal = plHits.length || artHits.length || albHits.length || hits.length;
  catAbort?.abort();
  if (q.length < 2) {
    if (spin) spin.hidden = true;
    catw.hidden = true;
    emptyEl.hidden = anyLocal > 0;
    return;
  }
  const ac = new AbortController(); catAbort = ac;
  catw.hidden = false;
  if (spin) spin.hidden = false;
  try {
    const res = await api('/api/search?q=' + encodeURIComponent(q), { signal: ac.signal });
    if (ac.signal.aborted) return;
    if (spin) spin.hidden = true;
    catw.hidden = !res.length;
    lastCat = res;
    const catKeys = res.map(t => matchCatalog(t));
    $('#searchcat').innerHTML = res.map((t, i) => {
      const k = catKeys[i];
      if (k) {
        const m = lib.tracks[k], [pl, id] = k.split('|');
        return `<div class="row" data-key="${esc(k)}">
          <img loading="lazy" decoding="async" src="${artURL(pl, id, 96)}" alt="">
          <div class="rmeta"><div class="rt">${esc(m?.n || t.n)}</div><div class="rs">${esc(m?.a || t.a)} — ${esc(m?.al || t.al)}</div></div>
          <div class="rend">${fmtT(m?.d || t.d)}${IC.eqbars}</div>${MOREBTN}</div>`;
      }
      return `<div class="row cat" data-cat="${i}">
        <img loading="lazy" decoding="async" src="${esc(t.art)}" alt="">
        <div class="rmeta"><div class="rt">${esc(t.n)}</div><div class="rs">${esc(t.a)} — ${esc(t.al)}</div></div>
        <div class="rend">${IC.cloud}</div>${MOREBTN}</div>`;
    }).join('');
    $('#searchcat').querySelectorAll('.row').forEach(r => r.onclick = e => {
      if (e.target.closest('.more')) return;
      saveRecentSearch(q);
      if (r.dataset.key) {
        const keys = catKeys.filter(Boolean);
        playKey(r.dataset.key, keys, '"' + q + '"');
      } else {
        const cat = res[+r.dataset.cat];
        if (cat) {
          runCatalogAction('play', cat, 'Playing in Music…');
        }
      }
    });
    emptyEl.hidden = anyLocal > 0 || res.length > 0;
    markPlayingRows(true);
  } catch (err) {
    if (err.name !== 'AbortError') {
      if (spin) spin.hidden = true;
      catw.hidden = true;
      emptyEl.hidden = anyLocal > 0;
    }
  }
}

/* ============ Curated 22-Profile EQ & Smart Auto-EQ ============ */
const BANDS = ['32', '64', '125', '250', '500', '1K', '2K', '4K', '8K', '16K'];
let eqT = null;
function eqPost(obj) {
  clearTimeout(eqT);
  eqT = setTimeout(() => api('/api/eq', { method: 'POST', body: JSON.stringify(obj) }).then(d => { eqState = d; renderEQ(); }).catch(() => {}), 120);
}
async function loadEQ() {
  try { eqState = await api('/api/eq'); renderEQ(); } catch {}
}

function renderEQGraph(bands) {
  const svg = $('#eqgraph');
  if (!svg || !Array.isArray(bands) || bands.length < 10) return;
  const W = 360, H = 110, padX = 18, padY = 14;
  const pts = bands.map((v, i) => {
    const x = padX + (i / 9) * (W - padX * 2);
    const clamped = Math.max(-12, Math.min(12, Number(v) || 0));
    const y = padY + ((12 - clamped) / 24) * (H - padY * 2);
    return [x, y];
  });
  let d = `M ${pts[0][0].toFixed(1)} ${pts[0][1].toFixed(1)}`;
  for (let i = 0; i < pts.length - 1; i++) {
    const p0 = pts[Math.max(0, i - 1)];
    const p1 = pts[i];
    const p2 = pts[i + 1];
    const p3 = pts[Math.min(pts.length - 1, i + 2)];
    const cp1x = p1[0] + (p2[0] - p0[0]) / 6;
    const cp1y = Math.max(4, Math.min(H - 4, p1[1] + (p2[1] - p0[1]) / 6));
    const cp2x = p2[0] - (p3[0] - p1[0]) / 6;
    const cp2y = Math.max(4, Math.min(H - 4, p2[1] - (p3[1] - p1[1]) / 6));
    d += ` C ${cp1x.toFixed(1)} ${cp1y.toFixed(1)}, ${cp2x.toFixed(1)} ${cp2y.toFixed(1)}, ${p2[0].toFixed(1)} ${p2[1].toFixed(1)}`;
  }
  const area = `${d} L ${pts[9][0].toFixed(1)} ${H / 2} L ${pts[0][0].toFixed(1)} ${H / 2} Z`;
  const midY = H / 2;
  svg.innerHTML = `
    <defs>
      <linearGradient id="eqarea" x1="0" y1="0" x2="0" y2="1">
        <stop offset="0%" stop-color="var(--accent)" stop-opacity="0.34"/>
        <stop offset="100%" stop-color="var(--accent)" stop-opacity="0.02"/>
      </linearGradient>
    </defs>
    <line x1="${padX}" y1="${midY}" x2="${W - padX}" y2="${midY}" stroke="currentColor" stroke-opacity="0.16" stroke-dasharray="3 4"/>
    <line x1="${padX}" y1="${padY}" x2="${W - padX}" y2="${padY}" stroke="currentColor" stroke-opacity="0.07"/>
    <line x1="${padX}" y1="${H - padY}" x2="${W - padX}" y2="${H - padY}" stroke="currentColor" stroke-opacity="0.07"/>
    <path d="${area}" fill="url(#eqarea)"/>
    <path d="${d}" fill="none" stroke="var(--accent)" stroke-width="2.5" stroke-linecap="round"/>
    ${pts.map(([x, y]) => `<circle cx="${x.toFixed(1)}" cy="${y.toFixed(1)}" r="3.4" fill="var(--accent)" stroke="var(--bg)" stroke-width="1.4"/>`).join('')}
  `;
}

let lastEQListSig = '';
function renderEQ() {
  if (!eqState) return;
  $('#eqon').checked = !!eqState.enabled;
  $('#autoeqon').checked = !!eqState.autoEQ;
  $('#autoeqreason').textContent = eqState.autoReason || 'Matches EQ curves to genre & track metadata';

  const profiles = eqState.profiles || [];
  const activeProf = profiles.find(p => p.id === eqState.preset);
  $('#eqactivebadge').textContent = activeProf ? activeProf.name : (eqState.profileName || 'Custom');
  $('#eqactivedesc').textContent = activeProf ? activeProf.description : 'Custom 10-band curve';
  $('#eqcount').textContent = profiles.length;

  const cats = ['All', ...new Set(profiles.map(p => p.category))];
  const catsEl = $('#eqcats');
  const filtered = eqCatFilter === 'All' ? profiles : profiles.filter(p => p.category === eqCatFilter);
  const listSig = `${eqCatFilter}|${profiles.map(p => p.id).join(',')}`;
  const pre = $('#eqpresets');

  if (listSig !== lastEQListSig) {
    lastEQListSig = listSig;
    catsEl.innerHTML = cats.map(c => `<button type="button" class="eq-chip ${c === eqCatFilter ? 'on' : ''}" data-cat="${esc(c)}">${esc(c)}</button>`).join('');
    catsEl.querySelectorAll('.eq-chip').forEach(b => b.onclick = () => { eqCatFilter = b.dataset.cat; renderEQ(); });

    pre.innerHTML = filtered.map(p => `
      <div class="row ${p.id === eqState.preset ? 'sel' : ''}" data-p="${esc(p.id)}">
        <div class="rmeta">
          <div class="rt">${esc(p.name)}</div>
          <div class="rs">${esc(p.description)}</div>
          <div class="tag-line">${esc((p.tags || []).slice(0, 4).join(' · '))}</div>
        </div>
        <span class="check">${IC.check}</span>
      </div>`).join('');
    pre.querySelectorAll('.row').forEach(r => r.onclick = () => {
      eqState.preset = r.dataset.p; renderEQ();
      api('/api/eq', { method: 'POST', body: JSON.stringify({ preset: r.dataset.p }) })
        .then(d => { eqState = d; renderEQ(); }).catch(() => toast('EQ update failed'));
    });
  } else {
    pre.querySelectorAll('.row').forEach(r => r.classList.toggle('sel', r.dataset.p === eqState.preset));
  }

  const preamp = $('#eqpreamp');
  if (!held(preamp)) { preamp.value = eqState.preamp; setFill(preamp); }
  $('#eqpreampv').textContent = `${eqState.preamp > 0 ? '+' : ''}${(+eqState.preamp).toFixed(1)} dB`;

  const wrap = $('#eqbands');
  if (!wrap.children.length) {
    wrap.innerHTML = BANDS.map((f, i) => `
      <div class="eq-band">
        <div class="sl"><input type="range" min="-12" max="12" step="0.5" data-b="${i + 1}" aria-label="${f} Hz band"></div>
        <div class="db" id="eqdb${i + 1}">0</div>
        <div class="freq">${f}</div>
      </div>`).join('');
    wrap.querySelectorAll('input').forEach(sl => {
      sl.addEventListener('input', () => {
        const i = +sl.dataset.b;
        const val = +sl.value;
        $(`#eqdb${i}`).textContent = val.toFixed(1);
        if (eqState?.bands) eqState.bands[i - 1] = val;
        renderEQGraph(eqState?.bands || BANDS.map((_, idx) => +$(`#eqbands input[data-b="${idx + 1}"]`).value));
        eqPost({ band: i, value: val });
      });
      sl.addEventListener('dblclick', () => {
        const i = +sl.dataset.b;
        sl.value = 0;
        setFill(sl);
        $(`#eqdb${i}`).textContent = '0.0';
        if (eqState?.bands) eqState.bands[i - 1] = 0;
        renderEQGraph(eqState?.bands || BANDS.map((_, idx) => +$(`#eqbands input[data-b="${idx + 1}"]`).value));
        eqPost({ band: i, value: 0 });
      });
    });
  }
  wrap.querySelectorAll('input').forEach(sl => {
    const i = +sl.dataset.b;
    if (!held(sl)) {
      sl.value = eqState.bands[i - 1] ?? 0;
      $(`#eqdb${i}`).textContent = (+sl.value).toFixed(1);
    }
    setFill(sl);
  });
  renderEQGraph(eqState.bands);
}

$('#eqflatten').onclick = () => {
  api('/api/eq', { method: 'POST', body: JSON.stringify({ action: 'flatten' }) })
    .then(d => { eqState = d; renderEQ(); toast('EQ flattened'); })
    .catch(() => toast('Flatten failed'));
};
$('#eqrematch').onclick = () => {
  api('/api/eq', { method: 'POST', body: JSON.stringify({ action: 'rematch' }) })
    .then(d => { eqState = d; renderEQ(); toast(`Matched: ${d.profileName || d.preset}`); })
    .catch(() => toast('No track playing'));
};

$('#eqon').addEventListener('change', e => {
  const want = e.target.checked;
  if (eqState) eqState.enabled = want;
  api('/api/eq', { method: 'POST', body: JSON.stringify({ enabled: want }) })
    .then(d => {
      eqState = d; renderEQ();
      if (!!d.enabled !== want) toast('Grant Accessibility access on your Mac to toggle EQ power');
    }).catch(() => { e.target.checked = !want; });
});
$('#autoeqon').addEventListener('change', e => {
  const want = e.target.checked;
  api('/api/eq', { method: 'POST', body: JSON.stringify({ autoEQ: want }) })
    .then(d => { eqState = d; renderEQ(); toast(want ? 'Smart Auto-EQ enabled' : 'Smart Auto-EQ off'); })
    .catch(() => { e.target.checked = !want; });
});
$('#eqpreamp').addEventListener('input', e => {
  $('#eqpreampv').textContent = `${(+e.target.value).toFixed(1)} dB`;
  eqPost({ preamp: +e.target.value });
});

/* ============ Settings, Themes & Connected Devices ============ */
function setAccentColor(val, save = true) {
  const hex = normalizeHex(val);
  if (!hex) return false;
  accentPref = hex;
  if (save) localStorage.setItem('sonoris_accent', accentPref);
  applyAppearance();
  return true;
}

function renderSettings() {
  const sw = $('#accentswatches');
  const activeHex = normalizeHex(accentPref) || '#FC3C44';
  sw.innerHTML = ACCENTS.map(a => `<button type="button" class="swatch ${a.hex === activeHex ? 'on' : ''}" data-hex="${a.hex}" style="background:${a.hex}" aria-label="${esc(a.label)}"></button>`).join('');
  sw.querySelectorAll('.swatch').forEach(b => b.onclick = () => setAccentColor(b.dataset.hex));
  syncSeg($('#themeseg'), themePref, 'theme');
  applyAppearance();
  renderHomeEditor($('#homeeditorlist'));
  $('#libstat').textContent = `${plural(dedupedTracks().length, 'song')} · ${plural(lib.playlists.length, 'playlist')}`;
}

$('#accentpicker')?.addEventListener('input', e => setAccentColor(e.target.value));
$('#accentpicker')?.addEventListener('change', e => setAccentColor(e.target.value));
$('#accenthex')?.addEventListener('input', e => {
  const wrap = e.target.closest('.hex-input-wrap');
  const ok = setAccentColor(e.target.value);
  wrap?.classList.toggle('invalid', !ok && e.target.value.trim().length > 0);
});
$('#accenthex')?.addEventListener('keydown', e => {
  if (e.key === 'Enter') { e.preventDefault(); e.target.blur(); }
});
$('#accenthex')?.addEventListener('blur', e => {
  e.target.closest('.hex-input-wrap')?.classList.remove('invalid');
  e.target.value = (normalizeHex(accentPref) || '#FC3C44').slice(1);
});
$('#themeseg').addEventListener('click', e => {
  const b = e.target.closest('button[data-theme]');
  if (!b) return;
  themePref = b.dataset.theme;
  localStorage.setItem('sonoris_theme', themePref);
  applyAppearance();
});
$('#setrefreshlib').onclick = () => { toast('Syncing library…'); loadLibrary(true); };
$('#unpairbtn').onclick = () => {
  localStorage.removeItem('sonoris_key');
  localStorage.removeItem('mr_key');
  KEY = '';
  showAuth('Unpaired. Enter a new PIN or access key to reconnect.');
};

const renameDialog = $('#renamemodal');
let renameTargetId = null;
$('#renamecancel').onclick = () => renameDialog.close();
if (!('closedBy' in HTMLDialogElement.prototype)) {
  renameDialog.addEventListener('click', e => {
    if (e.target !== renameDialog) return;
    const r = renameDialog.getBoundingClientRect();
    if (e.clientY < r.top || e.clientY > r.bottom || e.clientX < r.left || e.clientX > r.right) renameDialog.close();
  });
}
$('#renameform').addEventListener('submit', e => {
  e.preventDefault();
  const next = $('#renameinput').value.trim();
  const id = renameTargetId;
  renameDialog.close();
  if (id && next) {
    api('/api/devices/rename', { method: 'POST', body: JSON.stringify({ id, name: next }) }).then(() => loadDevices());
  }
});

const airplayDialog = $('#airplaymodal');
$('#airplaydone').onclick = () => airplayDialog.close();
if (!('closedBy' in HTMLDialogElement.prototype)) {
  airplayDialog.addEventListener('click', e => {
    if (e.target !== airplayDialog) return;
    const r = airplayDialog.getBoundingClientRect();
    if (e.clientY < r.top || e.clientY > r.bottom || e.clientX < r.left || e.clientX > r.right) airplayDialog.close();
  });
}
$('#npairplay').onclick = () => {
  loadAirPlay($('#airplaymodalbody'));
  airplayDialog.showModal();
};

function apIconFor(kind) {
  const k = (kind || '').toLowerCase();
  if (k.includes('bluetooth')) {
    return '<svg viewBox="0 0 24 24" width="18" height="18"><path d="M6.5 6.5l11 11L12 22V2l5.5 4.5-11 11" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/></svg>';
  }
  if (k.includes('computer')) {
    return '<svg viewBox="0 0 24 24" width="18" height="18"><rect x="3" y="4" width="18" height="12" rx="2" fill="none" stroke="currentColor" stroke-width="1.8"/><path d="M2 20h20" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"/></svg>';
  }
  return '<svg viewBox="0 0 24 24" width="18" height="18"><path d="M5 17H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h16a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2h-1" fill="none" stroke="currentColor" stroke-width="1.8"/><path d="M12 15l5 6H7z" fill="currentColor"/></svg>';
}

let streamOn = false;
let streamMeta = { permissionOK: true, format: '48 kHz / 16-bit Binary WS PCM (1536 kbps)' };
let streamCtx = null;
let streamWS = null;
let streamDest = null;
let streamDrops = 0;
let lastStreamSeq = -1;

function syncAutoMixUI() {
  const mode = S.s.autoMix || 'off';
  const sec = Number(S.s.crossfadeSec) || 6;
  const qBtn = $('#qautomix');
  if (qBtn) qBtn.classList.toggle('on', mode !== 'off');
  syncSeg($('#automixseg'), mode, 'am');
  const cfRow = $('#crossfaderow');
  if (cfRow) cfRow.hidden = mode !== 'crossfade';
  const cfSl = $('#crossfadesec');
  if (cfSl && !held(cfSl)) { cfSl.value = sec; setFill(cfSl); }
  const cfVal = $('#crossfadeval');
  if (cfVal) cfVal.textContent = `${sec} s`;
}

function updateAutoMix(payload) {
  if (payload.mode) S.s.autoMix = payload.mode;
  if (payload.seconds !== undefined) S.s.crossfadeSec = payload.seconds;
  syncAutoMixUI();
  api('/api/automix', { method: 'POST', body: JSON.stringify(payload) })
    .then(d => { S.s.autoMix = d.mode; S.s.crossfadeSec = d.seconds; syncAutoMixUI(); })
    .catch(() => toast('Transition update failed'));
}

$('#qautomix')?.addEventListener('click', () => {
  const next = (S.s.autoMix || 'off') === 'off' ? 'automix' : 'off';
  updateAutoMix({ mode: next });
  toast(next === 'automix' ? 'AutoMix On' : 'AutoMix Off');
});
$('#automixseg')?.addEventListener('click', e => {
  const b = e.target.closest('button[data-am]');
  if (!b) return;
  updateAutoMix({ mode: b.dataset.am });
});
let cfTimer = null;
$('#crossfadesec')?.addEventListener('input', e => {
  const v = Number(e.target.value);
  $('#crossfadeval').textContent = `${v} s`;
  clearTimeout(cfTimer);
  cfTimer = setTimeout(() => updateAutoMix({ seconds: v }), 120);
});

function stopPhoneStream(unmuteMac = true) {
  streamOn = false;
  if (streamWS) { try { streamWS.close(); } catch {} streamWS = null; }
  if (streamCtx) { try { streamCtx.close(); } catch {} streamCtx = null; }
  streamDest = null;
  const au = $('#liveaudio');
  if (au) { au.pause(); au.srcObject = null; au.removeAttribute('src'); }
  $('#npairplay')?.classList.remove('on');
  if (unmuteMac && S.s.mute) control('mute', 0);
}

function togglePhoneStream() {
  if (streamOn) {
    stopPhoneStream(true);
    loadAirPlay($('#airplaysettings'));
    loadAirPlay($('#airplaymodalbody'));
    toast('Switched audio back to Mac');
    return;
  }
  if (!streamMeta.permissionOK) {
    api('/api/stream', { method: 'POST', body: JSON.stringify({ requestPermission: true }) }).catch(() => {});
    toast('Enable Screen & System Audio Recording for Sonoris in System Settings');
    return;
  }
  const AC = window.AudioContext || window.webkitAudioContext;
  if (!AC) {
    toast('Web Audio API unsupported on this browser');
    return;
  }
  try {
    // Route Web Audio -> MediaStreamDestination -> <audio> inside tap gesture
    // so iOS Safari keeps playback alive in background & Lock Screen.
    const ctx = new AC({ sampleRate: 48000 });
    ctx.resume?.().catch(() => {});
    const dest = ctx.createMediaStreamDestination();
    const au = $('#liveaudio');
    if (au) {
      au.srcObject = dest.stream;
      au.play?.().catch(() => {});
    }

    const proto = location.protocol === 'https:' ? 'wss' : 'ws';
    const wsA = new WebSocket(`${proto}://${location.host}/ws-audio?key=${encodeURIComponent(KEY)}`);
    wsA.binaryType = 'arraybuffer';

    streamCtx = ctx;
    streamDest = dest;
    streamWS = wsA;
    streamOn = true;
    lastStreamSeq = -1;
    streamDrops = 0;

    let nextTime = ctx.currentTime + 0.1;
    wsA.onmessage = ev => {
      if (!streamOn || !(ev.data instanceof ArrayBuffer) || ev.data.byteLength < 8) return;
      const view = new DataView(ev.data);
      const seq = view.getUint32(0, true);
      if (lastStreamSeq >= 0 && seq !== ((lastStreamSeq + 1) >>> 0)) {
        streamDrops += Math.max(1, ((seq - lastStreamSeq - 1) >>> 0));
      }
      lastStreamSeq = seq;

      const pcmBytes = ev.data.byteLength - 4;
      const frames = pcmBytes >> 2; // 4 bytes/frame (stereo 16-bit LE)
      if (!frames) return;
      const buf = ctx.createBuffer(2, frames, 48000);
      const chL = buf.getChannelData(0);
      const chR = buf.getChannelData(1);
      const inv = 1 / 32768.0;
      for (let i = 0; i < frames; i++) {
        const off = 4 + (i << 2);
        chL[i] = view.getInt16(off, true) * inv;
        chR[i] = view.getInt16(off + 2, true) * inv;
      }
      const src = ctx.createBufferSource();
      src.buffer = buf;
      src.connect(dest);
      const now = ctx.currentTime;
      if (nextTime < now + 0.015 || nextTime > now + 0.35) {
        nextTime = now + 0.08;
      }
      src.start(nextTime);
      nextTime += buf.duration;
    };
    wsA.onclose = () => {
      if (streamOn) {
        stopPhoneStream(true);
        loadAirPlay($('#airplaysettings'));
        loadAirPlay($('#airplaymodalbody'));
        toast('Audio stream closed');
      }
    };
    wsA.onerror = () => wsA.close();

    $('#npairplay')?.classList.add('on');
    control('mute', 1);
    loadAirPlay($('#airplaysettings'));
    loadAirPlay($('#airplaymodalbody'));
    updateMediaSession(S.tr);
    toast('Streaming low-latency audio to This Device');
  } catch {
    stopPhoneStream(false);
    toast('Could not start audio stream');
  }
}

function renderAirPlayList(el, list) {
  if (!el) return;
  const phoneRow = `
    <button type="button" class="ap-row ${streamOn ? 'sel' : ''}" data-stream="phone">
      <span class="ap-ic"><svg viewBox="0 0 24 24" width="18" height="18"><rect x="6" y="2.5" width="12" height="19" rx="2.5" fill="none" stroke="currentColor" stroke-width="1.8"/><path d="M10 18.5h4" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"/></svg></span>
      <span class="ap-meta">
        <span class="ap-name">This Device (Lossless Audio)</span><br>
        <span class="ap-sub">${esc(streamMeta.format)}${streamMeta.permissionOK ? '' : ' · Grant Mac Permission'}</span>
      </span>
      <span class="ap-chk">${IC.check}</span>
    </button>`;
  const speakers = (list || []).map(d => `
    <button type="button" class="ap-row ${!streamOn && d.selected ? 'sel' : ''}" data-ap="${esc(d.name)}">
      <span class="ap-ic">${apIconFor(d.kind)}</span>
      <span class="ap-meta">
        <span class="ap-name">${esc(d.name)}</span><br>
        <span class="ap-sub">${esc(d.kind)}${d.available ? '' : ' · unavailable'}</span>
      </span>
      <span class="ap-chk">${IC.check}</span>
    </button>`).join('');
  el.innerHTML = phoneRow + speakers;
  el.querySelector('[data-stream="phone"]').onclick = () => togglePhoneStream();
  el.querySelectorAll('.ap-row[data-ap]').forEach(row => {
    row.onclick = () => {
      const name = row.dataset.ap;
      if (streamOn) stopPhoneStream(true);
      api('/api/airplay', { method: 'POST', body: JSON.stringify({ name, selected: true, exclusive: true }) })
        .then(updated => {
          renderAirPlayList($('#airplaysettings'), updated);
          renderAirPlayList($('#airplaymodalbody'), updated);
          toast(`Output: ${name}`);
        })
        .catch(() => toast('Could not switch output'));
    };
  });
}

async function loadAirPlay(el) {
  try {
    const [list, sm] = await Promise.all([api('/api/airplay'), api('/api/stream').catch(() => null)]);
    if (sm) streamMeta = sm;
    renderAirPlayList(el, list);
  } catch {}
}

async function loadDevices() {
  try {
    const devs = await api('/api/devices');
    $('#devcount').textContent = devs.filter(d => !d.revoked).length;
    const el = $('#deviceslist');
    if (!devs.length) {
      el.innerHTML = `<div class="set-row"><span class="set-sub">No paired devices yet.</span></div>`;
      return;
    }
    el.innerHTML = devs.map(d => `
      <div class="dev-row" data-id="${esc(d.id)}">
        <span class="dev-dot ${d.online && !d.revoked ? 'on' : ''}"></span>
        <div class="dev-meta">
          <div class="dev-name">${esc(d.name)} ${d.id === DEVICE_ID ? '<span class="dev-badge">This Device</span>' : ''} ${d.pwa ? '<span class="dev-badge">PWA</span>' : ''} ${d.revoked ? '<span class="dev-badge">Revoked</span>' : ''}</div>
          <div class="dev-sub">${esc(d.platform)} · ${esc(d.browser)} · ${esc(d.transport)} (${esc(d.ip)})</div>
        </div>
        <div class="dev-btns">
          <button type="button" class="pill-btn sm" data-devact="rename">Rename</button>
          <button type="button" class="pill-btn sm destructive" data-devact="remove">Remove</button>
        </div>
      </div>`).join('');
    el.querySelectorAll('button[data-devact]').forEach(btn => {
      const id = btn.closest('.dev-row').dataset.id;
      btn.onclick = () => {
        if (btn.dataset.devact === 'rename') {
          const cur = devs.find(x => x.id === id)?.name || '';
          renameTargetId = id;
          $('#renameinput').value = cur;
          renameDialog.showModal();
          setTimeout(() => $('#renameinput').select(), 30);
        } else {
          api('/api/devices/remove', { method: 'POST', body: JSON.stringify({ id }) }).then(() => loadDevices());
        }
      };
    });
  } catch {}
}

/* ============ Desktop Keyboard Shortcuts ============ */
document.addEventListener('keydown', e => {
  if ($('#auth') && !$('#auth').hidden) return;
  if (homeDialog.open || renameDialog.open || airplayDialog.open) return;
  if (e.target.closest('input, textarea, select, [contenteditable]')) {
    if (e.key === 'Escape') e.target.blur();
    return;
  }
  if (e.metaKey || e.ctrlKey || e.altKey) return;
  if (e.code === 'Space') { e.preventDefault(); togglePlaypause(); }
  else if (e.key === 'ArrowRight') {
    e.preventDefault();
    if (e.shiftKey && S.tr) control('seek', Math.min(S.tr.d, S.s.pos + 10));
    else control('next');
  } else if (e.key === 'ArrowLeft') {
    e.preventDefault();
    if (e.shiftKey) control('seek', Math.max(0, S.s.pos - 10));
    else control('previous');
  } else if (e.key === 'ArrowUp') {
    e.preventDefault();
    const v = Math.min(100, (S.s.vol || 0) + 5);
    S.s.vol = v; control('volume', v);
  } else if (e.key === 'ArrowDown') {
    e.preventDefault();
    const v = Math.max(0, (S.s.vol || 0) - 5);
    S.s.vol = v; control('volume', v);
  } else if (e.key === '/') {
    e.preventDefault();
    $('#npsheet').classList.remove('open');
    switchTab('search');
  } else if (e.key === 'Escape') {
    if (!$('#sheet').hidden) closeSheet();
    else if (!$('#qsheet').hidden) closeQueue();
    else if ($('#npsheet').classList.contains('open')) $('#npsheet').classList.remove('open');
  }
});

/* ============ Boot ============ */
async function boot() {
  $('#auth').hidden = true;
  $('#app').hidden = false;
  applyAppearance();
  requestAnimationFrame(() => positionTabLens(TABS.indexOf(activeTab), false));
  try {
    const ping = await api('/api/ping');
    if (ping.endpoints && $('#endpointslist')) {
      $('#endpointslist').innerHTML = ping.endpoints.map(ep => `${esc(ep.label)}: ${esc(ep.detail)}`).join(' · ');
    }
  } catch {
    showAuth('Enter your 6-digit pairing PIN or access key.');
    return;
  }
  connect();
  loadLibrary();
  setInterval(() => { if (wsOpen) ws.send(JSON.stringify({ t: 'hello', deviceId: DEVICE_ID, pwa: IS_PWA() })); }, 25000);
  if ('serviceWorker' in navigator && location.protocol === 'https:') {
    navigator.serviceWorker.register('/sw.js').catch(() => {});
  }
}

function populateSidebarIcons() {
  const map = {
    '#sb-ic-lib': '<svg viewBox="0 0 24 24" width="18" height="18"><rect x="4" y="4" width="12" height="12" rx="2.5" fill="none" stroke="currentColor" stroke-width="1.7"/><path d="M8.5 20h9A2.5 2.5 0 0 0 20 17.5v-9" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round"/></svg>',
    '#sb-ic-search': '<svg viewBox="0 0 24 24" width="18" height="18"><circle cx="10.5" cy="10.5" r="6" fill="none" stroke="currentColor" stroke-width="1.8"/><path d="M15 15l4.5 4.5" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"/></svg>',
    '#sb-ic-eq': '<svg viewBox="0 0 24 24" width="18" height="18"><path d="M5 4v5.4M5 13.4V20M12 4v1.4M12 9.4V20M19 4v9.4M19 17.4V20" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"/><circle cx="5" cy="11.4" r="2.1" fill="currentColor"/><circle cx="12" cy="7.4" r="2.1" fill="currentColor"/><circle cx="19" cy="15.4" r="2.1" fill="currentColor"/></svg>',
    '#sb-ic-settings': '<svg viewBox="0 0 24 24" width="18" height="18"><path d="M19.14 12.94c.04-.31.06-.63.06-.94s-.02-.63-.06-.94l2.03-1.58a.5.5 0 0 0 .12-.61l-1.92-3.32a.5.5 0 0 0-.59-.22l-2.39.96a7.1 7.1 0 0 0-1.62-.94l-.36-2.54a.49.49 0 0 0-.48-.41h-3.84a.49.49 0 0 0-.48.41l-.36 2.54a7.1 7.1 0 0 0-1.62.94l-2.39-.96a.5.5 0 0 0-.59.22L2.74 8.87a.5.5 0 0 0 .12.61l2.03 1.58c-.04.31-.06.63-.06.94s.02.63.06.94l-2.03 1.58a.5.5 0 0 0-.12.61l1.92 3.32c.12.22.37.3.59.22l2.39-.96c.5.38 1.04.7 1.62.94l.36 2.54c.05.24.24.41.48.41h3.84c.24 0 .44-.17.48-.41l.36-2.54c.58-.24 1.12-.56 1.62-.94l2.39.96c.22.08.47 0 .59-.22l1.92-3.32a.5.5 0 0 0-.12-.61l-2.03-1.58ZM12 15.6A3.6 3.6 0 1 1 12 8.4a3.6 3.6 0 0 1 0 7.2Z" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linejoin="round"/></svg>',
  };
  Object.entries(map).forEach(([sel, svg]) => { const el = $(sel); if (el) el.innerHTML = svg; });
  const catMap = { playlists: IC.catPlaylists, artists: IC.catArtists, albums: IC.catAlbums, songs: IC.catSongs };
  $$('[data-catic]').forEach(el => { el.innerHTML = catMap[el.dataset.catic] || ''; });
}

if ($('#installrow') && IS_PWA()) {
  $('#installrow').hidden = true;
}
buildLiquidDisplacementMap();
populateSidebarIcons();
applyAppearance();
seekGL = new LiquidSliderGL($('#npseek-shell'), $('#npseek'));
volGL = new LiquidSliderGL($('#npvol-shell'), $('#npvol'));
if ($('#tabbar')) {
  new ResizeObserver(() => positionTabLens(TABS.indexOf(activeTab), false)).observe($('#tabbar'));
  document.fonts?.ready?.then(() => positionTabLens(TABS.indexOf(activeTab), false));
}

if (KEY) boot();
else showAuth();
})();
