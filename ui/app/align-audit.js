/* fg60 Ausrichtungs-Audit für Themes (läuft in der Seite, kein Framework).
   Prüft jede Zeile aus Geschwister-Elementen (Flex-Zeilen, Grid-Zeilen) und jede Spalte:
     height     – Bedienelemente einer Zeile unterschiedlich hoch (> tol)
     center     – Bedienelemente/Kästen einer Zeile nicht auf einer Mittellinie (> tol)
     baseline   – Textgrundlinien in einer Zeile versetzt: gleiche Schriftgröße in Bedienelementen, ganze Zeile bei
                  align-items: baseline, oder ein Text-Label knapp (≤ nearMiss) neben der Grundlinie der Bedienelemente
     gap        – Abstand zwischen Geschwistern (waagrecht in Zeilen, senkrecht in Spalten) nicht aus der Skala
     overlap    – Geschwister überlappen (> 1 px); sichtbarer Text unter anderem Text oder fremdem Bedienelement (> 2 px)
     near-miss  – Kanten (links/rechts/oben/unten) zweier Bedienelemente derselben Gruppe fast, aber nicht ganz gleich
                  (tol < Δ ≤ nearMiss): das typische „1–3 px daneben“
     subpixel   – nur Info (zählt nicht): Box liegt nicht auf dem Gerätepixelraster
   Benutzung:
     <script src="../align-audit.js"></script> und alignAudit() in der Konsole, oder Seite mit ?audit öffnen
     (?audit=show zeichnet die Treffer rot ein). Ergebnis: {ok, count, issues[], stats}; bei ?audit zusätzlich
     console.log('[align-audit] {json}') und <pre id="align-audit-out"> (für chrome --dump-dom).
   Optionen: root, tol (0.5), scale, maxGap (64), nearMiss (3), controls, group, ignore ('[data-audit-ignore]'),
     neutralizeTransforms (true: gedrückte Tasten werden für die Messung nicht versetzt), subpixel (true), delay.
   Ausnahmen im Markup: data-audit-ignore (Element samt Inhalt auslassen), data-audit="control" (Kasten wie ein
     Bedienelement behandeln, z. B. eine LCD-Anzeige in der Kopfleiste), data-audit-group (eigene Gruppe für near-miss). */
