/* Walkthrough cut — 1920x1080, 288 s. Ten chapters; every number is generated from the
   repository by tools/gen-data.mjs, every caption is in shots/captions.json. */
(function () {
  'use strict';
  const D = window.LU_DATA;
  const W = 1920, H = 1080;

  const mmss = (s) => `${Math.floor(s / 60)}:${LU.pad(Math.floor(s % 60))}`;
  const CROWD = ['#00FF00', '#00FF00', '#FFE14D', '#FF9F1C', '#FF3B30'];

  const mk = (tag, cls, parent, html) => {
    const n = document.createElement(tag);
    if (cls) n.className = cls;
    if (html != null) n.innerHTML = html;
    if (parent) parent.appendChild(n);
    return n;
  };
  const abs = (el, styles) => { Object.assign(el.style, { position: 'absolute' }, styles); return el; };

  // ---------------------------------------------------------------------------------------
  // chapter 1 — cold open
  // ---------------------------------------------------------------------------------------
  function coldOpen(body) {
    const card = abs(mk('div', 'card pad', body), { left: '0px', top: '8px', width: '470px', height: '430px' });
    card.innerHTML = `
      <div class="h2s" style="color:#fff">Gate 3 · 22:41</div>
      <div style="margin-top:22px;display:grid;gap:14px">${[
        ['signal', '0 / 4 bars'],
        ['wifi', 'off'],
        ['mobile data', 'no service'],
        ['bluetooth', 'on'],
        ['messages sent', '0'],
      ].map(([k, v]) => `<div style="display:flex;justify-content:space-between;font-family:var(--font-mono);font-size:15px">
          <span style="color:rgba(255,255,255,.46)">${k}</span><span style="color:#fff">${v}</span></div>`).join('')}</div>
      <div style="margin-top:26px;font-family:var(--font-ui);font-size:13px;line-height:1.5;color:rgba(255,255,255,.40)">
        Every phone on the site is in this state at once. This is the hour LinkUp was written for.</div>`;
    return {
      bg(ctx, local, dur) {
        // the same dot field as the hero: phones going dark, then waking on Bluetooth
        const a = LU.at(local, 0.6, 5.2, LU.ease.inOutCubic);
        for (let r = 0; r < 11; r++) {
          for (let c = 0; c < 20; c++) {
            const i = r * 20 + c;
            const x = 560 + c * 62 + ((i * 37) % 11) - 5;
            const y = 380 + r * 40 + ((i * 53) % 9) - 4;
            const d = Math.hypot((c - 9.5) / 20, (r - 5) / 11);
            const dark = LU.clamp((a - d * 0.55) * 1.8);
            const alpha = 0.5 * (1 - dark) + 0.04;
            ctx.beginPath();
            ctx.arc(x, y, 2.6, 0, Math.PI * 2);
            ctx.fillStyle = `rgba(0,255,0,${alpha.toFixed(4)})`;
            ctx.fill();
          }
        }
        // they come back, one advert at a time
        const up = LU.at(local, 7.0, 12.0, LU.ease.outCubic);
        if (up > 0) {
          for (let i = 0; i < 40; i++) {
            const ph = ((local - 7) / 2.2 + i * 0.137) % 1;
            const x = 600 + ((i * 271) % 1180);
            const y = 400 + ((i * 149) % 380);
            ctx.beginPath();
            ctx.arc(x, y, 2.6 + ph * 22, 0, Math.PI * 2);
            ctx.strokeStyle = `rgba(0,255,0,${(0.2 * up * (1 - ph)).toFixed(4)})`;
            ctx.lineWidth = 1.2;
            ctx.stroke();
          }
        }
      },
      render() {},
    };
  }

  // ---------------------------------------------------------------------------------------
  // chapter 2 — pairing
  // ---------------------------------------------------------------------------------------
  function pairing(body) {
    const left = abs(mk('div', 'devcard', body), { left: '0px', top: '0px' });
    left.innerHTML = `<div class="who">Alex</div><div class="role">scans</div>
      <div style="margin-top:20px;font-family:var(--font-mono);font-size:13px;line-height:1.7;color:rgba(255,255,255,.46)">
        v=2 payload<br><span style="color:#fff">id · n · pk · ik · t</span><br>
        <span style="color:rgba(255,255,255,.30)">32 B X25519 · 32 B Ed25519 · 16 B token</span></div>`;
    const right = abs(mk('div', 'devcard', body), { left: '354px', top: '0px' });
    right.innerHTML = `<div class="who">Mia</div><div class="role">shows the code</div>
      <div style="margin-top:20px;font-family:var(--font-mono);font-size:13px;line-height:1.7;color:rgba(255,255,255,.46)">
        token <span style="color:#fff">t</span><br>single use<br><span style="color:#fff">10 min</span></div>`;

    const mid = abs(mk('div', 'card pad', body), { left: '708px', top: '0px', width: '570px', display: 'flex', flexDirection: 'column', alignItems: 'center', gap: '14px' });
    mid.innerHTML = `
      <div class="kpi" style="letter-spacing:.2em">SHORT AUTHENTICATION STRING</div>
      <div class="sas" id="sas">0 0 0 0 0 0</div>
      <div class="pill primary" id="matchpill" style="margin-top:6px">Codes match</div>
      <div class="note" style="text-align:center;max-width:470px">Both phones derive it from both keys, the scanned token and Mia's fresh nonce. Nothing is sent to a server.</div>`;

    const foot = abs(mk('div', 'card pad', body), { left: '1300px', top: '0px', width: '460px' });
    foot.innerHTML = `
      <div class="h2s" style="color:#fff">Frames</div>
      <div style="margin-top:14px;display:grid;gap:9px;font-family:var(--font-mono);font-size:13px">
        ${[['FRIEND_REQ', '0x05'], ['FRIEND_ACK', '0x06'], ['FRIEND_CONFIRM', '0x07']].map(([n, c]) =>
          `<div style="display:flex;justify-content:space-between"><span style="color:rgba(255,255,255,.46)">${n}</span><span style="color:#00FF00">${c}</span></div>`).join('')}</div>
      <div class="note" style="margin-top:16px">Direct only. Never relayed, never broadcast. One pairing prompt at a time.</div>`;

    const sasEl = mid.querySelector('#sas');
    const pill = mid.querySelector('#matchpill');
    const TARGET = '042819'.split('');

    return {
      bg() {},
      render(local) {
        left.style.opacity = String(LU.at(local, 0.2, 0.8, LU.ease.outQuint));
        left.style.transform = `translate3d(0,${((1 - LU.at(local, 0.2, 0.8, LU.ease.outQuint)) * 18).toFixed(1)}px,0)`;
        right.style.opacity = String(LU.at(local, 0.6, 1.2, LU.ease.outQuint));
        mid.style.opacity = String(LU.at(local, 1.4, 2.0, LU.ease.outQuint));
        foot.style.opacity = String(LU.at(local, 2.2, 2.8, LU.ease.outQuint));

        // the six digits fill left to right, then lock
        sasEl.innerHTML = TARGET.map((d, i) => {
          const on = local > 3.0 + i * 0.22;
          return `<span style="opacity:${on ? 1 : 0.12}">${on ? d : '0'}</span>`;
        }).join(' ');
        const locked = LU.at(local, 5.2, 5.7, LU.ease.outQuint);
        pill.style.opacity = String(locked);
        pill.style.transform = `scale(${(0.9 + 0.1 * locked).toFixed(3)})`;
        if (locked > 0.5) mid.style.borderColor = 'rgba(0,255,0,.45)';
      },
    };
  }

  // ---------------------------------------------------------------------------------------
  // chapter 3 — message relay
  // ---------------------------------------------------------------------------------------
  function relay(body) {
    const A = [290, 372], B = [960, 150], C = [1630, 372];
    const qpt = (p0, cp, p1, p) => {
      const u = 1 - p;
      return [u * u * p0[0] + 2 * u * p * cp[0] + p * p * p1[0], u * u * p0[1] + 2 * u * p * cp[1] + p * p * p1[1]];
    };
    const arc = (p0, p1, lift) => [(p0[0] + p1[0]) / 2, (p0[1] + p1[1]) / 2 - lift];
    const cpAB = arc(A, B, 110), cpBC = arc(B, C, 110), cpCB = arc(C, B, 110), cpBA = arc(B, A, 110);

    const chips = abs(mk('div', null, body), { left: '0px', bottom: '0px', display: 'flex', gap: '12px' });
    const cSend = mk('div', 'pill ghost', chips); cSend.textContent = 'Sending…';
    const cSent = mk('div', 'pill ghost', chips); cSent.textContent = 'Sent';
    const cVia = mk('div', 'pill violet', chips); cVia.textContent = 'via 2 phones';
    const cDone = mk('div', 'pill violet', chips); cDone.textContent = '✓✓ Delivered';

    const trace = abs(mk('div', 'card pad', body), { right: '0px', bottom: '0px', width: '560px' });
    trace.innerHTML = `<div class="kpi">FRAME LENGTH AS IT TRAVELS</div>
      <div id="hops" style="margin-top:10px;display:grid;gap:8px;font-family:var(--font-mono);font-size:14px"></div>`;
    const hopsEl = trace.querySelector('#hops');

    return {
      bg(ctx, local, dur) {
        const ox = 80, oy = 336; // body origin
        const P = (p) => [p[0] + ox, p[1] + oy];
        const a = LU.at(local, 0.3, 1.1, LU.ease.outCubic);
        if (a <= 0) return;
        ctx.save();
        ctx.globalAlpha = a;

        for (const [p0, cp, p1, prog] of [
          [A, cpAB, B, LU.at(local, 4.0, 7.0, LU.ease.inOutCubic)],
          [B, cpBC, C, LU.at(local, 9.0, 12.0, LU.ease.inOutCubic)],
          [C, cpCB, B, LU.at(local, 16.0, 17.5, LU.ease.inOutCubic)],
          [B, cpBA, A, LU.at(local, 17.5, 19.0, LU.ease.inOutCubic)],
        ]) {
          ctx.beginPath();
          ctx.setLineDash([3, 8]);
          ctx.moveTo(p0[0] + ox, p0[1] + oy);
          ctx.quadraticCurveTo(cp[0] + ox, cp[1] + oy, p1[0] + ox, p1[1] + oy);
          ctx.strokeStyle = 'rgba(255,255,255,0.14)';
          ctx.lineWidth = 1.3;
          ctx.stroke();
          ctx.setLineDash([]);
          if (prog > 0) {
            ctx.beginPath();
            for (let i = 0; i <= 30 * Math.min(prog, 1); i++) {
              const q = qpt(p0, cp, p1, i / 30);
              if (i === 0) ctx.moveTo(q[0] + ox, q[1] + oy); else ctx.lineTo(q[0] + ox, q[1] + oy);
            }
            ctx.strokeStyle = 'rgba(0,255,0,0.62)';
            ctx.lineWidth = 2.8;
            ctx.stroke();
          }
        }

        const litC = local >= 12.0;
        for (const [p, name, role] of [[A, 'ALEX', 'SENDS'], [B, 'SAM', 'RELAYS'], [C, 'MIA', 'RECEIVES']]) {
          const q = P(p);
          const lit = name === 'MIA' && litC;
          ctx.beginPath(); ctx.arc(q[0], q[1], 54, 0, Math.PI * 2);
          ctx.fillStyle = 'rgba(255,255,255,0.05)'; ctx.fill();
          ctx.strokeStyle = lit ? 'rgba(226,76,248,0.85)' : 'rgba(255,255,255,0.18)';
          ctx.lineWidth = lit ? 2 : 1.4;
          ctx.stroke();
          ctx.textAlign = 'center';
          ctx.fillStyle = lit ? '#E24CF8' : 'rgba(255,255,255,0.92)';
          ctx.font = '700 15px Inter, sans-serif';
          ctx.letterSpacing = '3px';
          ctx.fillText(name, q[0], q[1] - 3);
          ctx.fillStyle = 'rgba(255,255,255,0.38)';
          ctx.font = '600 11px Inter, sans-serif';
          ctx.letterSpacing = '2px';
          ctx.fillText(role, q[0], q[1] + 16);
          ctx.letterSpacing = '0px';
        }

        // packet
        let pt = null;
        if (local >= 4.0 && local < 7.0) pt = qpt(A, cpAB, B, LU.at(local, 4.0, 7.0, LU.ease.inOutCubic));
        else if (local >= 7.0 && local < 9.0) pt = B;
        else if (local >= 9.0 && local < 12.0) pt = qpt(B, cpBC, C, LU.at(local, 9.0, 12.0, LU.ease.inOutCubic));
        if (pt) {
          const q = P(pt);
          const py = pt === B ? q[1] - 100 : q[1];
          ctx.beginPath();
          ctx.roundRect(q[0] - 54, py - 27, 108, 54, 14);
          ctx.fillStyle = 'rgba(0,255,0,0.16)'; ctx.fill();
          ctx.strokeStyle = 'rgba(0,255,0,0.9)'; ctx.lineWidth = 1.8; ctx.stroke();
          ctx.fillStyle = '#00FF00';
          ctx.font = '600 14px "JetBrains Mono", monospace';
          ctx.textAlign = 'center';
          ctx.fillText(local >= 9 ? 'hop 2' : local >= 7 ? 'hop 1' : 'hop 0', q[0], py + 5);
        }
        if (litC && local < 14) {
          const p = LU.clamp((local - 12) / 1.6);
          ctx.beginPath(); ctx.arc(P(C)[0], P(C)[1], 62 + p * 74, 0, Math.PI * 2);
          ctx.strokeStyle = `rgba(226,76,248,${(0.6 * (1 - p)).toFixed(3)})`;
          ctx.lineWidth = 2.2; ctx.stroke();
        }
        // receipt
        let rp = null;
        if (local >= 16.0 && local < 17.5) rp = qpt(C, cpCB, B, LU.at(local, 16.0, 17.5, LU.ease.inOutCubic));
        else if (local >= 17.5 && local < 19.0) rp = qpt(B, cpBA, A, LU.at(local, 17.5, 19.0, LU.ease.inOutCubic));
        if (rp) {
          const q = P(rp);
          ctx.beginPath(); ctx.arc(q[0], q[1], 9, 0, Math.PI * 2);
          ctx.fillStyle = 'rgba(226,76,248,0.95)'; ctx.fill();
        }
        ctx.restore();
      },
      render(local) {
        cSend.style.display = local >= 3.0 && local < 7.0 ? 'inline-flex' : 'none';
        cSent.style.display = local >= 7.0 && local < 13.0 ? 'inline-flex' : 'none';
        cVia.style.display = local >= 12.4 && local < 30 ? 'inline-flex' : 'none';
        cDone.style.display = local >= 19.2 ? 'inline-flex' : 'none';
        cDone.style.opacity = String(LU.at(local, 19.2, 19.7, LU.ease.outQuint));
        trace.style.opacity = String(LU.at(local, 21.0, 21.6, LU.ease.outQuint));
        const rows = [
          ['hop 0', `${D.wire.header} + 12 B text`, '50 B'],
          ['hop 1', `+ ${D.wire.hopTrace} B hop trace`, '58 B'],
          ['hop 2', `+ ${D.wire.hopTrace} B hop trace`, '66 B'],
        ];
        hopsEl.innerHTML = rows.map(([h, k, n], i) => {
          const on = local > 22.0 + i * 1.4;
          return `<div style="display:flex;justify-content:space-between;opacity:${on ? 1 : 0.16}">
            <span style="color:#00FF00">${h}</span>
            <span style="color:rgba(255,255,255,.46)">${k}</span>
            <span style="color:#fff">${n}</span></div>`;
        }).join('');
      },
    };
  }

  // ---------------------------------------------------------------------------------------
  // chapter 4 — radar
  // ---------------------------------------------------------------------------------------
  function radar(body) {
    const card = abs(mk('div', 'card pad', body), { left: '620px', top: '30px', width: '640px' });
    const rows = D.bands.map((b) => ({ ...b }));
    card.innerHTML = `<div class="kpi" style="letter-spacing:.2em">PROXIMITY BANDS</div>
      <div style="margin-top:16px;display:grid;gap:10px" id="bandrows">${rows.map((b, i) => `
        <div data-b="${i}" style="display:flex;align-items:center;gap:14px;padding:12px 16px;border-radius:14px;border:1px solid rgba(255,255,255,.09);background:rgba(255,255,255,.03)">
          <span style="font-family:var(--font-ui);font-weight:800;font-size:16px;letter-spacing:.03em;color:#fff">${b.label}</span>
          <span style="margin-left:auto;font-family:var(--font-mono);font-size:12px;color:rgba(255,255,255,.40)">${['0 – 33 %', '33 – 66 %', '66 – 100 %'][i]}</span>
        </div>`).join('')}</div>
      <div class="note" style="margin-top:20px">A band change needs extra room, so a body between two phones cannot flip the reading back and forth.</div>
      <div class="note" style="margin-top:10px;color:rgba(255,255,255,.30)">Metres appear only inside Very close.</div>`;
    const bandEls = Array.from(card.querySelectorAll('[data-b]'));
    const RX = 390, RY = 260, RR = 210;
    const OX = 80, OY = 336 + 30;

    return {
      bg(ctx, local) {
        const a = LU.at(local, 0.3, 1.0, LU.ease.outCubic);
        if (a <= 0) return;
        ctx.save();
        ctx.globalAlpha = a;
        const cx = RX + OX, cy = RY + OY;
        ctx.beginPath(); ctx.arc(cx, cy, RR, 0, Math.PI * 2);
        ctx.fillStyle = 'rgba(0,255,0,0.02)'; ctx.fill();
        for (const b of D.bands) {
          const r = RR * b.frac;
          ctx.beginPath(); ctx.arc(cx, cy, r, 0, Math.PI * 2);
          ctx.strokeStyle = b.frac === 1 ? 'rgba(0,255,0,0.32)' : 'rgba(0,255,0,0.16)';
          ctx.lineWidth = 1.2; ctx.stroke();
          ctx.fillStyle = 'rgba(255,255,255,0.42)';
          ctx.font = '700 11px Inter, sans-serif';
          ctx.letterSpacing = '3px';
          ctx.textAlign = 'center';
          ctx.fillText(b.label.toUpperCase(), cx, cy - r + 17);
          ctx.letterSpacing = '0px';
        }
        const ang = (local / 5.0) * Math.PI * 2 - Math.PI / 2;
        for (let i = 0; i < 30; i++) {
          const p = i / 30;
          ctx.beginPath();
          ctx.moveTo(cx, cy);
          ctx.arc(cx, cy, RR, ang - 0.7 * p, ang - 0.7 * (p - 1 / 30));
          ctx.closePath();
          ctx.fillStyle = `rgba(0,255,0,${(0.2 * (1 - p) * (1 - p)).toFixed(4)})`;
          ctx.fill();
        }
        ctx.beginPath();
        ctx.moveTo(cx, cy);
        ctx.lineTo(cx + Math.cos(ang) * RR, cy + Math.sin(ang) * RR);
        ctx.strokeStyle = 'rgba(0,255,0,0.55)'; ctx.lineWidth = 1.6; ctx.stroke();

        // unpaired phones on distance slots, not invented bearings
        for (const [rf, af] of [[0.5, 1.1], [0.86, 3.4], [0.68, 5.1]]) {
          ctx.beginPath();
          ctx.arc(cx + Math.cos(af) * RR * rf, cy + Math.sin(af) * RR * rf, 5, 0, Math.PI * 2);
          ctx.fillStyle = 'rgba(255,255,255,0.26)'; ctx.fill();
        }

        const k = LU.at(local, 2.4, 12.0, LU.ease.inOutCubic);
        const radial = LU.lerp(0.94, 0.10, k);
        const bx = cx + Math.cos(-0.5) * RR * radial;
        const by = cy + Math.sin(-0.5) * RR * radial;
        ctx.beginPath(); ctx.arc(bx, by, 26, 0, Math.PI * 2);
        ctx.fillStyle = 'rgba(226,76,248,0.14)'; ctx.fill();
        ctx.beginPath(); ctx.arc(bx, by, 11, 0, Math.PI * 2);
        ctx.fillStyle = '#E24CF8'; ctx.fill();
        const word = radial <= 0.11 ? 'ABOUT 1 M' : radial <= 0.33 ? 'VERY CLOSE' : radial <= 0.66 ? 'NEARBY' : 'FAR';
        ctx.font = '800 17px Inter, sans-serif';
        ctx.letterSpacing = '1.2px';
        const tw = ctx.measureText(word).width;
        ctx.beginPath(); ctx.roundRect(bx - (tw + 28) / 2, by + 24, tw + 28, 36, 18);
        ctx.fillStyle = 'rgba(226,76,248,0.18)'; ctx.fill();
        ctx.fillStyle = '#E24CF8'; ctx.textAlign = 'center';
        ctx.fillText(word, bx, by + 47);
        ctx.letterSpacing = '0px';
        ctx.restore();
        this._radial = radial;
      },
      render(local) {
        const radial = this._radial ?? 1;
        const active = radial <= 0.11 ? 0 : radial <= 0.33 ? 0 : radial <= 0.66 ? 1 : 2;
        bandEls.forEach((el, i) => {
          const on = i === active;
          el.style.borderColor = on ? 'rgba(226,76,248,.55)' : 'rgba(255,255,255,.09)';
          el.style.background = on ? 'rgba(226,76,248,.10)' : 'rgba(255,255,255,.03)';
        });
      },
    };
  }

  // ---------------------------------------------------------------------------------------
  // chapter 5 — announcements
  // ---------------------------------------------------------------------------------------
  function announcements(body) {
    const card = abs(mk('div', 'card pad', body), { left: '0px', top: '10px', width: '800px', height: '420px' });
    card.innerHTML = `
      <div style="display:flex;align-items:center;gap:12px">
        <span class="pill primary">Official</span>
        <span class="kpi">key <b>1</b> · kind <b>0x01</b> · ttl <b>1800 s</b></span>
      </div>
      <div style="margin-top:26px;font-family:var(--font-disp);font-stretch:condensed;font-weight:900;font-size:34px;line-height:1.1;letter-spacing:-.01em;color:#fff">
        The north water point is open again.</div>
      <div class="note" style="margin-top:18px">Seeded announcement <span style="font-family:var(--font-mono);color:#fff">a000000000000001</span> from organizer-web/fixtures/seed.json</div>
      <div style="margin-top:26px">
        <div class="kpi" style="margin-bottom:8px">ALERT BYTES</div>
        <div style="height:8px;border-radius:4px;background:rgba(255,255,255,.09);overflow:hidden">
          <i id="bbytes" style="display:block;height:100%;background:#00FF00;width:0"></i></div>
        <div class="kpi" id="bbytesn" style="margin-top:8px">0 / 200</div>
      </div>`;
    const fill = card.querySelector('#bbytes');
    const fillN = card.querySelector('#bbytesn');

    const drops = abs(mk('div', 'card pad', body), { left: '840px', top: '10px', width: '920px', height: '420px' });
    drops.innerHTML = `
      <div class="h2s" style="color:#fff">Dropped in silence</div>
      <div style="margin-top:16px;display:grid;gap:12px;font-family:var(--font-mono);font-size:14px">
        ${[
          ['expired', 'now > created_at + ttl_sec'],
          ['bad signature', 'pure Ed25519 over header(hop 0) ‖ payload'],
          ['unknown key', 'key_id outside the preloaded table'],
          ['tampered body', 'one flipped byte fails the check'],
          ['not relayed', 'hop_count already at max_hops'],
        ].map(([a, b]) => `<div style="display:flex;justify-content:space-between;gap:20px">
          <span style="color:#FF6A60">${a}</span><span style="color:rgba(255,255,255,.46)">${b}</span></div>`).join('')}</div>
      <div class="note" style="margin-top:20px">The phone logs these and shows nothing. An attendee never sees a frame it cannot verify.</div>`;

    return {
      bg() {},
      render(local) {
        const bytes = 34;
        const p = LU.at(local, 1.0, 4.0, LU.ease.outCubic);
        fill.style.width = `${((bytes / 200) * 100 * p).toFixed(2)}%`;
        fillN.textContent = `${Math.round(bytes * p)} / 200`;
        drops.style.opacity = String(LU.at(local, 3.0, 3.6, LU.ease.outQuint));
        drops.style.transform = `translate3d(0,${((1 - LU.at(local, 3.0, 3.6, LU.ease.outQuint)) * 16).toFixed(1)}px,0)`;
      },
    };
  }

  // ---------------------------------------------------------------------------------------
  // chapter 6 — offline 3D map
  // ---------------------------------------------------------------------------------------
  function offlineMap(body) {
    const stats = abs(mk('div', 'card pad', body), { left: '0px', bottom: '-8px', width: '560px' });
    stats.innerHTML = `<div style="display:flex;gap:34px">
      ${[[D.map.features.length, 'FEATURES'], [2, 'STAGES'], ['55°', 'TILT'], [0, 'TILE REQUESTS']].map(([n, l]) =>
        `<div><div style="font-family:var(--font-disp);font-stretch:extra-condensed;font-weight:900;font-size:38px;color:#fff;line-height:1">${n}</div>
         <div class="kpi" style="margin-top:6px">${l}</div></div>`).join('')}</div>`;
    const attr = abs(mk('div', 'kpi', body), { right: '0px', bottom: '0px', color: 'rgba(255,255,255,.34)' });
    attr.textContent = `Map data ${D.meta.attribution} · nibiru.geojson`;
    const core = D.map.features.filter((f) => !['path', 'fence', 'camping'].includes(f.kind));

    return {
      bg(ctx, local) {
        const a = LU.at(local, 0.2, 1.0, LU.ease.outCubic);
        if (a <= 0) return;
        const ox = 80, oy = 336;
        ctx.save();
        ctx.beginPath();
        ctx.roundRect(ox, oy, 1760, 470, 22);
        ctx.fillStyle = '#0A0C0F';
        ctx.fill();
        ctx.save();
        ctx.clip();
        ctx.globalAlpha = a;
        ctx.fillStyle = '#0A0C0F';
        ctx.fillRect(ox, oy, 1760, 470);

        const push = LU.lerp(1.0, 1.45, LU.at(local, 0.4, 28, LU.ease.inOutCubic));
        const cam = window.LUMap.frameVenue(core, {
          bearingDeg: LU.lerp(-16, 8, LU.at(local, 0, 28, LU.ease.inOutCubic)),
          pitchDeg: 55,
          boxW: 1700, boxH: 440,
          boxCx: ox + 880, boxCy: oy + 250,
          lon: 28.6429, lat: 43.9644,
          widthPx: push,
        });
        const rise = LU.at(local, 0.6, 3.0, LU.ease.outQuint);
        const heatIn = LU.at(local, 22.0, 25.0, LU.ease.outCubic);
        const zones = [];
        if (heatIn > 0.001) {
          const poly = new Map(D.heatZones.map((z) => [z.slug, z.polygon]));
          for (const z of D.heat.zones) {
            const p = poly.get(z.slug);
            if (!p) continue;
            const col = z.level === 15 ? '#808080' : (CROWD[z.level] ?? '#808080');
            zones.push({ polygon: p, color: window.LUMap.hexA(col, 0.34 * heatIn), stroke: 'rgba(0,0,0,0)' });
          }
        }
        window.LUMap.drawVenue(ctx, cam, { features: D.map.features, extrudeBy: rise, heatZones: zones, heatFirst: true, labels: rise > 0.6 });
        ctx.restore();
        ctx.beginPath();
        ctx.roundRect(ox + 0.5, oy + 0.5, 1759, 469, 22);
        ctx.strokeStyle = 'rgba(255,255,255,0.10)';
        ctx.lineWidth = 1;
        ctx.stroke();
        ctx.restore();
      },
      render(local) {
        stats.style.opacity = String(LU.at(local, 4.0, 4.6, LU.ease.outQuint));
        attr.style.opacity = String(LU.at(local, 2.0, 2.6, LU.ease.outQuint));
      },
    };
  }

  // ---------------------------------------------------------------------------------------
  // chapter 7 — LOW-6 reports
  // ---------------------------------------------------------------------------------------
  function reports(body) {
    const grid = abs(mk('div', null, body), { left: '0px', top: '0px', width: '880px', height: '480px', display: 'grid',
      gridTemplateColumns: '1fr 1fr', gridTemplateRows: 'repeat(5, 1fr)', gap: '10px' });
    const tiles = D.categories.map((c) => {
      const el = mk('div', 'tile', grid,
        `<span class="code">${c.code}</span><span class="nm">${c.deskLabel}</span><span class="th">≥${c.threshold}</span>`);
      return el;
    });
    const side = abs(mk('div', 'card pad', body), { left: '920px', top: '0px', width: '840px', height: '480px' });
    side.innerHTML = `
      <div class="h2s" style="color:#fff">What a report carries</div>
      <div style="margin-top:14px;display:grid;gap:8px;font-family:var(--font-mono);font-size:13px">
        ${[['category', 'u8 · 0..9'], ['lat_e6 / lon_e6', 'i32 · 1e-6 deg'],
          ['created_at', 'u32 · unix s'], ['reporter_pk', '32 B Ed25519'],
          ['yes / no', 'counted per phone']].map(([a, b]) =>
          `<div style="display:flex;justify-content:space-between"><span style="color:#fff">${a}</span>
           <span style="color:rgba(255,255,255,.46)">${b}</span></div>`).join('')}</div>
      <div style="margin-top:16px;padding-top:14px;border-top:1px solid rgba(255,255,255,.09);
                  font-family:var(--font-mono);font-size:13px;color:#FF6A60">
        no note · no photo · no severity · no user id</div>
      <div style="margin-top:22px;border-top:1px solid rgba(255,255,255,.09);padding-top:18px">
        <div class="kpi" style="margin-bottom:12px">MEDICAL · THRESHOLD 3</div>
        <div style="display:flex;gap:8px" id="votebar">${[0, 1, 2].map((i) =>
          `<i data-v="${i}" style="display:block;height:10px;flex:1;border-radius:5px;background:rgba(255,255,255,.09)"></i>`).join('')}</div>
        <div class="kpi" id="voten" style="margin-top:10px">yes 0 · threshold 3</div>
        <div class="pill alert" id="confchip" style="margin-top:14px">Confirmed</div>
      </div>`;
    const bars = Array.from(side.querySelectorAll('[data-v]'));
    const voteN = side.querySelector('#voten');
    const conf = side.querySelector('#confchip');

    return {
      bg() {},
      render(local) {
        tiles.forEach((el, i) => {
          const p = LU.stagger(local, 0.4, i, 0.14, 0.6, LU.ease.outQuint);
          el.style.opacity = String(p);
          el.style.transform = `translate3d(0,${((1 - p) * 14).toFixed(1)}px,0)`;
          // medical and fire/smoke carry coral, lost person violet — the only accent on the rack
          const code = D.categories[i].code;
          if (code === 3) el.style.borderColor = 'rgba(226,76,248,.5)';
          if (code === 1) el.style.borderColor = 'rgba(255,106,96,.5)';
        });
        side.style.opacity = String(LU.at(local, 2.6, 3.2, LU.ease.outQuint));
        const yes = Math.min(3, Math.floor(LU.clamp((local - 8) / 2.2) * 3.99));
        bars.forEach((b, i) => {
          b.style.background = i < yes ? (yes >= 3 ? '#FF6A60' : '#00FF00') : 'rgba(255,255,255,.09)';
        });
        voteN.textContent = `yes ${yes} · threshold 3`;
        const showConf = yes >= 3;
        conf.style.display = showConf ? 'inline-flex' : 'none';
      },
    };
  }

  // ---------------------------------------------------------------------------------------
  // chapter 8 — organizer desk
  // ---------------------------------------------------------------------------------------
  function desk(body) {
    // the two reports this chapter uses, straight from the shipped seed
    const med = D.reports.find((r) => r.category === 1 && r.status !== 'expired') ?? D.reports[0];
    const others = D.reports.filter((r) => r.report_id !== med.report_id).slice(0, 5);

    const list = abs(mk('div', null, body), { left: '0px', top: '0px', width: '620px', display: 'grid', gap: '9px' });
    const listEls = others.concat([med]).map((r) => {
      const cat = D.categories[r.category];
      const el = mk('div', 'card', list, `
        <div style="padding:13px 16px;display:flex;align-items:center;gap:14px">
          <span style="font-family:var(--font-mono);font-size:20px;color:#00FF00;width:22px">${r.category}</span>
          <span style="font-family:var(--font-ui);font-weight:700;font-size:15px;color:#fff">${cat.deskLabel}</span>
          <span style="font-family:var(--font-mono);font-size:11px;color:rgba(255,255,255,.30)">z${r.zone_id}</span>
          <span style="margin-left:auto;font-family:var(--font-mono);font-size:12px;color:rgba(255,255,255,.46)">${r.yes}/${r.threshold}</span>
          <span style="font-family:var(--font-ui);font-weight:800;font-size:10px;letter-spacing:.12em;text-transform:uppercase;
                       padding:4px 9px;border-radius:999px;color:${r.status === 'resolved' ? '#00FF00' : r.status === 'escalated' ? '#FF6A60' : 'rgba(255,255,255,.6)'};
                       background:${r.status === 'resolved' ? 'rgba(0,255,0,.14)' : r.status === 'escalated' ? 'rgba(255,106,96,.14)' : 'rgba(255,255,255,.06)'}">${r.status}</span>
        </div>`);
      el.dataset.id = r.report_id;
      return el;
    });
    const medEl = listEls[listEls.length - 1];

    const detail = abs(mk('div', 'card pad', body), { left: '652px', top: '0px', width: '690px', height: '430px' });
    const cat = D.categories[med.category];
    detail.innerHTML = `
      <div style="display:flex;align-items:center;gap:12px">
        <span style="font-family:var(--font-mono);font-size:30px;color:#00FF00;line-height:1">${med.category}</span>
        <span class="h2s" style="color:#fff;font-size:26px">${cat.deskLabel}</span>
        <span class="pill alert" id="dstatus" style="margin-left:auto">confirmed</span>
      </div>
      <div style="margin-top:18px;display:grid;gap:9px;font-family:var(--font-mono);font-size:13px">
        ${[['position', `${med.lat}, ${med.lon} → ${Number(med.lat).toFixed(4)}, ${Number(med.lon).toFixed(4)}`],
          ['zone', `${med.zone_id}`],
          ['yes / no', `${med.yes} / ${med.no}`],
          ['threshold', `${med.threshold}`],
          ['expires', `${med.expires_at}`]].map(([a, b]) =>
          `<div style="display:flex;justify-content:space-between;gap:18px"><span style="color:rgba(255,255,255,.46)">${a}</span>
           <span style="color:#fff">${b}</span></div>`).join('')}</div>
      <div style="margin-top:16px;font-family:var(--font-mono);font-size:12px;color:rgba(255,255,255,.30)">
        desk renders 4 dp · stored position is 6 dp · no reporter is identified</div>
      <div style="margin-top:22px;display:flex;gap:12px;align-items:center">
        <span class="pill primary" id="resolve">Resolve</span>
        <span class="pill ghost">Close</span>
        <span class="kpi" id="resolveout" style="margin-left:8px"></span>
      </div>`;
    const resolveBtn = detail.querySelector('#resolve');
    const out = detail.querySelector('#resolveout');
    const dstatus = detail.querySelector('#dstatus');

    // mini map: real geometry, real report coordinates
    const core = D.map.features.filter((f) => !['path', 'fence', 'camping'].includes(f.kind));
    const MAPX = 80 + 1380, MAPY = 336, MAPW = 380, MAPH = 430;

    return {
      bg(ctx, local) {
        const a = LU.at(local, 0.6, 1.4, LU.ease.outCubic);
        if (a <= 0) return;
        ctx.save();
        ctx.globalAlpha = a;
        ctx.beginPath();
        ctx.roundRect(MAPX, MAPY, MAPW, MAPH, 18);
        ctx.fillStyle = '#0A0C0F';
        ctx.fill();
        ctx.clip();
        const cam = window.LUMap.frameVenue(core, {
          bearingDeg: -12, pitchDeg: 55,
          boxW: MAPW - 40, boxH: MAPH - 60,
          boxCx: MAPX + MAPW / 2, boxCy: MAPY + MAPH / 2,
          lon: 28.6429, lat: 43.9644,
        });
        window.LUMap.drawVenue(ctx, cam, { features: D.map.features, extrudeBy: 1, labels: false });
        ctx.restore();

        // pins for the visible reports; the resolved one disappears
        const proj = window.LUMap.makeProjector(cam);
        ctx.save();
        ctx.globalAlpha = a;
        for (const r of D.reports.slice(0, 8)) {
          const isMed = r.report_id === med.report_id;
          if (isMed && local > 13.5) continue;
          const [x, y] = proj.project(Number(r.lon), Number(r.lat), 0);
          if (x < MAPX + 6 || x > MAPX + MAPW - 6 || y < MAPY + 6 || y > MAPY + MAPH - 6) continue;
          const big = isMed;
          ctx.beginPath(); ctx.arc(x, y, big ? 13 : 8, 0, Math.PI * 2);
          ctx.fillStyle = isMed ? 'rgba(255,106,96,0.95)' : 'rgba(0,255,0,0.5)';
          ctx.fill();
          if (big) {
            ctx.strokeStyle = 'rgba(255,106,96,0.4)';
            ctx.lineWidth = 2;
            ctx.beginPath(); ctx.arc(x, y, 22, 0, Math.PI * 2); ctx.stroke();
          }
        }
        if (local > 13.5) {
          const p = LU.clamp((local - 13.5) / 1.2);
          const [x, y] = proj.project(Number(med.lon), Number(med.lat), 0);
          ctx.beginPath(); ctx.arc(x, y, 13 + p * 46, 0, Math.PI * 2);
          ctx.strokeStyle = `rgba(0,255,0,${(0.55 * (1 - p)).toFixed(3)})`;
          ctx.lineWidth = 2; ctx.stroke();
        }
        ctx.restore();
      },
      render(local) {
        listEls.forEach((el, i) => {
          const p = LU.stagger(local, 0.5, i, 0.12, 0.6, LU.ease.outQuint);
          el.style.opacity = String(p);
          el.style.transform = `translate3d(${((1 - p) * -16).toFixed(1)}px,0,0)`;
        });
        detail.style.opacity = String(LU.at(local, 3.6, 4.2, LU.ease.outQuint));
        detail.style.transform = `translate3d(${((1 - LU.at(local, 3.6, 4.2, LU.ease.outQuint)) * 18).toFixed(1)}px,0,0)`;
        medEl.style.borderColor = 'rgba(255,106,96,.45)';

        const down = local > 12.8 && local < 13.3;
        resolveBtn.style.transform = `scale(${down ? 0.96 : 1})`;
        const done = local > 13.3;
        resolveBtn.style.background = done ? 'rgba(255,255,255,.10)' : '#00FF00';
        resolveBtn.style.color = done ? '#00FF00' : '#000';
        resolveBtn.textContent = done ? 'Resolved' : 'Resolve';
        out.textContent = done ? 'signed RESOLVE frame sent' : '';
        dstatus.textContent = done ? 'resolved' : 'confirmed';
        dstatus.className = done ? 'pill accent-soft' : 'pill alert';
        dstatus.style.marginLeft = 'auto';
        medEl.style.opacity = done ? '0.45' : String(LU.stagger(local, 0.5, listEls.length - 1, 0.12, 0.6, LU.ease.outQuint));
      },
    };
  }

  // ---------------------------------------------------------------------------------------
  // chapter 9 — heat band
  // ---------------------------------------------------------------------------------------
  function heatBand(body) {
    const band = abs(mk('div', null, body), { left: '0px', top: '0px', width: '1760px', display: 'grid', gridTemplateColumns: 'repeat(16, 1fr)', gap: '6px' });
    const cells = D.heat.zones.map((z) => {
      const unknown = z.level === 15;
      const col = unknown ? '#2A2D2A' : CROWD[z.level];
      const el = mk('div', 'zcell', band, `<div class="zid">${z.zone_id}</div><div class="zl">${unknown ? 'no data' : z.name}</div>`);
      el.style.background = col;
      el.style.height = '108px';
      el.style.opacity = '0';
      el.style.color = unknown ? 'rgba(255,255,255,.55)' : 'rgba(0,0,0,.72)';
      if (unknown) { el.style.border = '1px dashed rgba(255,255,255,.55)'; el.style.background = 'rgba(255,255,255,.07)'; }
      return el;
    });
    const legend = abs(mk('div', null, body), { left: '0px', top: '248px', display: 'flex', gap: '26px', alignItems: 'center' });
    legend.innerHTML = ['QUIET', 'EASY', 'BUSY', 'CROWDED', 'PACKED'].map((l, i) =>
      `<span style="display:flex;align-items:center;gap:8px;font-family:var(--font-ui);font-weight:800;font-size:12px;letter-spacing:.18em;color:rgba(255,255,255,.66)">
        <i style="width:9px;height:9px;border-radius:50%;background:${CROWD[i]}"></i>${l}</span>`).join('')
      + `<span style="display:flex;align-items:center;gap:8px;font-family:var(--font-ui);font-weight:800;font-size:12px;letter-spacing:.18em;color:rgba(255,255,255,.40)">
        <i style="width:9px;height:9px;border-radius:50%;background:#2A2D2A;border:1px dashed rgba(255,255,255,.4)"></i>0x0F · NO DATA</span>`;

    const hex = (() => {
      const lv = D.heat.zones.map((z) => z.level);
      let out = '';
      for (let i = 0; i < lv.length; i += 2) out += ((lv[i] << 4) | (lv[i + 1] ?? 0)).toString(16).toUpperCase().padStart(2, '0') + ' ';
      return out.trim();
    })();
    const facts = abs(mk('div', 'card pad', body), { left: '0px', top: '308px', width: '1160px' });
    facts.innerHTML = `<div style="display:flex;gap:44px">
      ${[['32', 'ZONES'], ['4 bit', 'PER ZONE'], ['90 s', 'RE-SEND'], ['300 s', 'TTL'], ['3', 'MIN REPORTERS'], ['15 min', 'OVERRIDE WINS']].map(([n, l]) =>
        `<div><div style="font-family:var(--font-disp);font-stretch:extra-condensed;font-weight:900;font-size:34px;color:#fff;line-height:1">${n}</div>
         <div class="kpi" style="margin-top:6px">${l}</div></div>`).join('')}</div>
      <div style="margin-top:18px;padding-top:14px;border-top:1px solid rgba(255,255,255,.09);
                  font-family:var(--font-mono);font-size:13px;color:rgba(255,255,255,.46)">
        32 zones packed into 16 bytes <span style="color:#00FF00;margin-left:10px">${hex}</span></div>`;

    const noData = abs(mk('div', 'card pad', body), { left: '1196px', top: '308px', width: '564px' });
    const z0 = D.heat.zones.find((z) => z.level === 15);
    noData.innerHTML = `<div class="h2s" style="color:#fff">${z0 ? z0.name : 'No data zone'}</div>
      <div class="note" style="margin-top:12px">Level <span style="font-family:var(--font-mono);color:#fff">0x0F</span> means
      no current data: fewer than three distinct reporters in the window, and no fresh organizer override.
      The map shows it as grey, not as Quiet.</div>`;

    return {
      bg() {},
      render(local) {
        cells.forEach((el, i) => {
          const p = LU.stagger(local, 0.2, i, 0.045, 0.5, LU.ease.outQuint);
          el.style.opacity = String(p);
          el.style.transform = `translate3d(0,${((1 - p) * 14).toFixed(1)}px,0)`;
        });
        legend.style.opacity = String(LU.at(local, 2.2, 2.8, LU.ease.outQuint));
        facts.style.opacity = String(LU.at(local, 0.9, 1.5, LU.ease.outQuint));
        facts.style.transform = `translate3d(0,${((1 - LU.at(local, 0.9, 1.5, LU.ease.outQuint)) * 14).toFixed(1)}px,0)`;
        noData.style.opacity = String(LU.at(local, 6.0, 6.6, LU.ease.outQuint));
      },
    };
  }

  // ---------------------------------------------------------------------------------------
  // chapter 10 — close
  // ---------------------------------------------------------------------------------------
  function close(body) {
    const wrap = abs(mk('div', 'lockup', body), { top: '-120px' });
    wrap.innerHTML = `
      <div class="mark"><span>L</span></div>
      <div class="disp wm">LinkUp</div>
      <div class="pill primary">Works offline · Bluetooth on</div>
      <div class="mono" style="font-size:14px;letter-spacing:.2em;text-transform:uppercase;color:rgba(255,255,255,.46)">
        No account. No server.</div>`;
    return {
      bg() {},
      render(local) {
        const pm = LU.at(local, 0.2, 0.7, LU.ease.outQuint);
        wrap.querySelector('.mark').style.transform = `skew(-6deg) scale(${(0.84 + 0.16 * pm).toFixed(3)})`;
        wrap.querySelector('.mark').style.opacity = String(pm);
        LU.reveal(wrap.querySelector('.wm'), LU.at(local, 0.45, 1.0, LU.ease.outQuint), { dy: 26 });
        const p = LU.at(local, 0.8, 1.3, LU.ease.outQuint);
        wrap.querySelector('.pill').style.opacity = String(p);
        wrap.querySelector('.mono').style.opacity = String(LU.at(local, 1.1, 1.6, LU.ease.outQuint));
      },
    };
  }

  // ---------------------------------------------------------------------------------------
  const CH = [
    { label: '01 / COLD OPEN', from: 0, to: 18, kicker: 'LINKUP · FIELD NOTES', lines: ['THE NETWORK', 'GOES FIRST.'], build: coldOpen },
    { label: '02 / PAIRING', from: 18, to: 48, kicker: '01 / PAIRING', lines: ['ONE SCAN.', 'ONE CODE.'], build: pairing },
    { label: '03 / RELAY', from: 48, to: 88, kicker: '02 / MESSAGE RELAY', lines: ['A STRANGER', 'CARRIES IT.'], build: relay },
    { label: '04 / RADAR', from: 88, to: 120, kicker: '03 / FRIEND RADAR', lines: ['DISTANCE,', 'IN WORDS.'], build: radar },
    { label: '05 / ANNOUNCEMENTS', from: 120, to: 146, kicker: '04 / ANNOUNCEMENTS', lines: ['OFFICIAL,', 'OUT OF THE AIR.'], build: announcements },
    { label: '06 / OFFLINE MAP', from: 146, to: 178, kicker: '05 / OFFLINE MAP', lines: ['THE SITE,', 'OFFLINE.'], build: offlineMap },
    { label: '07 / REPORTS', from: 178, to: 224, kicker: '06 / ISSUE REPORTS · LOW-6', lines: ['TEN CATEGORIES.', 'CODES 0–9.'], build: reports },
    { label: '08 / ORGANIZER DESK', from: 224, to: 252, kicker: '07 / ORGANIZER DESK', lines: ['THE DESK', 'ANSWERS.'], build: desk },
    { label: '09 / HEAT', from: 252, to: 278, kicker: '08 / CROWD HEAT', lines: ['THIRTY-TWO ZONES.', 'FOUR BITS EACH.'], build: heatBand },
    { label: '10 / CLOSE', from: 278, to: 288, kicker: '', lines: [], build: close },
  ];

  LU.init({
    cut: 'walkthrough',
    duration: 288,
    fps: 24,
    setup(stage) {
      const { ctx, canvas } = LU.canvas(stage, W, H);
      stage.insertBefore(canvas, stage.querySelector('.wt-top'));

      const root = LU.$('#chapters');
      for (const c of CH) {
        const el = mk('div', 'chapter', root);
        el.style.display = 'none';
        const head = mk('div', 'head', el);
        if (c.kicker) {
          const k = mk('span', 'k', head);
          k.textContent = c.kicker;
        }
        c.lineEls = c.lines.map((text) => {
          const line = mk('div', 'l', head);
          const span = mk('span', 'disp', line);
          span.textContent = text;
          LU.fit(span, 900, 84, 30);
          return span;
        });
        const body = mk('div', 'body', el);
        c.el = el;
        c.head = head;
        c.impl = c.build(body);
      }

      const capBand = LU.$('#capband');
      const capText = LU.$('#captext');
      const chapEl = LU.$('#chap');
      const tcEl = LU.$('#tc');
      const progEl = LU.$('#prog');

      return function draw(t) {
        ctx.clearRect(0, 0, W, H);
        let current = CH[CH.length - 1];
        for (const c of CH) {
          const vis = t >= c.from && t < c.to;
          c.el.style.display = vis ? 'block' : 'none';
          if (!vis) continue;
          current = c;
          const local = t - c.from;
          const dur = c.to - c.from;
          const pin = LU.at(local, 0.02, 0.55, LU.ease.outQuint);
          const pout = LU.at(local, dur - 0.5, dur - 0.05, LU.ease.inCubic);
          c.el.style.opacity = String(Math.min(pin, 1 - pout));
          c.lineEls.forEach((span, i) => {
            LU.reveal(span, LU.stagger(local, 0.08, i, 0.1, 0.7, LU.ease.outQuint), { dy: 26 });
          });
          c.impl.bg.call(c.impl, ctx, local, dur);
          c.impl.render(local, dur);
        }
        // burned captions: same cues, same timings as out/linkup-walkthrough.srt
        const cue = D.captions.find((c) => t >= c.from && t < c.to);
        if (!cue) { capBand.style.opacity = '0'; }
        else {
          if (capText.textContent !== cue.text) capText.textContent = cue.text;
          const inP = LU.at(t, cue.from, cue.from + 0.18, LU.ease.outCubic);
          const outP = LU.at(t, cue.to - 0.18, cue.to, LU.ease.inCubic);
          capBand.style.opacity = String(Math.min(inP, 1 - outP));
          capBand.style.transform = `translate3d(0, ${((1 - inP) * 8).toFixed(2)}px, 0)`;
        }

        chapEl.textContent = current.label;
        tcEl.textContent = `${mmss(t)} / 4:48`;
        progEl.style.width = `${((t / 288) * 100).toFixed(2)}%`;
      };
    },
  });
})();
