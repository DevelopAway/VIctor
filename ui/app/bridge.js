/* VIctor Brücke: Theme ↔ App. Vertrag: ui/app/BRIDGE.md */
(() => {
  const h = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.fg60;
  const subs = [];
  const app = {
    isApp: !!h,
    state: null,
    send(cmd, value) { if (h) h.postMessage({ cmd, value: value === undefined ? null : value }); },
    on(fn) { subs.push(fn); if (app.state) fn(app.state); },
    receive(s) { app.state = s; for (const f of subs) { try { f(s); } catch (e) { app.send('log', 'theme: ' + (e && e.stack || e)); } } },
    presetOf(s) {
      // Die App kennt die Preset-Werte für den aktuellen Monitor, gilt aber nur für genau die Werte, die sie gemeldet hat
      // (Themes reichen nach manueller Änderung ihren eigenen Zustand rein: s.preset wäre dann ein Echo des alten Presets).
      const a = app.state;
      if (a && a.preset && s.mode === a.mode && s.fps === a.fps && s.lag === a.lag) return a.preset;
      if (s.mode === 'fg60' && s.fps === 90 && s.lag === 83) return 'fluessig';
      if (s.mode === 'fg60' && s.fps === 60 && s.lag === 66) return 'ausgewogen';
      if (s.mode === 'fg60' && s.fps === 90 && s.lag === 58) return 'schnell';
      return 'eigene';
    },
    /* Fehlende Kamera-Freigabe sperrt nur, wenn sie gebraucht wird: Capture-Karte (oder noch keine Quelle) ohne Bild.
       PS Remote Play (Fenster), Demo und Wiedergabe brauchen keine Kamera. */
    cameraBlocked(s) {
      const src = (s && s.source) || {};
      return !!(s && s.perm && s.perm.camera === false) && (!src.id || src.kind === 'karte') && src.state !== 'signal';
    },
    /* Live-Vorschau: Canvas exakt über `el`, zieht fg60://app/preview.jpg, solange die Seite sichtbar ist. Läuft die
       Ausgabe, liegt sie selbst als Fenster genau über `el` (die App bekommt das Rechteck: previewRect); das Canvas
       zeigt dann nichts (204) und nur bei gestoppter Ausgabe das Quellbild. */
    attachPreview(el) {
      if (!h || !el) return null;
      const c = document.createElement('canvas'), g = c.getContext('2d');
      c.className = 'fg60-live';
      const cs = getComputedStyle(el);
      Object.assign(c.style, { position: 'absolute', pointerEvents: 'none', borderRadius: cs.borderRadius, zIndex: 1 });
      const host = el.offsetParent || el.parentElement;
      host.appendChild(c);
      // Hinweis auf dem eingefrorenen Bild (App meldet paused: Ausgabe im Vollbild, am Mac nichts bedient, html.fg60-paused)
      const tag = document.createElement('div');
      tag.className = 'fg60-paused-tag'; tag.textContent = 'Preview paused to keep your game smooth';
      tag.style.width = 'max-content';  // inline: Theme-Regeln wie `.content > * {width}` sollen nicht greifen
      host.appendChild(tag);
      const fit = () => {
        const r = el.getBoundingClientRect(), p = host.getBoundingClientRect(), d = devicePixelRatio || 1;
        Object.assign(c.style, { left: (r.left - p.left + host.scrollLeft - host.clientLeft) + 'px', top: (r.top - p.top + host.scrollTop - host.clientTop) + 'px', width: r.width + 'px', height: r.height + 'px' });
        c.width = Math.max(1, Math.round(r.width * d)); c.height = Math.max(1, Math.round(r.height * d));
        Object.assign(tag.style, { left: (parseFloat(c.style.left) + r.width / 2) + 'px', top: (parseFloat(c.style.top) + r.height - 12) + 'px' });
      };
      // Rechteck für das Ausgabefenster: bei jeder Größenänderung, jedem Zustand (Layout kann sich verschieben), Scrollen
      let lastRect = '';
      const report = () => {
        const r = el.getBoundingClientRect(), k = [r.left, r.top, r.width, r.height].map(v => Math.round(v * 2)).join();
        if (k === lastRect) return;
        lastRect = k;
        app.send('previewRect', { x: r.left, y: r.top, w: r.width, h: r.height, r: parseFloat(getComputedStyle(el).borderTopLeftRadius) || 0 });
      };
      fit(); report();
      new ResizeObserver(() => { fit(); report(); }).observe(el);
      addEventListener('resize', () => { fit(); report(); });
      addEventListener('scroll', report, { capture: true, passive: true });
      for (const e of ['transitionend', 'animationend']) document.addEventListener(e, report, true);
      subs.push(report);
      // Kein requestAnimationFrame: ein Dauer-rAF hält WebKits Displaylink (120 Hz) wach und kostet die Ausgabe
      // Pünktlichkeit. Die App beantwortet die Anfrage erst, wenn ein neues Bild da ist (Long-Poll), darum reicht eine Schleife.
      let n = 0, shown = false;
      const sleep = ms => new Promise(r => setTimeout(r, ms));
      const loop = async () => {
        for (;;) {
          if (document.hidden) { await new Promise(r => document.addEventListener('visibilitychange', r, { once: true })); continue; }
          const t = performance.now();
          try {
            const r = await fetch('fg60://app/preview.jpg?n=' + (n++), { cache: 'no-store' });
            if (r.status === 200) {
              const b = await createImageBitmap(await r.blob());
              const s = Math.max(c.width / b.width, c.height / b.height), w = b.width * s, hh = b.height * s;
              g.drawImage(b, (c.width - w) / 2, (c.height - hh) / 2, w, hh); b.close();
              if (!shown) { shown = true; c.style.opacity = 1; tag.classList.add('on'); el.dispatchEvent(new CustomEvent('fg60-live', { bubbles: true })); }
            } else { if (shown) { shown = false; c.style.opacity = 0; tag.classList.remove('on'); } await sleep(250); }  // kein Bild / Ausgabe liegt darüber
          } catch (e) { await sleep(500); /* App liefert gerade kein Bild */ }
          await sleep(Math.max(0, (app.quiet ? 100 : 33) - (performance.now() - t)));
        }
      };
      c.style.opacity = 0;
      loop();
      return c;
    },
    /* Attrappen-Ampeln → Position für die echten Fensterknöpfe. */
    chrome(el) {
      if (!h || !el) return;
      const tell = () => { const r = el.getBoundingClientRect(); app.send('chrome', { x: r.left, y: r.top + r.height / 2 }); };
      el.style.visibility = 'hidden'; tell(); new ResizeObserver(tell).observe(el); addEventListener('resize', tell);
    }
  };
  if (h) {
    const root = document.documentElement;
    root.classList.add('fg60-app');
    /* Render-Budget: Das Spielbild auf dem anderen Monitor teilt sich die GPU mit diesem Fenster. Gemessen
       2026-12-08 (audi85, 90 fps auf 180 Hz): Glas-Theme sichtbar → pünktlich 88–90 % statt 98,7 %. Darum, solange die
       Ausgabe läuft: requestAnimationFrame höchstens 30×/s ohne Dauer-Displaylink (siehe unten),
       und nach 4 s ohne Maus/Tastatur im Fenster ruhen Dauer-Animationen (html.fg60-quiet). */
    // Solange die Ausgabe läuft, gehen rAF-Wünsche in eine Warteschlange; ein Timer weckt höchstens 30×/s (ruhig: 4×/s)
    // EINEN echten Frame, in dem alle gemeinsam laufen. Gemessen 2026-12-08: auch eine eingefrorene Seite mit Dauer-rAF
    // kostete 6,5 Punkte, ein stilles AppKit-Fenster 0.
    const nativeRAF = window.requestAnimationFrame.bind(window), nativeCancel = window.cancelAnimationFrame.bind(window);
    const queue = new Map();
    let nextId = 1e9, pending = false, lastRun = -1e9;
    const budgetMs = () => (app.state && app.state.running ? (app.quiet ? 250 : 1000 / 30) : 0);
    const flush = t => {
      pending = false; lastRun = performance.now();
      const cbs = [...queue.values()]; queue.clear();
      for (const f of cbs) { try { f(t); } catch (e) { app.send('log', 'theme: ' + (e && e.stack || e)); } }
    };
    window.requestAnimationFrame = cb => {
      const b = budgetMs();
      if (!b) return nativeRAF(cb);
      const id = nextId++; queue.set(id, cb);
      if (!pending) { pending = true; setTimeout(() => nativeRAF(flush), Math.max(0, lastRun + b - performance.now() - 2)); }
      return id;
    };
    window.cancelAnimationFrame = id => (id >= 1e9 ? queue.delete(id) : nativeCancel(id));
    const css = document.createElement('style');
    css.textContent = 'html.fg60-quiet *,html.fg60-quiet *::before,html.fg60-quiet *::after{animation-play-state:paused!important}'
      + '.fg60-live{transition:opacity .2s,filter .2s}html.fg60-paused .fg60-live{filter:brightness(.55)}'
      + '.fg60-paused-tag{position:absolute;z-index:2;pointer-events:none;width:max-content;height:auto;right:auto;bottom:auto;margin:0;transform:translate(-50%,-100%);padding:5px 12px;'
      + 'border-radius:999px;background:rgba(0,0,0,.6);color:rgba(255,255,255,.92);font:500 12px/16px -apple-system,system-ui,sans-serif;'
      + 'white-space:nowrap;opacity:0;transition:opacity .2s}html.fg60-paused .fg60-paused-tag.on{opacity:1}'
      + '@media (prefers-reduced-motion:reduce){.fg60-live,.fg60-paused-tag{transition:none}}';
    document.head.appendChild(css);
    let lastInput = performance.now();
    const wake = () => { lastInput = performance.now(); root.classList.remove('fg60-quiet'); };
    for (const e of ['pointermove', 'pointerdown', 'keydown', 'wheel']) addEventListener(e, wake, { passive: true, capture: true });
    setInterval(() => {
      const st = app.state || {};
      root.classList.toggle('fg60-paused', !!st.paused);
      const quiet = !!st.running && (!!st.paused || performance.now() - lastInput > 4000);
      root.classList.toggle('fg60-quiet', quiet);
      app.quiet = quiet;
    }, 500);
  }
  window.fg60App = app;
})();
