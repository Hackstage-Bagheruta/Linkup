/* Hero cut — 30 s, 1080x1920. Seven beats, all driven by the URL clock. */
(function () {
  'use strict';
  const D = window.LU_DATA;
  const W = 1080, H = 1920;

  const BEAT = {
    b1: [0.00, 3.40],
    b2: [3.40, 6.60],
    b3: [6.60, 12.40],
    b4: [12.40, 17.20],
    b5: [17.20, 21.60],
    b6: [21.60, 26.00],
    b7: [26.00, 30.00],
  };

  const CARDS = [
    { sel: '#c1', in: BEAT.b1[0], out: BEAT.b1[1] },
    { sel: '#c2', in: BEAT.b2[0], out: BEAT.b2[1] },
    { sel: '#c3', in: BEAT.b3[0], out: BEAT.b3[1] },
    { sel: '#c4', in: BEAT.b4[0], out: BEAT.b4[1] },
    { sel: '#c5', in: BEAT.b5[0], out: BEAT.b5[1] },
    { sel: '#c6', in: BEAT.b6[0], out: BEAT.b6[1] },
  ];
  const inBeat = (t, b) => t >= b[0] && t < b[1];

  // The REPORT payload from docs/spec/LOW-6.md §2.2 — printed on screen so the integer code
  // and the absence of a severity field are both checkable, not just asserted.
  const WIRE_ROWS = [
    ['0', 'u8', 'key_id = 0x00', 0],
    ['1', 'u8', 'kind = 0x03', 0],
    ['2', 'u8', 'ver = 0x01', 0],
    ['3', 'u8', 'category 0..9', 1],
    ['4', 'i32', 'lat_e6', 0],
    ['8', 'i32', 'lon_e6', 0],
    ['12', 'b[32]', 'reporter_pk', 0],
  ];

  LU.init({
    cut: 'hero',
    duration: 30,
    fps: 30,
    setup(stage) {
      const { ctx, canvas } = LU.canvas(stage, W, H);
      stage.insertBefore(canvas, stage.querySelector('.copy'));

      const fitMap = [
        ['#b1a', 936, 320], ['#b1b', 936, 320],
        ['#b2a', 936, 236], ['#b2b', 936, 236],
        ['#b3a', 936, 132], ['#b3b', 936, 110],
        ['#b4a', 936, 208], ['#b4b', 936, 176],
        ['#b5a', 936, 126], ['#b5b', 936, 190],
        ['#b6a', 936, 126], ['#b6b', 936, 176],
        ['#wm', 940, 400],
      ];
      for (const [sel, w, max] of fitMap) LU.fit(LU.$(sel), w, max, 40);

      // ---- LOW-6 tiles: integer codes 0..9, threshold = Yes confirmations ---------------
      const tiles = LU.$('#tiles');
      const tileEls = D.categories.map((c) => {
        const el = LU.el('div', 'tile', tiles);
        el.innerHTML = `<span class="code">${c.code}</span><span class="nm">${c.deskLabel}</span><span class="th">≥${c.threshold}</span>`;
        if (c.code === 3) el.style.borderColor = 'rgba(226,76,248,.55)';
        if (c.code === 1 || c.code === 4) el.style.borderColor = 'rgba(255,106,96,.45)';
        return el;
      });

      // ---- wire panel -------------------------------------------------------------------
      const wire = LU.$('#wire');
      wire.innerHTML = `<div class="hd"><span>REPORT · kind <b>0x03</b></span><span>${D.wire.reportPayload} B payload · ${D.wire.frameAtHop0} B frame</span></div>
        <table>${WIRE_ROWS.map(([o, ty, f, on]) => `<tr><td class="off">${o}</td><td class="ty">${ty}</td><td class="f${on ? ' on' : ''}">${f}</td></tr>`).join('')}</table>`;

      // ---- chips ------------------------------------------------------------------------
      const chips = LU.$('#chips');
      const chipHop = LU.el('div', 'pill accent-soft mono', chips); chipHop.textContent = 'hop 2 / 2';
      const chipRelay = LU.el('div', 'pill violet', chips); chipRelay.textContent = 'via 2 phones';
      const chipDone = LU.el('div', 'pill violet', chips); chipDone.textContent = '✓✓ Delivered';

      // ---- deterministic dot field ------------------------------------------------------
      const COLS = 14, ROWS = 15;
      const dots = [];
      const hash = (i) => {
        let x = (i * 2654435761) >>> 0;
        x ^= x >>> 15; x = (x * 2246822519) >>> 0; x ^= x >>> 13;
        return (x >>> 0) / 4294967296;
      };
      for (let r = 0; r < ROWS; r++) {
        for (let c = 0; c < COLS; c++) {
          const i = r * COLS + c;
          dots.push({
            x: 128 + c * 64 + (hash(i) - 0.5) * 18,
            y: 780 + r * 68 + (hash(i + 9999) - 0.5) * 18,
            i,
            dist: Math.hypot((c - (COLS - 1) / 2) / COLS, (r - (ROWS - 1) / 2) / ROWS),
            hue: hash(i + 77),
          });
        }
      }

      // ---- relay geometry ---------------------------------------------------------------
      const A = [148, 1180], B = [540, 968], C = [932, 1180];
      const arc = (p0, p1, lift) => [(p0[0] + p1[0]) / 2, (p0[1] + p1[1]) / 2 - lift];
      const qpt = (p0, cp, p1, p) => {
        const u = 1 - p;
        return [u * u * p0[0] + 2 * u * p * cp[0] + p * p * p1[0], u * u * p0[1] + 2 * u * p * cp[1] + p * p * p1[1]];
      };
      const cpAB = arc(A, B, 150), cpBC = arc(B, C, 150);
      const cpCB = arc(C, B, 150), cpBA = arc(B, A, 150);

      // ---- radar + heat -----------------------------------------------------------------
      const RX = 540, RY = 1196, RR = 348;
      const crowdColor = ['#00FF00', '#00FF00', '#FFE14D', '#FF9F1C', '#FF3B30'];
      const zonePolys = new Map(D.heatZones.map((z) => [z.slug, z.polygon]));
      // Frame the site, not the approach roads: roads and the far camping field would zoom us out.
      const core = D.map.features.filter((f) => !['path', 'fence', 'camping'].includes(f.kind));

      // ---- drawing helpers --------------------------------------------------------------
      function drawDots(t, mode) {
        for (const d of dots) {
          let a;
          if (mode === 'dying') {
            const p = LU.at(t, 0.2 + d.dist * 1.9, 1.15 + d.dist * 1.9, LU.ease.inOutCubic);
            a = 0.55 * (1 - p) + 0.05;
          } else {
            const p = LU.at(t, 3.42 + d.dist * 0.9, 3.9 + d.dist * 0.9, LU.ease.outCubic);
            a = 0.05 + 0.30 * p;
          }
          ctx.beginPath();
          ctx.arc(d.x, d.y, 3.2, 0, Math.PI * 2);
          ctx.fillStyle = `rgba(0,255,0,${a.toFixed(4)})`;
          ctx.fill();
          if (mode === 'alive' && d.i % 4 === 0) {
            // one advert ring per fourth dot: 0.42 Hz, far below the 3 Hz flash ceiling
            const ph = ((t - 3.4) / 2.4 + d.hue) % 1;
            if (t > 3.9 && ph > 0) {
              ctx.beginPath();
              ctx.arc(d.x, d.y, 4 + ph * 28, 0, Math.PI * 2);
              ctx.strokeStyle = `rgba(0,255,0,${(0.20 * (1 - ph)).toFixed(4)})`;
              ctx.lineWidth = 1.4;
              ctx.stroke();
            }
          }
        }
      }

      function node(pt, label, role, ud) {
        const r = 74;
        ctx.beginPath();
        ctx.arc(pt[0], pt[1], r, 0, Math.PI * 2);
        ctx.fillStyle = 'rgba(255,255,255,0.045)';
        ctx.fill();
        ctx.strokeStyle = ud ? 'rgba(226,76,248,0.75)' : 'rgba(255,255,255,0.16)';
        ctx.lineWidth = ud ? 2 : 1.4;
        ctx.stroke();
        ctx.textAlign = 'center';
        ctx.fillStyle = ud ? '#E24CF8' : 'rgba(255,255,255,0.94)';
        ctx.font = '700 16px Inter, sans-serif';
        ctx.letterSpacing = '3px';
        ctx.fillText(label.toUpperCase(), pt[0], pt[1] - 2);
        ctx.fillStyle = 'rgba(255,255,255,0.40)';
        ctx.font = '600 12px Inter, sans-serif';
        ctx.letterSpacing = '2.2px';
        ctx.fillText(role.toUpperCase(), pt[0], pt[1] + 22);
        ctx.letterSpacing = '0px';
      }

      function packet(pt, hop) {
        const w = 126, h = 68, r = 16;
        const x = pt[0] - w / 2, y = pt[1] - h / 2;
        ctx.beginPath();
        ctx.moveTo(x + r, y);
        ctx.arcTo(x + w, y, x + w, y + h, r);
        ctx.arcTo(x + w, y + h, x, y + h, r);
        ctx.arcTo(x, y + h, x, y, r);
        ctx.arcTo(x, y, x + w, y, r);
        ctx.closePath();
        ctx.fillStyle = 'rgba(0,255,0,0.16)';
        ctx.fill();
        ctx.strokeStyle = 'rgba(0,255,0,0.9)';
        ctx.lineWidth = 1.8;
        ctx.stroke();
        ctx.fillStyle = '#00FF00';
        ctx.font = '600 16px "JetBrains Mono", monospace';
        ctx.textAlign = 'center';
        ctx.fillText(`hop ${hop}`, pt[0], pt[1] + 6);
      }

      function dashedArc(p0, cp, p1, prog, alpha) {
        ctx.save();
        ctx.setLineDash([3, 8]);
        ctx.beginPath();
        ctx.moveTo(p0[0], p0[1]);
        ctx.quadraticCurveTo(cp[0], cp[1], p1[0], p1[1]);
        ctx.strokeStyle = `rgba(255,255,255,${0.15 * alpha})`;
        ctx.lineWidth = 1.3;
        ctx.stroke();
        ctx.restore();
        if (prog > 0) {
          ctx.beginPath();
          const steps = 30;
          const upto = Math.round(steps * Math.min(prog, 1));
          for (let i = 0; i <= upto; i++) {
            const q = qpt(p0, cp, p1, i / steps);
            if (i === 0) ctx.moveTo(q[0], q[1]); else ctx.lineTo(q[0], q[1]);
          }
          ctx.strokeStyle = 'rgba(0,255,0,0.6)';
          ctx.lineWidth = 2.6;
          ctx.stroke();
        }
      }

      function pulse(pt, t, t0, rgb) {
        if (t < t0 || t > t0 + 1.1) return;
        const p = (t - t0) / 1.1;
        ctx.beginPath();
        ctx.arc(pt[0], pt[1], 76 + p * 88, 0, Math.PI * 2);
        ctx.strokeStyle = `rgba(${rgb},${(0.6 * (1 - p)).toFixed(3)})`;
        ctx.lineWidth = 2.2;
        ctx.stroke();
      }

      function hopNote(pt, text) {
        ctx.font = '600 13px "JetBrains Mono", monospace';
        ctx.textAlign = 'center';
        ctx.fillStyle = 'rgba(255,255,255,0.34)';
        ctx.fillText(text, pt[0], pt[1]);
      }

      // ---- beats ------------------------------------------------------------------------
      function drawRelay(t) {
        ctx.save();
        ctx.globalAlpha = LU.at(t, 6.62, 7.2, LU.ease.outCubic);
        const pAB = LU.at(t, 6.95, 8.05, LU.ease.inOutCubic);
        const pBC = LU.at(t, 8.95, 10.05, LU.ease.inOutCubic);
        dashedArc(A, cpAB, B, pAB, 1);
        dashedArc(B, cpBC, C, pBC, 1);
        dashedArc(C, cpCB, B, LU.at(t, 10.7, 11.3, LU.ease.inOutCubic), 0.85);
        dashedArc(B, cpBA, A, LU.at(t, 11.35, 11.95, LU.ease.inOutCubic), 0.85);

        hopNote([344, 1016], '+8 B');
        hopNote([736, 1016], '+8 B');

        node(A, 'Alex', 'sends', false);
        node(B, 'Sam', 'relays', false);
        node(C, 'Mia', 'receives', t >= 10.05);

        if (t >= 6.95 && t < 8.05) packet(qpt(A, cpAB, B, pAB), 0);
        else if (t >= 8.05 && t < 8.95) packet(B, 1);
        else if (t >= 8.95 && t < 10.05) packet(qpt(B, cpBC, C, pBC), 1);
        pulse(C, t, 10.05, '0,255,0');

        if (t >= 10.7 && t < 11.3) {
          const q = qpt(C, cpCB, B, LU.at(t, 10.7, 11.3, LU.ease.inOutCubic));
          ctx.beginPath(); ctx.arc(q[0], q[1], 8, 0, Math.PI * 2);
          ctx.fillStyle = 'rgba(226,76,248,0.95)'; ctx.fill();
        }
        if (t >= 11.35 && t < 11.95) {
          const q = qpt(B, cpBA, A, LU.at(t, 11.35, 11.95, LU.ease.inOutCubic));
          ctx.beginPath(); ctx.arc(q[0], q[1], 8, 0, Math.PI * 2);
          ctx.fillStyle = 'rgba(226,76,248,0.95)'; ctx.fill();
        }
        pulse(A, t, 11.95, '226,76,248');

        // the wire arithmetic, straight from docs/SPEC.md §5.1/§5.2
        ctx.globalAlpha = LU.at(t, 7.4, 8.1, LU.ease.outCubic) * 0.42;
        ctx.font = '600 13px "JetBrains Mono", monospace';
        ctx.textAlign = 'center';
        ctx.fillStyle = 'rgba(255,255,255,0.8)';
        ctx.fillText(`${D.wire.header} B header · ${D.wire.hopTrace} B per hop · ${D.wire.maxFrame} B frame cap`, 540, 1512);
        ctx.restore();
      }

      function drawRadar(t) {
        ctx.save();
        ctx.globalAlpha = LU.at(t, 12.42, 12.95, LU.ease.outCubic);

        ctx.beginPath();
        ctx.arc(RX, RY, RR, 0, Math.PI * 2);
        ctx.fillStyle = 'rgba(0,255,0,0.02)';
        ctx.fill();

        for (const band of D.bands) {
          const r = RR * band.frac;
          ctx.beginPath();
          ctx.arc(RX, RY, r, 0, Math.PI * 2);
          ctx.strokeStyle = band.frac === 1 ? 'rgba(0,255,0,0.32)' : 'rgba(0,255,0,0.17)';
          ctx.lineWidth = 1.2;
          ctx.stroke();
          ctx.fillStyle = 'rgba(255,255,255,0.44)';
          ctx.font = '700 12px Inter, sans-serif';
          ctx.letterSpacing = '3px';
          ctx.textAlign = 'center';
          ctx.fillText(band.label.toUpperCase(), RX, RY - r + 19);
          ctx.letterSpacing = '0px';
        }

        // sweep — one revolution per 4 s, 0.25 Hz
        const ang = ((t - 12.4) / 4.0) * Math.PI * 2 - Math.PI / 2;
        const wedge = 0.7;
        for (let i = 0; i < 30; i++) {
          const p = i / 30;
          ctx.beginPath();
          ctx.moveTo(RX, RY);
          ctx.arc(RX, RY, RR, ang - wedge * p, ang - wedge * (p - 1 / 30));
          ctx.closePath();
          ctx.fillStyle = `rgba(0,255,0,${(0.24 * (1 - p) * (1 - p)).toFixed(4)})`;
          ctx.fill();
        }
        ctx.beginPath();
        ctx.moveTo(RX, RY);
        ctx.lineTo(RX + Math.cos(ang) * RR, RY + Math.sin(ang) * RR);
        ctx.strokeStyle = 'rgba(0,255,0,0.6)';
        ctx.lineWidth = 1.8;
        ctx.stroke();

        // unpaired phones sit on distance slots — no bearing is invented for them
        for (const [rf, af] of [[0.66, 0.5], [0.92, 2.35], [0.5, 4.35], [1.55, 3.1], [2.25, 0.85]]) {
          ctx.beginPath();
          ctx.arc(RX + Math.cos(af) * RR * rf, RY + Math.sin(af) * RR * rf, 5, 0, Math.PI * 2);
          ctx.fillStyle = 'rgba(255,255,255,0.28)';
          ctx.fill();
        }

        const k = LU.at(t, 13.25, 16.15, LU.ease.inOutCubic);
        const radial = LU.lerp(0.80, 0.10, k);
        const bx = RX + Math.cos(-0.62) * RR * radial;
        const by = RY + Math.sin(-0.62) * RR * radial;
        ctx.beginPath(); ctx.arc(bx, by, 30, 0, Math.PI * 2);
        ctx.fillStyle = 'rgba(226,76,248,0.13)'; ctx.fill();
        ctx.beginPath(); ctx.arc(bx, by, 12, 0, Math.PI * 2);
        ctx.fillStyle = '#E24CF8'; ctx.fill();

        let word = 'NEARBY';
        if (radial <= 0.33) word = 'VERY CLOSE';
        if (radial <= 0.12) word = 'ABOUT 1 M';
        ctx.font = '800 19px Inter, sans-serif';
        ctx.letterSpacing = '1.4px';
        const tw = ctx.measureText(word).width;
        const pw = tw + 32, ph = 42;
        const px = bx - pw / 2, py = by + 30;
        ctx.beginPath();
        ctx.roundRect(px, py, pw, ph, 21);
        ctx.fillStyle = 'rgba(226,76,248,0.16)';
        ctx.fill();
        ctx.strokeStyle = 'rgba(226,76,248,0.5)';
        ctx.lineWidth = 1;
        ctx.stroke();
        ctx.fillStyle = '#E24CF8';
        ctx.textAlign = 'center';
        ctx.fillText(word, bx, py + 27);
        ctx.letterSpacing = '0px';

        ctx.restore();
      }

      function drawMap(t) {
        const a = LU.at(t, 17.22, 17.9, LU.ease.outCubic);
        if (a <= 0) return;
        ctx.save();
        ctx.beginPath();
        ctx.rect(0, 680, W, 970);
        ctx.clip();
        ctx.globalAlpha = a;

        // ground plane: the heat zones tile the site, some of them beyond the site outline,
        // so they need a surface to sit on rather than floating on black
        ctx.fillStyle = '#0A0C0F';
        ctx.fillRect(0, 680, W, 970);
        ctx.fillStyle = 'rgba(255,255,255,0.02)';
        ctx.fillRect(0, 680, W, 3);

        const bearing = LU.lerp(-18, 6, LU.at(t, 17.2, 21.6, LU.ease.inOutCubic));
        const push = LU.lerp(1.05, 1.75, LU.at(t, 17.25, 21.55, LU.ease.inOutCubic));
        const cam = window.LUMap.frameVenue(core, {
          bearingDeg: bearing,
          pitchDeg: 55,
          boxW: 980, boxH: 760,
          boxCx: 540, boxCy: 1160,
          lon: LU.lerp(28.6427, 28.6431, LU.at(t, 17.2, 21.6, LU.ease.linear)),
          lat: LU.lerp(43.9644, 43.9647, LU.at(t, 17.2, 21.6, LU.ease.linear)),
          widthPx: push,
        });
        const rise = LU.at(t, 17.5, 19.3, LU.ease.outQuint);

        const zones = [];
        const heatIn = LU.at(t, 19.9, 21.2, LU.ease.outCubic);
        if (heatIn > 0.001) {
          for (const z of D.heat.zones) {
            const poly = zonePolys.get(z.slug);
            if (!poly) continue;
            const col = z.level === 15 ? '#808080' : (crowdColor[z.level] ?? '#808080');
            zones.push({
              polygon: poly,
              color: window.LUMap.hexA(col, 0.30 * heatIn),
              stroke: 'rgba(0,0,0,0)',
            });
          }
        }

        window.LUMap.drawVenue(ctx, cam, {
          features: D.map.features,
          extrudeBy: rise,
          labels: rise > 0.7,
          heatZones: zones,
          heatFirst: true,
        });

        if (heatIn > 0.01) {
          ctx.globalAlpha = a * heatIn;
          ctx.font = '700 12px Inter, sans-serif';
          ctx.letterSpacing = '2.4px';
          ctx.textAlign = 'left';
          let x = 96;
          const y = 1610;
          ctx.beginPath();
          ctx.roundRect(72, 1584, 470, 44, 12);
          ctx.fillStyle = 'rgba(4,6,8,0.72)';
          ctx.fill();
          ['QUIET', 'EASY', 'BUSY', 'CROWDED', 'PACKED'].forEach((label, i) => {
            ctx.beginPath(); ctx.arc(x + 4, y - 4, 4.6, 0, Math.PI * 2);
            ctx.fillStyle = crowdColor[i]; ctx.fill();
            ctx.fillStyle = 'rgba(255,255,255,0.62)';
            ctx.fillText(label, x + 16, y);
            x += 16 + ctx.measureText(label).width + 20;
          });
          ctx.beginPath(); ctx.arc(x + 4, y - 4, 4.6, 0, Math.PI * 2);
          ctx.fillStyle = '#808080'; ctx.fill();
          ctx.fillStyle = 'rgba(255,255,255,0.40)';
          ctx.fillText('NO DATA', x + 16, y);
          ctx.letterSpacing = '0px';
        }
        ctx.restore();
      }

      // ---- per frame --------------------------------------------------------------------
      return function draw(t) {
        ctx.clearRect(0, 0, W, H);

        if (t < 6.7) drawDots(t, inBeat(t, BEAT.b1) ? 'dying' : 'alive');
        else if (inBeat(t, BEAT.b6)) {
          ctx.save(); ctx.globalAlpha = 0.06; drawDots(t, 'alive'); ctx.restore();
        }

        if (t >= BEAT.b3[0] && t < BEAT.b3[1] + 0.1) drawRelay(t);
        if (t >= BEAT.b4[0] && t < BEAT.b4[1] + 0.1) drawRadar(t);
        if (t >= BEAT.b5[0] && t < BEAT.b5[1] + 0.1) drawMap(t);

        for (const c of CARDS) {
          const el = LU.$(c.sel);
          const vis = t >= c.in && t < c.out;
          el.style.display = vis ? 'block' : 'none';
          if (!vis) continue;
          const pin = LU.at(t, c.in + 0.04, c.in + 0.55, LU.ease.outQuint);
          const pout = LU.at(t, c.out - 0.34, c.out, LU.ease.inCubic);
          el.style.opacity = String(Math.min(pin, 1 - pout));
          el.style.transform = `translate3d(0, ${(-26 * (1 - pin) - 34 * pout).toFixed(2)}px, 0)`;
          Array.from(el.children).forEach((k, i) => {
            const p = LU.stagger(t, c.in + 0.08, i, 0.07, 0.62, LU.ease.outQuint);
            LU.reveal(k, p, { dy: 30 });
          });
        }

        const tileVis = t >= BEAT.b6[0] && t < BEAT.b6[1];
        LU.$('#tiles').style.display = tileVis ? 'grid' : 'none';
        if (tileVis) {
          tileEls.forEach((el, i) => {
            const p = LU.stagger(t, BEAT.b6[0] + 0.30, i, 0.045, 0.55, LU.ease.outQuint);
            el.style.opacity = String(p);
            el.style.transform = `translate3d(0,${((1 - p) * 22).toFixed(2)}px,0) scale(${(0.94 + 0.06 * p).toFixed(3)})`;
          });
        }

        const wireVis = t >= BEAT.b6[0] + 0.75 && t < BEAT.b6[1];
        wire.style.display = wireVis ? 'block' : 'none';
        if (wireVis) {
          const p = LU.at(t, BEAT.b6[0] + 0.75, BEAT.b6[0] + 1.35, LU.ease.outQuint);
          wire.style.opacity = String(p);
          wire.style.transform = `translate3d(0,${((1 - p) * 20).toFixed(2)}px,0)`;
        }

        const chip = (el, tIn, tOut) => {
          const vis = t >= tIn && t < tOut;
          el.style.display = vis ? 'inline-flex' : 'none';
          if (vis) {
            const p = LU.at(t, tIn, tIn + 0.32, LU.ease.outQuint);
            el.style.opacity = String(p);
            el.style.transform = `translate3d(0,${((1 - p) * 16).toFixed(2)}px,0)`;
          }
        };
        chip(chipHop, 10.05, 10.95);
        chip(chipRelay, 10.3, 12.4);
        chip(chipDone, 11.95, 12.4);

        const lockVis = t >= BEAT.b7[0];
        LU.$('#lock').style.display = lockVis ? 'flex' : 'none';
        if (lockVis) {
          const pm = LU.at(t, 26.05, 26.72, LU.ease.outQuint);
          const pw = LU.at(t, 26.3, 27.05, LU.ease.outQuint);
          const pk = LU.at(t, 27.0, 27.6, LU.ease.outQuint);
          const pp = LU.at(t, 27.25, 27.85, LU.ease.outQuint);
          const pn = LU.at(t, 27.5, 28.1, LU.ease.outQuint);
          const mark = LU.$('.mark');
          mark.style.opacity = String(pm);
          mark.style.transform = `skew(-6deg) scale(${(0.84 + 0.16 * pm).toFixed(3)})`;
          LU.reveal(LU.$('#wm'), pw, { dy: 32 });
          const kick = LU.$('#lockkick');
          kick.style.opacity = String(pk);
          kick.style.transform = `translate3d(0,${((1 - pk) * 12).toFixed(2)}px,0)`;
          const pill = LU.$('#lockpill');
          pill.style.opacity = String(pp);
          pill.style.transform = `translate3d(0,${((1 - pp) * 14).toFixed(2)}px,0)`;
          const note = LU.$('#locknote');
          note.style.opacity = String(pn);
        }

        LU.$('#hudr').textContent = `00:${LU.pad(Math.floor(t))}`;
        LU.$('#trk').style.width = `${((t / 30) * 100).toFixed(2)}%`;
      };
    },
  });
})();
