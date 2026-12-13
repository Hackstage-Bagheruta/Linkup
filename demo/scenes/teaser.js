/* Teaser cut — 10 s, 1080x1080. Four beats, two and a half seconds each. */
(function () {
  'use strict';
  const D = window.LU_DATA;
  const W = 1080, H = 1080;

  const BEAT = { t1: [0, 2.5], t2: [2.5, 5.0], t3: [5.0, 7.5], t4: [7.5, 10.0] };
  const CARDS = [
    { sel: '#t1', in: BEAT.t1[0], out: BEAT.t1[1] },
    { sel: '#t2', in: BEAT.t2[0], out: BEAT.t2[1] },
    { sel: '#t3', in: BEAT.t3[0], out: BEAT.t3[1] },
  ];
  const inBeat = (t, b) => t >= b[0] && t < b[1];

  LU.init({
    cut: 'teaser',
    duration: 10,
    fps: 30,
    setup(stage) {
      const { ctx, canvas } = LU.canvas(stage, W, H);
      stage.insertBefore(canvas, stage.querySelector('.copy'));

      for (const [sel, max] of [['#t1a', 262], ['#t1b', 262], ['#t2a', 212], ['#t2b', 212],
        ['#t3a', 182], ['#t3b', 162], ['#wm', 300]]) {
        LU.fit(LU.$(sel), 900, max, 40);
      }

      const dots = [];
      const hash = (i) => {
        let x = (i * 2654435761) >>> 0;
        x ^= x >>> 15; x = (x * 2246822519) >>> 0; x ^= x >>> 13;
        return (x >>> 0) / 4294967296;
      };
      for (let r = 0; r < 9; r++) {
        for (let c = 0; c < 12; c++) {
          const i = r * 12 + c;
          dots.push({
            x: 96 + c * 78 + (hash(i) - 0.5) * 16,
            y: 588 + r * 52 + (hash(i + 91) - 0.5) * 14,
            i,
            dist: Math.hypot((c - 5.5) / 12, (r - 4) / 9),
            hue: hash(i + 13),
          });
        }
      }

      const A = [152, 902], B = [540, 744], C = [928, 902];
      const qpt = (p0, cp, p1, p) => {
        const u = 1 - p;
        return [u * u * p0[0] + 2 * u * p * cp[0] + p * p * p1[0], u * u * p0[1] + 2 * u * p * cp[1] + p * p * p1[1]];
      };
      const arc = (p0, p1, lift) => [(p0[0] + p1[0]) / 2, (p0[1] + p1[1]) / 2 - lift];
      const cpAB = arc(A, B, 120), cpBC = arc(B, C, 120);

      const RX = 540, RY = 806, RR = 220;
      const crowdColor = ['#00FF00', '#00FF00', '#FFE14D', '#FF9F1C', '#FF3B30'];

      function drawDots(t, mode) {
        for (const d of dots) {
          let a;
          if (mode === 'dying') {
            const p = LU.at(t, 0.15 + d.dist * 1.3, 0.85 + d.dist * 1.3, LU.ease.inOutCubic);
            a = 0.55 * (1 - p) + 0.05;
          } else {
            const p = LU.at(t, 2.5 + d.dist * 0.55, 2.85 + d.dist * 0.55, LU.ease.outCubic);
            a = 0.04 + 0.22 * p;
          }
          ctx.beginPath();
          ctx.arc(d.x, d.y, 3, 0, Math.PI * 2);
          ctx.fillStyle = `rgba(0,255,0,${a.toFixed(4)})`;
          ctx.fill();
          if (mode === 'alive' && d.i % 6 === 0) {
            const ph = ((t - 2.5) / 1.9 + d.hue) % 1;
            if (t > 2.8 && ph > 0) {
              ctx.beginPath();
              ctx.arc(d.x, d.y, 3 + ph * 20, 0, Math.PI * 2);
              ctx.strokeStyle = `rgba(0,255,0,${(0.18 * (1 - ph)).toFixed(4)})`;
              ctx.lineWidth = 1.3;
              ctx.stroke();
            }
          }
        }
      }

      function drawRelay(t) {
        ctx.save();
        ctx.globalAlpha = LU.at(t, 2.52, 2.9, LU.ease.outCubic);
        for (const [p0, cp, p1] of [[A, cpAB, B], [B, cpBC, C]]) {
          ctx.beginPath();
          ctx.setLineDash([3, 8]);
          ctx.moveTo(p0[0], p0[1]);
          ctx.quadraticCurveTo(cp[0], cp[1], p1[0], p1[1]);
          ctx.strokeStyle = 'rgba(255,255,255,0.16)';
          ctx.lineWidth = 1.3;
          ctx.stroke();
          ctx.setLineDash([]);
        }
        const pAB = LU.at(t, 2.72, 3.45, LU.ease.inOutCubic);
        const pBC = LU.at(t, 3.6, 4.33, LU.ease.inOutCubic);

        for (const [p0, cp, p1, prog] of [[A, cpAB, B, pAB], [B, cpBC, C, pBC]]) {
          if (prog <= 0) continue;
          ctx.beginPath();
          for (let i = 0; i <= 24 * Math.min(prog, 1); i++) {
            const q = qpt(p0, cp, p1, i / 24);
            if (i === 0) ctx.moveTo(q[0], q[1]); else ctx.lineTo(q[0], q[1]);
          }
          ctx.strokeStyle = 'rgba(0,255,0,0.6)';
          ctx.lineWidth = 2.6;
          ctx.stroke();
        }
        for (const [pt, label] of [[A, 'ALEX'], [B, 'SAM'], [C, 'MIA']]) {
          const isC = label === 'MIA';
          const lit = isC && t >= 4.33;
          ctx.beginPath();
          ctx.arc(pt[0], pt[1], 52, 0, Math.PI * 2);
          ctx.fillStyle = 'rgba(255,255,255,0.05)';
          ctx.fill();
          ctx.strokeStyle = lit ? 'rgba(0,255,0,0.9)' : 'rgba(255,255,255,0.18)';
          ctx.lineWidth = lit ? 2 : 1.4;
          ctx.stroke();
          ctx.fillStyle = lit ? '#00FF00' : 'rgba(255,255,255,0.9)';
          ctx.font = '700 15px Inter, sans-serif';
          ctx.letterSpacing = '3px';
          ctx.textAlign = 'center';
          ctx.fillText(label, pt[0], pt[1] + 5);
          ctx.letterSpacing = '0px';
        }
        // the packet
        let pt = null, hop = 0;
        if (t >= 2.72 && t < 3.45) { pt = qpt(A, cpAB, B, pAB); hop = 0; }
        else if (t >= 3.45 && t < 3.6) { pt = B; hop = 1; }
        else if (t >= 3.6 && t < 4.33) { pt = qpt(B, cpBC, C, pBC); hop = 1; }
        if (pt) {
          const py0 = pt === B ? pt[1] - 96 : pt[1];
          ctx.beginPath();
          ctx.roundRect(pt[0] - 50, py0 - 26, 100, 52, 13);
          ctx.fillStyle = 'rgba(0,255,0,0.16)';
          ctx.fill();
          ctx.strokeStyle = 'rgba(0,255,0,0.9)';
          ctx.lineWidth = 1.8;
          ctx.stroke();
          ctx.fillStyle = '#00FF00';
          ctx.font = '600 15px "JetBrains Mono", monospace';
          ctx.textAlign = 'center';
          ctx.fillText(`hop ${hop}`, pt[0], py0 + 6);
        }
        if (t >= 4.33 && t < 5.0) {
          const p = (t - 4.33) / 0.67;
          ctx.beginPath();
          ctx.arc(C[0], C[1], 52 + p * 56, 0, Math.PI * 2);
          ctx.strokeStyle = `rgba(0,255,0,${(0.55 * (1 - p)).toFixed(3)})`;
          ctx.lineWidth = 2;
          ctx.stroke();
        }
        ctx.restore();
      }

      function drawRadar(t) {
        ctx.save();
        ctx.globalAlpha = LU.at(t, 5.02, 5.35, LU.ease.outCubic);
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
          ctx.font = '700 11px Inter, sans-serif';
          ctx.letterSpacing = '3px';
          ctx.textAlign = 'center';
          ctx.fillText(band.label.toUpperCase(), RX, RY - r + 17);
          ctx.letterSpacing = '0px';
        }
        const ang = ((t - 5.0) / 3.0) * Math.PI * 2 - Math.PI / 2;
        const wedge = 0.72;
        for (let i = 0; i < 28; i++) {
          const p = i / 28;
          ctx.beginPath();
          ctx.moveTo(RX, RY);
          ctx.arc(RX, RY, RR, ang - wedge * p, ang - wedge * (p - 1 / 28));
          ctx.closePath();
          ctx.fillStyle = `rgba(0,255,0,${(0.22 * (1 - p) * (1 - p)).toFixed(4)})`;
          ctx.fill();
        }
        ctx.beginPath();
        ctx.moveTo(RX, RY);
        ctx.lineTo(RX + Math.cos(ang) * RR, RY + Math.sin(ang) * RR);
        ctx.strokeStyle = 'rgba(0,255,0,0.6)';
        ctx.lineWidth = 1.8;
        ctx.stroke();

        const k = LU.at(t, 5.35, 7.15, LU.ease.inOutCubic);
        const radial = LU.lerp(0.86, 0.14, k);
        const bx = RX + Math.cos(-0.6) * RR * radial;
        const by = RY + Math.sin(-0.6) * RR * radial;
        ctx.beginPath(); ctx.arc(bx, by, 22, 0, Math.PI * 2);
        ctx.fillStyle = 'rgba(226,76,248,0.14)'; ctx.fill();
        ctx.beginPath(); ctx.arc(bx, by, 10, 0, Math.PI * 2);
        ctx.fillStyle = '#E24CF8'; ctx.fill();
        const word = radial <= 0.14 ? 'ABOUT 1 M' : radial <= 0.33 ? 'VERY CLOSE' : 'NEARBY';
        ctx.font = '800 17px Inter, sans-serif';
        ctx.letterSpacing = '1.2px';
        const tw = ctx.measureText(word).width;
        ctx.beginPath();
        ctx.roundRect(bx - (tw + 26) / 2, by + 26, tw + 26, 36, 18);
        ctx.fillStyle = 'rgba(226,76,248,0.18)';
        ctx.fill();
        ctx.fillStyle = '#E24CF8';
        ctx.textAlign = 'center';
        ctx.fillText(word, bx, by + 49);
        ctx.letterSpacing = '0px';
        ctx.restore();
      }

      return function draw(t) {
        ctx.clearRect(0, 0, W, H);
        if (t < 2.6) drawDots(t, 'dying');
        else if (inBeat(t, BEAT.t2)) { ctx.save(); ctx.globalAlpha = 0.4; drawDots(t, 'alive'); ctx.restore(); }
        else if (inBeat(t, BEAT.t3)) { ctx.save(); ctx.globalAlpha = 0.22; drawDots(t, 'alive'); ctx.restore(); }

        if (inBeat(t, BEAT.t2)) drawRelay(t);
        if (inBeat(t, BEAT.t3)) drawRadar(t);

        for (const c of CARDS) {
          const el = LU.$(c.sel);
          const vis = t >= c.in && t < c.out;
          el.style.display = vis ? 'block' : 'none';
          if (!vis) continue;
          const pin = LU.at(t, c.in + 0.02, c.in + 0.42, LU.ease.outQuint);
          const pout = LU.at(t, c.out - 0.26, c.out, LU.ease.inCubic);
          el.style.opacity = String(Math.min(pin, 1 - pout));
          el.style.transform = `translate3d(0, ${(-18 * (1 - pin) - 26 * pout).toFixed(2)}px, 0)`;
          Array.from(el.children).forEach((k, i) => {
            const p = LU.stagger(t, c.in + 0.04, i, 0.06, 0.5, LU.ease.outQuint);
            LU.reveal(k, p, { dy: 26 });
          });
        }

        const lockVis = t >= BEAT.t4[0];
        LU.$('#lock').style.display = lockVis ? 'flex' : 'none';
        if (lockVis) {
          const pm = LU.at(t, 7.55, 8.05, LU.ease.outQuint);
          const pw = LU.at(t, 7.72, 8.25, LU.ease.outQuint);
          const pp = LU.at(t, 8.1, 8.55, LU.ease.outQuint);
          const mark = LU.$('.mark');
          mark.style.opacity = String(pm);
          mark.style.transform = `skew(-6deg) scale(${(0.8 + 0.2 * pm).toFixed(3)})`;
          LU.reveal(LU.$('#wm'), pw, { dy: 28 });
          const pill = LU.$('#lockpill');
          pill.style.opacity = String(pp);
          pill.style.transform = `translate3d(0,${((1 - pp) * 12).toFixed(2)}px,0)`;
        }
        LU.$('#footr').textContent = `00:${LU.pad(Math.floor(t))}`;
        LU.$('#trk').style.width = `${((t / 10) * 100).toFixed(2)}%`;
      };
    },
  });
})();
