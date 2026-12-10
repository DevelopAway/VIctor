/* VIctor Entwicklungs-Attrappe der App (Swift-Seite) für alle Themes. Vertrag: ui/app/BRIDGE.md
   Laden: Theme mit ?mock öffnen; das Theme lädt diese Datei VOR ../bridge.js (Inline-Lader im <head>):
     <script>(function(q){if(/[?&]mock(&|=|$)/.test(q))document.write('<script src="../mock-app.js"><\/script>')})(location.search)</script>
     <script src="../bridge.js"></script>
   Was sie tut:
   - täuscht window.webkit.messageHandlers.fg60 vor → bridge.js meint „App“ (fg60App.isApp = true, Klasse fg60-app)
   - jeder Befehl: console.log('[VIctor mock] cmd <name> <wert JSON>'), Eintrag in fg60Mock.log, wirkt auf den Zustand,
     danach sofort ein neuer Zustand (wie die App)
   - alle 250 ms fg60App.receive(state) mit Messwerten nach KONZEPT §8 (Drift + Rauschen, Spitzen) und Bildabständen
   - fetch('fg60://app/preview.jpg?n=…') → ../preview.jpg (alle 6 s preview2/3, nur bei Signal; sonst 404; ?docked=1: 204),
     fetch('fg60://app/tint.jpg') → dasselbe Bild auch angedockt (Hintergrund-Glow),
     fetch('fg60://app/<pfad>') → ui/app/<pfad>
   URL-Schalter (Szenen für Screenshots), z. B. ?mock&src=kein-signal&rec=1:
     src=signal|verbinden|kein-signal|getrennt|keine|keingeraet · perm=nocam|nomic · rec=1 · stopped=1 · original=1
     load=knapp|ueber · display=mbp · fs=0 · mode=apple|aus · fps=90 · lag=83 · overlay=kompakt · muted=1 · themes=1
     thermal=warm|heiss|kritisch · free=12 (GB frei) · dev=0 · marks=3 · paused=1 (Steuerfenster eingefroren)
     quiet=1 (keine Befehlszeilen in der Konsole)
   Steuern aus der Konsole: fg60Mock.set({...}), fg60Mock.scene('kein-signal'), fg60Mock.log, fg60Mock.state */
