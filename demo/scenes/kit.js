/* LinkUp demo kit — clock-driven motion. No @keyframes, no requestAnimationFrame, no Date:
   every frame is a pure function of `t`, which the renderer passes in the URL (`?t=`). */
(function () {
  'use strict';

  const LU = (window.LU = window.LU || {});
  LU.ready = false;

  // ---- math -------------------------------------------------------------------------------
  const clamp = (v, a = 0, b = 1) => (v < a ? a : v > b ? b : v);
  LU.clamp = clamp;
  LU.lerp = (a, b, p) => a + (b - a) * p;
  LU.seg = (t, t0, t1) => (t1 <= t0 ? (t >= t1 ? 1 : 0) : clamp((t - t0) / (t1 - t0)));
  LU.smoothstep = (p) => p * p * (3 - 2 * p);

  // Deliberate easings only: no bounce, no elastic.
  LU.ease = {
    linear: (p) => p,
    outCubic: (p) => 1 - Math.pow(1 - p, 3),
    outQuart: (p) => 1 - Math.pow(1 - p, 4),
    outQuint: (p) => 1 - Math.pow(1 - p, 5),
    outExpo: (p) => (p >= 1 ? 1 : 1 - Math.pow(2, -10 * p)),
    inOutCubic: (p) => (p < 0.5 ? 4 * p * p * p : 1 - Math.pow(-2 * p + 2, 3) / 2),
    inOutQuint: (p) => (p < 0.5 ? 16 * p * p * p * p * p : 1 - Math.pow(-2 * p + 2, 5) / 2),
    inCubic: (p) => p * p * p,
    outSine: (p) => Math.sin((p * Math.PI) / 2),
  };

  /** eased 0..1 progress of the window [t0, t1] at clock t */
  LU.at = (t, t0, t1, ease = LU.ease.outCubic) => ease(LU.seg(t, t0, t1));

  /** staggered eased progress: item i of n, each starting `gap` after the previous */
  LU.stagger = (t, t0, i, gap = 0.08, dur = 0.7, ease = LU.ease.outQuint) =>
    LU.at(t, t0 + i * gap, t0 + i * gap + dur, ease);

  LU.pad = (n, w = 2) => String(n).padStart(w, '0');

  // ---- DOM helpers ------------------------------------------------------------------------
  LU.$ = (sel, root = document) => root.querySelector(sel);
  LU.$$ = (sel, root = document) => Array.from(root.querySelectorAll(sel));
  LU.el = (tag, cls, parent) => {
    const n = document.createElement(tag);
    if (cls) n.className = cls;
    if (parent) parent.appendChild(n);
    return n;
  };
  LU.css = (el, styles) => { Object.assign(el.style, styles); return el; };

  /** Split text into per-word spans so a headline can be staggered word by word. */
  LU.words = (el) => {
    const words = el.textContent.trim().split(/\s+/);
    el.textContent = '';
    return words.map((w) => {
      const s = LU.el('span', 'w', el);
      s.textContent = w;
      s.style.display = 'inline-block';
      s.style.willChange = 'transform,opacity';
      return s;
    });
  };

  /** Mask reveal: the line slides up out of its own baseline while fading in. */
  LU.reveal = (el, p, opts = {}) => {
    const dy = opts.dy ?? 26;
    const from = opts.from ?? 1;
    el.style.opacity = String(from * p);
    el.style.transform = `translate3d(0, ${(1 - p) * dy}px, 0)`;
    return p;
  };

  /** Clip wipe reveal, left to right. Cheaper than mask-image and always crisp. */
  LU.wipe = (el, p) => {
    el.style.clipPath = `inset(0 ${(1 - p) * 100}% 0 0)`;
    el.style.opacity = p > 0 ? '1' : '0';
    return p;
  };

  /** Counter that settles on its final value: used for codes, counts, byte lengths. */
  LU.count = (t, t0, t1, from, to, decimals = 0) => {
    const p = LU.at(t, t0, t1, LU.ease.outQuart);
    const v = LU.lerp(from, to, p);
    return decimals ? v.toFixed(decimals) : String(Math.round(v));
  };

  /** Shrink `el` font-size until it fits `maxWidth` (typography that never overflows). */
  LU.fit = (el, maxWidth, maxSize = 400, minSize = 24) => {
    el.style.display = 'inline-block'; // measure the glyphs, not the block
    let lo = minSize, hi = maxSize, best = minSize;
    for (let i = 0; i < 22; i++) {
      const mid = (lo + hi) / 2;
      el.style.fontSize = `${mid}px`;
      if (el.getBoundingClientRect().width <= maxWidth) { best = mid; lo = mid; }
      else hi = mid;
    }
    el.style.fontSize = `${Math.floor(best)}px`;
    return Math.floor(best);
  };

  // ---- canvas helpers ---------------------------------------------------------------------
  LU.canvas = (parent, w, h) => {
    const c = LU.el('canvas', null, parent);
    c.width = w; c.height = h;
    c.style.width = `${w}px`; c.style.height = `${h}px`;
    c.style.position = 'absolute';
    const ctx = c.getContext('2d');
    ctx.textBaseline = 'middle';
    return { canvas: c, ctx };
  };

  LU.hexA = (hex, alpha) => {
    const h = hex.replace('#', '');
    const n = parseInt(h.length === 3 ? h.replace(/(.)/g, '$1$1') : h, 16);
    return `rgba(${(n >> 16) & 255},${(n >> 8) & 255},${n & 255},${alpha})`;
  };

  // ---- clock ------------------------------------------------------------------------------
  /** The clock comes from the URL: `?t=1.200000` or `#t=1.200000`. */
  LU.clockFromUrl = () => {
    const q = new URLSearchParams(location.search).get('t');
    const h = /[#&]t=(-?[\d.]+)/.exec(location.hash);
    const raw = q != null ? parseFloat(q) : h ? parseFloat(h[1]) : 0;
    return Number.isFinite(raw) ? raw : 0;
  };

  /**
   * LU.init({ cut, duration, fps, setup(elapsedSeconds) -> renderAt(t) })
   * `setup` builds the DOM once; the function it returns is called for every frame.
   */
  LU.init = (config) => {
    LU.cut = config.cut;
    LU.duration = config.duration;
    LU.fps = config.fps;
    const draw = config.setup(LU.$('.stage'));
    LU.renderAt = (t) => {
      const tt = clamp(t, 0, LU.duration);
      draw(tt);
      return true;
    };
    const first = () => {
      LU.renderAt(LU.clockFromUrl());
      LU.ready = true; // only after fonts are laid out: the renderer waits on this
    };
    const go = () => {
      if (document.fonts && document.fonts.ready) document.fonts.ready.then(first);
      else first();
    };
    window.addEventListener('hashchange', () => LU.renderAt(LU.clockFromUrl()));
    if (document.readyState === 'complete') go();
    else window.addEventListener('load', go);
  };
})();