(() => {
  'use strict';
  const DEF = {
    root: null, tol: 0.5, maxGap: 64, nearMiss: 3, subpixel: true, neutralizeTransforms: true, delay: 1500,
    scale: [0, 2, 4, 6, 8, 12, 16, 20, 24, 28, 32, 40, 48, 56, 64],
    controls: 'button, [role=button], [role=radio], [role=switch], [role=checkbox], [role=slider], [role=tab], [role=menuitem], ' +
      'input:not([type=hidden]), select, textarea, a[href], [data-audit=control]',
    group: 'header, section, footer, aside, nav, [role=dialog], [data-audit-group]',
    ignore: '[data-audit-ignore]'
  };

  function alignAudit(opts) {
    const o = Object.assign({}, DEF, opts || {});
    const root = o.root || document.querySelector('.win') || document.body;
    let style = null;
    if (o.neutralizeTransforms) {
      style = document.createElement('style');
      style.textContent = `:is(${o.controls}) { transform: none !important; transition: none !important; animation: none !important; }`;
      document.head.appendChild(style);
      void root.offsetHeight;
    }
    try { return run(o, root); } finally { if (style) style.remove(); }
  }

  function run(o, root) {
    const issues = [], info = [], seen = new Set();
    const visC = new Map(), rectC = new Map();
    const rect = el => { let r = rectC.get(el); if (!r) { r = el.getBoundingClientRect(); rectC.set(el, r); } return r; };
    const isCtl = el => el.matches(o.controls);
    const visible = el => {
      if (visC.has(el)) return visC.get(el);
      let ok = true;
      if (el.closest(o.ignore)) ok = false;
      else {
        const r = rect(el); if (r.width < 1 || r.height < 1) ok = false;
        for (let e = el; ok && e && e !== document.documentElement; e = e.parentElement) {
          const cs = getComputedStyle(e);
          if (cs.display === 'none' || cs.visibility === 'hidden' || cs.visibility === 'collapse' || +cs.opacity < 0.05) ok = false;
        }
      }
      visC.set(el, ok); return ok;
    };
    const boxed = el => {
      if (isCtl(el)) return true;
      const r = rect(el); if (r.height > 48 || r.width > 640) return false;
      const cs = getComputedStyle(el);
      const bg = cs.backgroundColor, hasBg = bg && !/rgba\(.*,\s*0\)$/.test(bg) && bg !== 'transparent';
      return hasBg || cs.backgroundImage !== 'none' || (parseFloat(cs.borderTopWidth) > 0 && cs.borderTopStyle !== 'none') || cs.boxShadow !== 'none';
    };
    const desc = el => {
      let s = el.tagName.toLowerCase();
      if (el.id) s += '#' + el.id;
      const cls = Array.from(el.classList).slice(0, 3); if (cls.length) s += '.' + cls.join('.');
      for (const a of ['data-act', 'data-pop', 'data-g', 'data-tog', 'data-hold', 'data-t', 'data-seg', 'aria-label', 'role']) {
        if (el.hasAttribute(a)) { s += `[${a}=${String(el.getAttribute(a)).slice(0, 24)}${el.dataset.v != null && a === 'data-g' ? '/' + el.dataset.v : ''}]`; break; }
      }
      const t = (el.textContent || '').trim().replace(/\s+/g, ' ').slice(0, 24); if (t) s += ` "${t}"`;
      return s;
    };
    const add = (type, msg, els, delta, sev) => {
      const key = type + '|' + els.map(desc).sort().join('|');
      if (seen.has(key)) return; seen.add(key);
      (sev === 'info' ? info : issues).push({ type, msg, els: els.map(desc), delta: delta == null ? null : Math.round(delta * 100) / 100, _els: els });
    };
    const onScale = g => o.scale.some(s => Math.abs(g - s) <= o.tol);
    const fmt = v => (Math.round(v * 100) / 100).toString();

    /* Grundlinie des ersten sichtbaren Texts in el (Range + Schriftmetrik aus canvas) */
    const cv = document.createElement('canvas').getContext('2d'), fmC = new Map();
    const baseline = el => {
      const w = document.createTreeWalker(el, NodeFilter.SHOW_TEXT, {
        acceptNode: n => (n.nodeValue.trim() && !n.parentElement.closest('svg,style,script') && visible(n.parentElement)) ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_REJECT
      });
      const n = w.nextNode(); if (!n) return null;
      const rg = document.createRange(); rg.selectNodeContents(n);
      const rs = rg.getClientRects(); if (!rs.length) return null;
      const r = rs[0], cs = getComputedStyle(n.parentElement), font = `${cs.fontStyle} ${cs.fontWeight} ${cs.fontSize} ${cs.fontFamily}`;
      let m = fmC.get(font); if (!m) { cv.font = font; const t = cv.measureText('Hxgé'); m = { a: t.fontBoundingBoxAscent, d: t.fontBoundingBoxDescent }; fmC.set(font, m); }
      return { y: r.bottom - m.d, size: parseFloat(cs.fontSize), el: n.parentElement };
    };

    /* In-flow-Kinder (display:contents wird aufgelöst) */
    const kids = el => {
      const out = [];
      for (const c of el.children) {
        const cs = getComputedStyle(c);
        if (cs.display === 'contents') { out.push(...kids(c)); continue; }
        if (cs.display === 'none' || cs.position === 'absolute' || cs.position === 'fixed') continue;
        if (/^(SCRIPT|STYLE|TEMPLATE)$/.test(c.tagName)) continue;
        out.push(c);
      }
      return out;
    };
    const isRowFlex = cs => /flex/.test(cs.display) && /^row/.test(cs.flexDirection);
    const isColFlex = cs => /flex/.test(cs.display) && /^column/.test(cs.flexDirection);
    const isGrid = cs => /grid/.test(cs.display);
    /* Zeilen bilden: Elemente, deren senkrechte Ausdehnung sich deutlich überlappt */
    /* Ein Element gehört zu einer Zeile, wenn seine Mitte im Bereich des ersten Elements (Keim) liegt und es kein
       Element der Zeile waagrecht überdeckt (im Grid übereinander liegende Zellen sind verschiedene Zeilen). */
    const hOver = (a, b) => Math.min(rect(a).right, rect(b).right) - Math.max(rect(a).left, rect(b).left) > 1;
    const vOver = (a, b) => Math.min(rect(a).bottom, rect(b).bottom) - Math.max(rect(a).top, rect(b).top) > 1;
    const lines = items => {
      const s = items.slice().sort((a, b) => rect(a).top - rect(b).top || rect(a).left - rect(b).left), out = [];
      for (const el of s) {
        const r = rect(el), c = (r.top + r.bottom) / 2;
        const ln = out.find(l => { const k = rect(l.items[0]); return c >= k.top - o.tol && c <= k.bottom + o.tol && !l.items.some(x => hOver(x, el)); });
        if (ln) { ln.items.push(el); ln.top = Math.min(ln.top, r.top); ln.bottom = Math.max(ln.bottom, r.bottom); }
        else out.push({ items: [el], top: r.top, bottom: r.bottom });
      }
      return out;
    };
    const cols = items => {
      const s = items.slice().sort((a, b) => rect(a).left - rect(b).left || rect(a).top - rect(b).top), out = [];
      for (const el of s) {
        const r = rect(el), c = (r.left + r.right) / 2;
        const cl = out.find(l => { const k = rect(l.items[0]); return c >= k.left - o.tol && c <= k.right + o.tol && !l.items.some(x => vOver(x, el)); });
        if (cl) { cl.items.push(el); cl.left = Math.min(cl.left, r.left); cl.right = Math.max(cl.right, r.right); }
        else out.push({ items: [el], left: r.left, right: r.right });
      }
      return out;
    };
    /* Zeile „flach machen“: Nicht-Bedienelemente, die selbst Flex-Zeilen auf derselben Linie sind, durch ihre Kinder ersetzen */
    const flatten = (items, top, bottom) => {
      const out = [];
      for (const el of items) {
        const cs = getComputedStyle(el);
        if (!isCtl(el) && el.getAttribute('data-audit') !== 'control' && isRowFlex(cs)) {
          const k = kids(el).filter(visible).filter(c => { const r = rect(c), m = (r.top + r.bottom) / 2; return m >= top - 1 && m <= bottom + 1; });
          if (k.length) { out.push(...flatten(k, top, bottom)); continue; }
        }
        out.push(el);
      }
      return out;
    };

    let nRows = 0;
    const containers = [root, ...root.querySelectorAll('*')].filter(el => !el.closest(o.ignore) && !el.closest('svg') && visible(el));
    for (const C of containers) {
      const cs = getComputedStyle(C), row = isRowFlex(cs), col = isColFlex(cs), grid = isGrid(cs);
      if (!row && !col && !grid) continue;
      const all = kids(C), vis = all.filter(visible);
      if (vis.length < 2) continue;
      const hidden = all.filter(e => !visible(e));
      /* unsichtbares Geschwister dazwischen (z. B. flex:1-Abstandhalter) → Abstand ist gewollt frei */
      const between = (a, b) => hidden.some(h => { const i = all.indexOf(h); return i > Math.min(all.indexOf(a), all.indexOf(b)) && i < Math.max(all.indexOf(a), all.indexOf(b)); });
      /* waagrechte Zeilen */
      if (row || grid) {
        for (const ln of lines(vis)) {
          if (ln.items.length < 2) continue;
          nRows++;
          const flat = flatten(ln.items, ln.top, ln.bottom);
          const ctl = flat.filter(e => isCtl(e) || e.getAttribute('data-audit') === 'control');
          const box = flat.filter(boxed);
          if (ctl.length >= 2) {
            const hs = ctl.map(e => rect(e).height), lo = Math.min(...hs), hi = Math.max(...hs);
            if (hi - lo > o.tol) add('height', `Höhen in einer Zeile: ${ctl.map((e, i) => fmt(hs[i])).join(' / ')} px`, ctl, hi - lo);
          }
          if (box.length >= 2) {
            const cs2 = box.map(e => { const r = rect(e); return (r.top + r.bottom) / 2; }), lo = Math.min(...cs2), hi = Math.max(...cs2);
            if (hi - lo > o.tol) add('center', `Mittellinien versetzt: ${box.map((e, i) => fmt(cs2[i] - lo)).join(' / ')} px`, box, hi - lo);
          }
          /* Grundlinien */
          const bl = flat.map(e => ({ e, b: baseline(e) })).filter(x => x.b);
          const ctlB = bl.filter(x => isCtl(x.e));
          const bySize = {};
          ctlB.forEach(x => { (bySize[x.b.size] = bySize[x.b.size] || []).push(x); });
          Object.values(bySize).forEach(g => {
            if (g.length < 2) return;
            const ys = g.map(x => x.b.y), lo = Math.min(...ys), hi = Math.max(...ys);
            if (hi - lo > o.tol) add('baseline', `Grundlinien (Bedienelemente ${g[0].b.size} px): ${ys.map(y => fmt(y - lo)).join(' / ')} px`, g.map(x => x.e), hi - lo);
          });
          if (/baseline/.test(cs.alignItems) && row) {
            const ys = bl.map(x => x.b.y), lo = Math.min(...ys), hi = Math.max(...ys);
            if (bl.length >= 2 && hi - lo > o.tol) add('baseline', `align-items: baseline, aber Grundlinien ${ys.map(y => fmt(y - lo)).join(' / ')} px`, bl.map(x => x.e), hi - lo);
          }
          if (ctlB.length) {
            const ref = ctlB[0].b.y;
            bl.filter(x => !isCtl(x.e) && !x.e.closest(o.controls)).forEach(x => {
              const d = Math.abs(x.b.y - ref);
              if (d > o.tol && d <= o.nearMiss) add('baseline', `Text-Label ${fmt(d)} px neben der Grundlinie des Bedienelements`, [x.e, ctlB[0].e], d);
            });
          }
          /* waagrechte Abstände zwischen direkten Kindern (nicht bei verteiltem Raum: justify-content space-*) */
          if (row && /space-/.test(cs.justifyContent)) continue;
          const s = ln.items.slice().sort((a, b) => rect(a).left - rect(b).left);
          for (let i = 1; i < s.length; i++) {
            const a = s[i - 1], b = s[i], g = rect(b).left - rect(a).right;
            if (g < -1) { add('overlap', `überlappen waagrecht um ${fmt(-g)} px`, [a, b], -g); continue; }
            if (g > o.maxGap || between(a, b)) continue;
            if (!onScale(g)) add('gap', `waagrechter Abstand ${fmt(g)} px nicht in der Skala`, [a, b], g);
          }
        }
      }
      /* senkrechte Abstände in Spalten */
      if (col || grid) {
        for (const cl of cols(vis)) {
          if (cl.items.length < 2 || (col && /space-/.test(cs.justifyContent)) || (grid && /space-/.test(cs.alignContent))) continue;
          const s = cl.items.slice().sort((a, b) => rect(a).top - rect(b).top);
          for (let i = 1; i < s.length; i++) {
            const a = s[i - 1], b = s[i], g = rect(b).top - rect(a).bottom;
            if (g < -1) { add('overlap', `überlappen senkrecht um ${fmt(-g)} px`, [a, b], -g); continue; }
            if (g > o.maxGap || between(a, b)) continue;
            if (!onScale(g)) add('gap', `senkrechter Abstand ${fmt(g)} px nicht in der Skala`, [a, b], g);
          }
        }
      }
    }

    /* Verdeckt: sichtbarer Text unter anderem Text oder einem fremden Bedienelement, egal wie positioniert
       (absolut gesetzte Leisten fallen durch die Geschwister-Prüfung oben). Gemessen wird die Textfläche selbst,
       beschnitten von Vorfahren mit overflow ≠ visible (Roll-Ziffern zeigen nur ihre sichtbare Ziffer). */
    {
      const clipC = new Map();
      const clipOf = el => {
        if (clipC.has(el)) return clipC.get(el);
        let c = { l: -1e9, t: -1e9, r: 1e9, b: 1e9 };
        for (let e = el; e && e !== document.documentElement; e = e.parentElement) {
          const cs = getComputedStyle(e);
          if (cs.overflowX !== 'visible' || cs.overflowY !== 'visible') {
            const r = e.getBoundingClientRect();
            c = { l: Math.max(c.l, r.left), t: Math.max(c.t, r.top), r: Math.min(c.r, r.right), b: Math.min(c.b, r.bottom) };
          }
        }
        clipC.set(el, c); return c;
      };
      const cut = (r, c) => ({ l: Math.max(r.left, c.l), t: Math.max(r.top, c.t), r: Math.min(r.right, c.r), b: Math.min(r.bottom, c.b) });
      const texts = [], tw = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
      while (tw.nextNode()) {
        const n = tw.currentNode, p = n.parentElement;
        if (!p || !n.data.trim() || p.closest('script,style,svg,.align-audit-mark') || !visible(p)) continue;
        const rg = document.createRange(); rg.selectNodeContents(n);
        // Schriftbox (Ober-/Unterlänge) ist höher als die Zeile: auf ~0,8 × Schriftgröße um die Mitte kürzen
        const rr = rg.getBoundingClientRect(), fs = parseFloat(getComputedStyle(p).fontSize) || 12, pad = Math.max(0, (rr.height - 0.8 * fs) / 2);
        const b = cut({ left: rr.left, right: rr.right, top: rr.top + pad, bottom: rr.bottom - pad }, clipOf(p));
        if (b.r - b.l >= 2 && b.b - b.t >= 2) texts.push({ n, p, b });
      }
      const ctlBoxes = [...root.querySelectorAll(o.controls)].filter(e => visible(e) && !e.closest('svg'))
        .map(e => ({ e, b: cut(rect(e), clipOf(e.parentElement || e)) })).filter(x => x.b.r - x.b.l >= 2 && x.b.b - x.b.t >= 2);
      const ov = (a, b) => Math.min(a.r, b.r) - Math.max(a.l, b.l) > 2 && Math.min(a.b, b.b) - Math.max(a.t, b.t) > 2;
      for (let i = 0; i < texts.length; i++) {
        const A = texts[i];
        for (let j = i + 1; j < texts.length; j++) {
          const B = texts[j];
          if (ov(A.b, B.b)) add('overlap', `Text liegt über Text: „${A.n.data.trim().slice(0, 20)}“ / „${B.n.data.trim().slice(0, 20)}“`, [A.p, B.p], Math.min(A.b.r, B.b.r) - Math.max(A.b.l, B.b.l));
        }
        for (const C of ctlBoxes) {
          if (C.e.contains(A.p) || A.p.contains(C.e) || !ov(A.b, C.b)) continue;
          add('overlap', `Text „${A.n.data.trim().slice(0, 20)}“ liegt unter einem Bedienelement`, [A.p, C.e], Math.min(A.b.r, C.b.r) - Math.max(A.b.l, C.b.l));
        }
      }
    }

    /* Kanten fast gleich (je Gruppe) */
    const ctls = [...root.querySelectorAll('*')].filter(e => (isCtl(e) || e.getAttribute('data-audit') === 'control') && visible(e) && !e.closest('svg'));
    const groups = new Map();
    ctls.forEach(e => { const g = e.parentElement && e.parentElement.closest(o.group) || root; if (!groups.has(g)) groups.set(g, []); groups.get(g).push(e); });
    groups.forEach(list => {
      for (let i = 0; i < list.length; i++) for (let j = i + 1; j < list.length; j++) {
        const a = list[i], b = list[j];
        if (a.contains(b) || b.contains(a)) continue;
        const ra = rect(a), rb = rect(b);
        /* nur Nachbarn vergleichen: oben/unten bei waagrechtem Abstand ≤ 64, links/rechts bei senkrechtem Abstand ≤ 64 */
        const hGap = Math.max(ra.left, rb.left) - Math.min(ra.right, rb.right), vGap = Math.max(ra.top, rb.top) - Math.min(ra.bottom, rb.bottom);
        [['left', 'linke'], ['right', 'rechte'], ['top', 'obere'], ['bottom', 'untere']].forEach(([k, name]) => {
          if ((k === 'top' || k === 'bottom') ? hGap > 64 : vGap > 64) return;
          const d = Math.abs(ra[k] - rb[k]);
          if (d > o.tol && d <= o.nearMiss) add('near-miss', `${name} Kanten ${fmt(d)} px auseinander`, [a, b], d);
        });
      }
    });

    /* Pixelraster (Info) */
    if (o.subpixel) {
      const px = 1 / (window.devicePixelRatio || 1);
      ctls.forEach(e => {
        const r = rect(e), off = v => Math.abs(v / px - Math.round(v / px)) > 0.02;
        if (off(r.left) || off(r.top) || off(r.width) || off(r.height)) add('subpixel', `Box nicht auf dem Pixelraster (${fmt(r.left)}, ${fmt(r.top)}, ${fmt(r.width)}×${fmt(r.height)})`, [e], null, 'info');
      });
    }

    const res = { ok: issues.length === 0, count: issues.length, issues: issues.map(({ _els, ...x }) => x), info: info.map(({ _els, ...x }) => x),
      stats: { rows: nRows, controls: ctls.length, root: desc(root), size: `${innerWidth}×${innerHeight}` } };
    Object.defineProperty(res, 'elements', { value: issues.map(x => x._els), enumerable: false });
    return res;
  }

  function show(res) {
    document.querySelectorAll('.align-audit-mark').forEach(e => e.remove());
    (res.elements || []).forEach((els, i) => els.forEach(el => {
      const r = el.getBoundingClientRect(), d = document.createElement('div');
      d.className = 'align-audit-mark'; d.title = res.issues[i].type + ': ' + res.issues[i].msg;
      Object.assign(d.style, { position: 'fixed', left: r.left + 'px', top: r.top + 'px', width: r.width + 'px', height: r.height + 'px',
        outline: '1px solid #FF2D55', background: 'rgba(255,45,85,.12)', zIndex: 99999, pointerEvents: 'none' });
      document.body.appendChild(d);
    }));
  }

  function report(res) {
    const out = JSON.stringify(res);
    console.log('[align-audit] ' + out);
    if (res.count) console.table(res.issues.map(x => ({ type: x.type, delta: x.delta, msg: x.msg, a: x.els[0], b: x.els[1] || '' })));
    let pre = document.getElementById('align-audit-out');
    if (!pre) { pre = document.createElement('pre'); pre.id = 'align-audit-out'; pre.hidden = true; document.body.appendChild(pre); }
    pre.textContent = out;
  }

  window.alignAudit = alignAudit;
  window.alignAudit.show = show;
  window.alignAudit.report = report;
  const m = location.search.match(/[?&]audit(?:=([^&]*))?(?:&|$)/);
  if (m) {
    const go = () => setTimeout(() => {
      const res = alignAudit(); report(res); if (m[1] === 'show') show(res);
    }, DEF.delay);
    if (document.readyState === 'complete') go(); else addEventListener('load', go);
  }
})();