(() => {
  'use strict';
  const BASE = new URL('.', document.currentScript ? document.currentScript.src : location.href);  // …/ui/app/
  const Q = new URLSearchParams(location.search);
  const QUIET = Q.has('quiet');
  const CAP = Q.has('cap') ? +Q.get('cap') : 60; // ?cap=45 → Karte liefert zu wenig Bilder
  const clamp = (v, a, b) => Math.min(b, Math.max(a, v));
  const rnd = (a, b) => a + Math.random() * (b - a);
  const r1 = v => Math.round(v * 10) / 10, r2 = v => Math.round(v * 100) / 100;

  /* ---------- Stammdaten (KONZEPT §8) ---------- */
  const SOURCES = [
    { id: 'dev:elgato-4kx', name: 'Elgato 4K X', kind: 'karte', available: true, format: '2560×1440 · 60 Hz', audio: true },
    { id: 'win:remoteplay', name: 'PS Remote Play', kind: 'fenster', available: true, format: 'Window · 1920×1080', audio: false },
    { id: 'dev:elgato-hd60x', name: 'Elgato HD60 X', kind: 'karte', available: false, format: '', audio: true }
  ];
  const DISPLAYS = [
    { id: 'disp:mi', name: 'Mi Monitor', hz: 180, main: false },
    { id: 'disp:mbp', name: 'MacBook Pro Display', hz: 120, main: true }
  ];
  const OUTS = [{ uid: '', name: 'System default' }, { uid: 'out:mi-hdmi', name: 'Mi Monitor (HDMI)' }, { uid: 'out:airpods', name: 'AirPods Pro' }];
  const THEMES = [
    { id: 'v10-glas', name: 'Liquid Glass' }, { id: 'v05-instrument', name: 'Instrument' }, { id: 'v01-veyra-nativ', name: 'Veyra Native' },
    { id: 'v02-veyra-hell', name: 'Veyra Light' }, { id: 'v03-studio', name: 'Studio' }, { id: 'v04-broadcast', name: 'Broadcast' },
    { id: 'v06-swiss', name: 'Swiss' }, { id: 'v07-cockpit', name: 'Cockpit' }, { id: 'v08-einfach-erweitert', name: 'Simple & Advanced' },
    { id: 'v09-telemetrie', name: 'Telemetry' }
  ];
  const FOLDERS = ['/Volumes/Recordings/fg60', '~/Movies/fg60'];
  const LAG_STEPS = [8, 17, 25, 33, 40, 50, 58, 62, 66, 83];
  const VORAUS = { 83: 0.5, 66: 3, 62: 9, 58: 18, 50: 35, 40: 50, 33: 60, 25: 75, 17: 85, 8: 95 };
  const themeFromPath = (location.pathname.match(/([^/]+)\.html$/) || [])[1] || 'v05-instrument';

  const evenRates = hz => { const r = []; for (let n = 1; n <= 8; n++) { const f = hz / n; if (Number.isInteger(f) && f >= 60) r.push(f); } return r.sort((a, b) => a - b); };
  const allRates = hz => [60, 90, 120, 180].filter(f => f <= hz);
  const disp = () => DISPLAYS.find(d => d.id === st.display.id) || DISPLAYS[0];
  const src = id => SOURCES.find(s => s.id === id);

  /* ---------- Zustand ---------- */
  const st = {
    v: 1,
    stand: { name: 'S21-tor', note: 'Weapon wheel, compass, crosshair' },
    running: true, runSeconds: 754, mode: 'fg60', fps: 60, fpsChoices: fpsRates(180), fpsAll: fpsRates(180), lag: 66, lagSteps: LAG_STEPS.slice(),
    protect: true, overlay: 'aus', original: false,
    source: { id: SOURCES[0].id, name: SOURCES[0].name, kind: SOURCES[0].kind, state: 'signal', format: SOURCES[0].format, audio: true },
    sources: SOURCES.map(({ id, name, kind, available }) => ({ id, name, kind, available })),
    display: { id: DISPLAYS[0].id, name: DISPLAYS[0].name, hz: DISPLAYS[0].hz, fullscreen: true, direct: true, connected: true, why: '' },
    displays: DISPLAYS.map(d => Object.assign({}, d)),
    audio: { volume: 70, muted: false, out: '', outs: OUTS.map(o => Object.assign({}, o)), level: -20 },
    rec: null, recFolder: FOLDERS[0], recFreeGB: 1840, thermal: 'normal',
    dev: true, marks: 0, paused: false,
    perm: { camera: true, mic: true },
    theme: themeFromPath, themes: THEMES.slice(),
    m: null
  };
  const X = { fpsFg60: 60, load: 0, game: 30, lost: 0, pendingSrc: null, chrome: null, t0: performance.now(), spikeAt: performance.now() + rnd(25e3, 40e3), spikeUntil: 0 };
  const log = [];

  /* ---------- Messwerte nach KONZEPT §8 (+ Drift und Rauschen) ---------- */
  const JS = { punkt: .6, plus: 1.5, gpuF: 1, gpuG: 2.5, bew: .25, zw: .04, motion: .6, cap: .2, game: .2 };
  const DR = {}; Object.keys(JS).forEach(k => DR[k] = 0);
  const jit = k => { const s = JS[k]; DR[k] = clamp(DR[k] + (Math.random() * 2 - 1) * 0.1 * s, -s, s); return clamp(DR[k] + (Math.random() * 2 - 1) * 0.2 * s, -s, s); };
  let gpuTick = 0, gpuF = null, gpuG = null;
  function model() {
    const hz = st.display.hz, mode = st.original ? 'aus' : st.mode, game = X.game;
    const out = mode === 'fg60' ? st.fps : mode === 'apple' ? 60 : game;
    const anz = st.overlay === 'aus' ? 0.10 : 0.16, over = X.load === 2, bew = over ? 8 : 4.40;
    const gF = mode === 'fg60' ? (game * (0.30 + bew) + out * (0.95 + anz)) / 10 : mode === 'apple' ? (game * 0.30 + out * (0.30 + anz)) / 10 : (game * (0.30 + 0.30 + anz)) / 10;
    let gG = gF + 8 + (mode === 'apple' ? 22 : 0) + (X.load === 1 ? 30 : 0); if (over) gG = 88;
    const full = st.display.fullscreen && st.display.connected;
    const bonus = ({ 60: 0, 90: 2, 100: 2, 120: 3, 180: 4 })[out] ?? 0, lag = st.lag;
    const plus = mode === 'aus' ? 0 : mode === 'apple' ? 46 : lag < 20 ? 2 : Math.max(2, Math.max(6, lag - 48) - bonus);
    let punkt = mode === 'aus' ? null : (mode === 'apple' ? 99.2 : (({ 60: 99.6, 90: 98.8, 100: 98.0, 120: 98.5, 180: 98.4 })[out] ?? 98.4)) - (full ? 0 : 5) - (X.load === 1 ? 6 : 0);
    if (over && punkt != null) punkt = 86;
    return { hz, mode, game, out, anz, bew, gF, gG, full, plus, punkt, motion: mode === 'fg60' ? (over ? 16.9 : 13.3) : mode === 'apple' ? 19 : null };
  }
  function metrics(dtMs) {
    const sig = st.source.state === 'signal';
    if (!sig) return { game: null, out: null, capture: null, punkt: null, plus: null, used: null, motion: null, gpuF: null, gpuG: null,
      stages: null, frames: [], late: 0, lost: X.lost, voraus: null };
    const d = model(), t = performance.now();
    if (t > X.spikeAt) { X.spikeUntil = t + 1000; X.spikeAt = t + rnd(25e3, 40e3); }
    const spike = t < X.spikeUntil;
    const game = clamp(d.game - 0.2 + jit('game'), d.game - 0.4, d.game);
    if (gpuTick++ % 4 === 0 || gpuF == null) {   // GPU springt nur 1×/s
      gpuF = Math.max(0.5, (st.running ? d.gF : 1.2) + jit('gpuF'));
      gpuG = Math.max(gpuF + 3, (st.running ? d.gG : 9) + jit('gpuG') + (spike ? 6 : 0));
    }
    if (!st.running) return { game: r1(game), out: null, capture: r1(CAP + jit('cap')), punkt: null, plus: null, used: null, motion: null,
      gpuF: r1(gpuF), gpuG: r1(gpuG), stages: { erfassung: 0.3, bewegung: 0, zwischenbild: 0, anzeige: 0 }, frames: [], late: 0, lost: X.lost, voraus: null };
    const punkt = d.punkt == null ? null : clamp(d.punkt + jit('punkt') - (spike ? 1.5 : 0), 0, 100);
    const plus = d.mode === 'aus' ? 0 : Math.max(0, d.plus + jit('plus'));
    const bew = spike ? rnd(6, 8) : d.bew + jit('bew');
    const fr = frames(d, punkt, dtMs);
    return {
      game: r1(game), out: r1(d.mode === 'aus' ? game : d.out - Math.random() * 0.2), capture: r1(CAP + jit('cap')),
      punkt: punkt == null ? null : r1(punkt), plus: r1(plus), used: r1(30 + plus + (d.full ? 0 : 4)),
      motion: d.motion == null ? null : r1(d.motion + jit('motion') + (spike ? 2 : 0)),
      gpuF: r1(gpuF), gpuG: r1(gpuG),
      stages: { erfassung: 0.3, bewegung: d.mode === 'fg60' ? r2(bew) : 0, zwischenbild: d.mode === 'fg60' ? r2(0.95 + jit('zw')) : 0, anzeige: r2(d.anz) },
      frames: fr.list, late: fr.late, lost: X.lost, voraus: d.mode === 'fg60' ? (VORAUS[st.lag] ?? null) : null
    };
  }
  /* Bildabstände: je Ausgabebild k × Takt (k = hz ÷ out, bei 120 auf 180 Hz abwechselnd), mit (100 − Pünktlich) % einen Takt länger */
  const FR = { i: 0, carry: 0 };
  function frames(d, punkt, dtMs) {
    const tick = 1000 / d.hz, list = []; let late = 0, acc = FR.carry, guard = 0;
    while (acc < dtMs && guard++ < 400) {
      let ms, exp;
      if (d.mode === 'aus') { exp = 1000 / d.game; ms = Math.random() < 0.04 ? 50.0 : 33.3; }
      else {
        const k = Math.floor((FR.i + 1) * d.hz / d.out + 1e-9) - Math.floor(FR.i * d.hz / d.out + 1e-9); FR.i++;
        exp = k * tick; ms = (Math.random() * 100 > (punkt ?? 99.6) ? k + 1 : k) * tick;
      }
      ms = r2(ms + (Math.random() - 0.5) * 0.2);
      if (Math.abs(ms - exp) >= 1.5) late++;
      list.push(ms); acc += ms;
    }
    FR.carry = acc - dtMs;
    return { list, late };
  }
  function level() {
    if (st.source.state !== 'signal' || !src(st.source.id) || !src(st.source.id).audio || !st.perm.mic) return null;
    X.lvlDrift = clamp((X.lvlDrift || 0) + rnd(-1.2, 1.2), -6, 6);
    if (Math.random() < 0.08) X.burst = rnd(8, 16); X.burst = (X.burst || 0) * 0.55;
    return r1(clamp(-20 + X.lvlDrift + X.burst + rnd(-2, 2), -60, -4));
  }

  /* ---------- Befehle ---------- */
  const presetVals = id => {
    const ev = evenRates(st.display.hz), low = ev[0], hi = Math.max(...ev.filter(f => f <= 120));
    return { fluessig: { fps: hi, lag: 83 }, ausgewogen: { fps: low, lag: 66 }, schnell: { fps: hi, lag: 58 } }[id];
  };
  let connT = null;
  function connect(id, after) {
    clearTimeout(connT);
    const s = src(id); if (!s || !s.available) return;
    st.source = { id: s.id, name: s.name, kind: s.kind, state: 'verbinden', format: s.format, audio: s.audio };
    connT = setTimeout(() => { st.source.state = after || 'signal'; push(); }, 1200);
  }
  function setDisplay(id) {
    const d = DISPLAYS.find(x => x.id === id); if (!d) return;
    const was = presetOf();
    Object.assign(st.display, { id: d.id, name: d.name, hz: d.hz, connected: true });
    st.display.direct = st.display.fullscreen;
    st.fpsChoices = fpsRates(d.hz); st.fpsAll = fpsRates(d.hz);
    if (was !== 'eigene' && presetVals(was)) { X.fpsFg60 = presetVals(was).fps; }
    else if (!st.fpsChoices.includes(X.fpsFg60) && !st.fpsAll.includes(X.fpsFg60)) { const lo = st.fpsChoices.filter(f => f <= X.fpsFg60); X.fpsFg60 = lo.length ? Math.max(...lo) : st.fpsChoices[0]; }
    if (st.mode === 'fg60') st.fps = X.fpsFg60;
  }
  const presetOf = () => (window.fg60App && fg60App.presetOf) ? fg60App.presetOf(st) : 'eigene';
  function apply(cmd, v) {
    switch (cmd) {
      case 'start': if (['signal', 'kein-signal', 'getrennt'].includes(st.source.state)) st.running = true; break;
      case 'stop': st.running = false; st.original = false; break;
      case 'mode': if (!['fg60', 'apple', 'aus'].includes(v)) break; st.mode = v; st.fps = v === 'apple' ? 60 : X.fpsFg60; break;
      case 'fps': if (st.mode === 'fg60' && st.fpsAll.concat(st.fpsChoices).includes(+v)) { st.fps = X.fpsFg60 = +v; } break;
      case 'lag': if (st.lagSteps.includes(+v)) st.lag = +v; break;
      case 'preset': { const p = presetVals(v); if (!p) break; st.mode = 'fg60'; st.fps = X.fpsFg60 = p.fps; st.lag = p.lag; st.protect = true; break; }
      case 'protect': st.protect = !!v; break;
      case 'overlay': if (['aus', 'kompakt', 'ausfuehrlich'].includes(v)) st.overlay = v; break;
      case 'original': st.original = !!v && st.running; break;
      case 'volume': st.audio.volume = clamp(Math.round(+v || 0), 0, 100); if (st.audio.volume > 0) st.audio.muted = false; break;
      case 'muted': st.audio.muted = !!v; break;
      case 'audioOut': if (OUTS.some(o => o.uid === v)) st.audio.out = v; break;
      case 'source': connect(v); break;
      case 'reconnect': connect(st.source.id || SOURCES[0].id); break;
      case 'display': setDisplay(v); break;
      case 'fullscreen': st.display.fullscreen = !!v; st.display.direct = !!v && st.display.connected; break;
      case 'record':
        if (v && !st.rec && st.source.state === 'signal') { const d = new Date(), p = x => String(x).padStart(2, '0');
          st.rec = { seconds: 0, bytes: 0, path: `${st.recFolder}/fg60_${d.getFullYear()}${p(d.getMonth() + 1)}${p(d.getDate())}_${p(d.getHours())}${p(d.getMinutes())}${p(d.getSeconds())}.rec` }; }
        else if (!v) st.rec = null;
        break;
      case 'recFolder': st.recFolder = FOLDERS[(FOLDERS.indexOf(st.recFolder) + 1) % FOLDERS.length]; break;
      case 'screenshot': break;
      case 'theme': if (st.themes.some(t => t.id === v)) { st.theme = v; switchTheme(v); } break;
      case 'openSettings': setTimeout(() => { if (v === 'kamera') { st.perm.camera = true; connect(st.source.id || SOURCES[0].id); } if (v === 'mikrofon') st.perm.mic = true; push(); }, 800); break;
      case 'reveal': break;
      case 'cancel': clearTimeout(connT); st.source = { id: null, name: '', kind: '', state: 'keine', format: '', audio: false }; break;
      case 'mark': if (st.dev) st.marks++; break;
      case 'chrome': X.chrome = v; break;
      case 'log': break;
      default: console.warn('[VIctor mock] unbekannter Befehl', cmd, v);
    }
  }
  function switchTheme(id) {
    if (id === themeFromPath) return;
    const url = new URL(id + '.html' + location.search, location.href);
    fetch(url, { method: 'HEAD' }).then(r => { if (r.ok) location.replace(url); else console.log('[VIctor mock] Theme fehlt noch: ' + url.pathname); }).catch(() => {});
  }

  /* ---------- Szenen (Demo-Zustände) ---------- */
  function scene(name) {
    clearTimeout(connT);
    switch (name) {
      case 'signal': case 'verbinden': case 'getrennt': case 'kein-signal': st.source.state = name; break;
      case 'keine': st.source = { id: null, name: '', kind: '', state: 'keine', format: '', audio: false }; break;
      case 'keingeraet': st.source = { id: null, name: '', kind: '', state: 'keine', format: '', audio: false }; st.sources.forEach(s => s.available = false); break;
      case 'nocam': st.perm.camera = false; st.source.state = 'keine'; break;
      case 'nomic': st.perm.mic = false; break;
      case 'knapp': X.load = 1; break;
      case 'ueber': X.load = 2; break;
      case 'last-aus': X.load = 0; break;
      case 'menu': X.game = X.game === 60 ? 30 : 60; break;
      case 'monitor-weg': st.display.connected = false; st.display.direct = false; break;
      case 'warm': case 'heiss': case 'kritisch': st.thermal = name; break;
      case 'platz': st.recFreeGB = 12; break;
      case 'dev-aus': st.dev = false; break;
      case 'pause': st.paused = !st.paused; break;
    }
    push();
  }

  /* ---------- Übertragung ---------- */
  let lastPush = performance.now();
  const clone = o => JSON.parse(JSON.stringify(o));
  function push() {
    const t = performance.now(), dt = clamp(t - lastPush, 0, 1000); lastPush = t;
    st.m = metrics(dt);
    // wie die App: Preset aus den Werten (Schutz zählt nicht mit), Grund ohne Direktanzeige
    st.preset = st.mode === 'fg60' && ['fluessig', 'ausgewogen', 'schnell'].find(id => { const p = presetVals(id); return p.fps === st.fps && p.lag === st.lag; }) || 'eigene';
    const d = st.display;
    d.why = d.direct ? '' : !st.running ? 'Output stopped' : !d.fullscreen ? 'windowed' : !d.connected ? 'display disconnected' : 'window doesn’t cover everything';
    if (!st.running) st.runSeconds = 0;
    st.audio.level = level();
    if (window.fg60App) fg60App.receive(clone(st));
  }
  function tick() {
    if (st.rec) { if (st.source.state === 'signal') { st.rec.seconds = r1(st.rec.seconds + 0.25); st.rec.bytes += Math.round(0.25 * X.game * 5.53e6); st.recFreeGB = Math.max(0, r1(st.recFreeGB - 0.25 * X.game * 5.53e-3)); } }
    if (st.running) st.runSeconds = r1(st.runSeconds + 0.25);
    push();
  }

  window.webkit = window.webkit || {};
  window.webkit.messageHandlers = window.webkit.messageHandlers || {};
  window.webkit.messageHandlers.fg60 = {
    postMessage(msg) {
      const e = { t: Math.round(performance.now() - X.t0), cmd: msg && msg.cmd, value: msg ? msg.value : null };
      log.push(e);
      if (!QUIET) console.log('[VIctor mock] cmd ' + e.cmd + ' ' + JSON.stringify(e.value));
      try { apply(e.cmd, e.value); } catch (err) { console.error('[VIctor mock]', err); }
      setTimeout(push, 0);          // App antwortet sofort mit neuem Zustand
    }
  };

  function fpsRates(hz) { return [60, 90, 120].filter(f => f <= Math.max(hz, 60)); }  // wie Swift fpsRates
  /* fetch: fg60://app/… → Dateien aus ui/app/, Vorschau rotiert alle 6 s, ohne Signal 404 */
  const realFetch = window.fetch.bind(window);
  const PREV = ['preview.jpg', 'preview2.jpg', 'preview3.jpg'];
  window.fetch = function (input, init) {
    const url = typeof input === 'string' ? input : (input && input.url) || '';
    if (url.startsWith('fg60://app/')) {
      const path = url.slice('fg60://app/'.length).split('?')[0];
      if (path === 'preview.jpg' || path === 'tint.jpg') {
        if (!['signal', 'getrennt'].includes(st.source.state) || !st.perm.camera) return Promise.resolve(new Response(null, { status: 404 }));
        if (path === 'preview.jpg' && Q.get('docked') === '1') return Promise.resolve(new Response(null, { status: 204 }));  // Ausgabe angedockt: liegt über der Vorschau
        if (st.source.state === 'getrennt') return Promise.reject(new TypeError('kein Bild'));   // App liefert nichts Neues: letztes Bild bleibt stehen
        const i = Math.floor((performance.now() - X.t0) / 6000) % PREV.length;
        return realFetch(new URL(PREV[i], BASE), { cache: 'force-cache' });
      }
      return realFetch(new URL(path, BASE), init);
    }
    return realFetch(input, init);
  };

  /* URL-Szenen */
  if (Q.get('stopped') === '1') st.running = false;
  if (Q.get('rec') === '1') { st.rec = { seconds: 134.5, bytes: 22.3e9, path: FOLDERS[0] + '/fg60_20261208_214503.rec' }; }
  if (Q.get('original') === '1') st.original = true;
  if (Q.get('display') === 'mbp') setDisplay('disp:mbp');
  if (Q.get('fs') === '0') { st.display.fullscreen = false; st.display.direct = false; }
  if (Q.get('mode')) apply('mode', Q.get('mode'));
  if (Q.get('fps')) apply('fps', +Q.get('fps'));
  if (Q.get('lag')) apply('lag', +Q.get('lag'));
  if (Q.get('overlay')) apply('overlay', Q.get('overlay'));
  if (Q.get('muted') === '1') st.audio.muted = true;
  if (Q.get('perm') === 'nocam') scene('nocam');
  if (Q.get('perm') === 'nomic') st.perm.mic = false;
  if (Q.get('load') === 'knapp') X.load = 1;
  if (Q.get('load') === 'ueber') X.load = 2;
  if (Q.get('thermal')) st.thermal = Q.get('thermal');
  if (Q.get('free')) st.recFreeGB = +Q.get('free');
  if (Q.get('dev') === '0') st.dev = false;
  if (Q.get('paused') === '1') st.paused = true;
  if (Q.get('marks')) st.marks = +Q.get('marks');
  if (Q.get('src')) { const s = Q.get('src'); if (s === 'keine' || s === 'keingeraet') scene(s); else st.source.state = s; }

  window.fg60Mock = { state: st, log, apply, push, scene, set(patch) { Object.assign(st, patch); push(); }, get chromePos() { return X.chrome; } };

  const start = () => { if (!window.fg60App) { setTimeout(start, 5); return; } push(); setInterval(tick, 250); };
  setTimeout(start, 0);
  console.log('[VIctor mock] aktiv: App-Attrappe, Zustand alle 250 ms');
})();
