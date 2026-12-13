/* Deterministic story renderer. The capture driver calls window.setFrame(t) for every frame. */
(function () {
  const data = window.DEMO_DATA;
  const params = new URLSearchParams(location.search);
  const cut = ['hero', 'teaser', 'walkthrough'].includes(params.get('cut')) ? params.get('cut') : 'hero';
  document.body.classList.add(cut);

  const TIMELINES = {
    hero: {
      duration: 30,
      shots: [
        ['s-title', 0, 4.5],
        ['s-radar', 4.5, 11],
        ['s-relay', 11, 18],
        ['s-map', 18, 24],
        ['s-desk', 24, 29],
        ['s-close', 29, 30],
      ],
      captions: [
        [0, 'Festivals fill up. Networks fail. LinkUp keeps working.'],
        [4.5, 'The radar shows who is close — honestly.'],
        [11, 'Messages hop from phone to phone. No internet.'],
        [18, 'A bundled map and signed crowd levels.'],
        [24, 'Organizers see the field and act.'],
        [29, 'LinkUp — find your friends, even off the grid.'],
      ],
    },
    teaser: {
      duration: 10,
      shots: [
        ['s-title', 0, 2],
        ['s-radar', 2, 4.5],
        ['s-relay', 4.5, 7],
        ['s-desk', 7, 9],
        ['s-close', 9, 10],
      ],
      captions: [
        [0, 'No signal? Still connected.'],
        [2, 'Bluetooth radar.'],
        [4.5, 'Messages that hop.'],
        [7, 'Organizers in the loop.'],
        [9, 'LinkUp'],
      ],
    },
    walkthrough: {
      duration: 180,
      shots: [
        ['s-title', 0, 14],
        ['s-radar', 14, 42],
        ['s-relay', 42, 75],
        ['s-map', 75, 115],
        ['s-desk', 115, 155],
        ['s-close', 155, 180],
      ],
      captions: [
        [0, 'The problem: a crowded festival with no usable network.'],
        [10, 'LinkUp is an offline-first Bluetooth mesh for friends.'],
        [14, 'Radar: distance, a point and an honest uncertainty halo.'],
        [30, 'No fake bearing when the compass or GPS is poor.'],
        [42, 'Messaging: A sends, B relays, C receives — all offline.'],
        [60, 'Signed frames, deduplicated across 1–2 hops.'],
        [75, 'The venue map is bundled; it works in Airplane Mode.'],
        [92, 'Crowd levels arrive as signed frames; report pins are approximate.'],
        [115, 'Organizer desk: reports, status actions and signed announcements.'],
        [136, 'A RESOLVE frame removes the report on every phone.'],
        [155, 'Privacy: no accounts, no precise coordinates on the desk, opt-in only.'],
        [170, 'LinkUp — when the network fails, the crowd still connects.'],
      ],
    },
  };

  const tl = TIMELINES[cut];
  const shots = [...document.querySelectorAll('.shot')];
  const captionEl = document.getElementById('caption');
  const chapterEl = document.getElementById('chapter');
  const progressEl = document.getElementById('progress');
  const caption = tl.captions;

  // --- radar
  const sweep = document.querySelector('#s-radar .sweep');
  const blip = document.getElementById('radar-blip');
  const radarLabel = document.getElementById('radar-label');
  const radarMeta = document.getElementById('radar-meta');

  // --- relay
  const packet = document.getElementById('packet');
  const relayStatus = document.getElementById('relay-status');
  const nodeA = document.getElementById('node-a');
  const nodeB = document.getElementById('node-b');
  const nodeC = document.getElementById('node-c');

  // --- map
  const heatGroup = document.getElementById('heat');
  const pinGroup = document.getElementById('pins');
  const bbox = data.venue.bbox;
  const mapW = 900;
  const mapH = 520;
  const project = (lat, lon) => [
    ((lon - bbox.min_lon) / (bbox.max_lon - bbox.min_lon)) * mapW,
    ((bbox.max_lat - lat) / (bbox.max_lat - bbox.min_lat)) * mapH,
  ];
  const levelColor = { 0: '#00ff00', 1: '#c4ff63', 2: '#f4d03f', 3: '#ff9d2e', 4: '#ff6a60', 15: '#444' };
  data.zones.forEach((zone) => {
    if (!zone.center) return;
    const [x, y] = project(zone.center[1], zone.center[0]);
    const c = document.createElementNS('http://www.w3.org/2000/svg', 'circle');
    c.setAttribute('cx', x.toFixed(1));
    c.setAttribute('cy', y.toFixed(1));
    c.setAttribute('r', String(24 + (zone.level === 15 ? 10 : zone.level * 12)));
    c.setAttribute('fill', levelColor[zone.level] || '#444');
    c.setAttribute('opacity', '0.22');
    heatGroup.append(c);
  });
  data.reports.slice(0, 6).forEach((r) => {
    const [x, y] = project(Number(r.lat), Number(r.lon));
    const g = document.createElementNS('http://www.w3.org/2000/svg', 'g');
    const c = document.createElementNS('http://www.w3.org/2000/svg', 'circle');
    c.setAttribute('cx', x.toFixed(1));
    c.setAttribute('cy', y.toFixed(1));
    c.setAttribute('r', '9');
    c.setAttribute('fill', r.status === 'resolved' ? '#00ff00' : '#ff6a60');
    c.setAttribute('stroke', '#000');
    c.setAttribute('stroke-width', '2');
    g.append(c);
    pinGroup.append(g);
  });

  // --- desk
  const deskReports = document.getElementById('desk-reports');
  data.reports.slice(0, 4).forEach((r, i) => {
    const row = document.createElement('div');
    row.className = 'report';
    const title = document.createElement('b');
    title.textContent = r.category_id.replace(/_/g, ' ');
    const meta = document.createElement('span');
    meta.textContent = `${r.zone_id} · ${r.yes} yes · ${r.no} no`;
    const status = document.createElement('em');
    status.textContent = r.status.toUpperCase();
    row.append(title, meta, status);
    if (i === 0) row.style.borderColor = 'rgba(255,106,96,.55)';
    deskReports.append(row);
  });
  const first = data.reports[0];
  if (first) {
    document.getElementById('desk-title').textContent = first.category_id.replace(/_/g, ' ');
    document.getElementById('desk-meta').textContent = `Zone ${first.zone_id} · ${first.yes} yes · ${first.no} no · ${first.status}`;
    document.getElementById('desk-count').textContent = String(first.yes + first.no);
  }

  function clamp(v, a, b) { return Math.max(a, Math.min(b, v)); }
  function lerp(a, b, p) { return a + (b - a) * p; }

  function activeShot(t) {
    for (const [id, from, to] of tl.shots) {
      if (t >= from && t < to) return { id, p: (t - from) / (to - from), from, to };
    }
    return null;
  }

  function radarAt(t, from, to) {
    const p = clamp((t - from) / (to - from), 0, 1);
    if (sweep) sweep.style.transform = `rotate(${(t * 72) % 360}deg)`;
    if (blip) {
      const angle = (t * 0.9) % (Math.PI * 2);
      const radius = lerp(70, 38, p);
      const x = 50 + Math.cos(angle) * radius * 0.35;
      const y = 50 + Math.sin(angle) * radius * 0.35;
      blip.style.left = `${x}%`;
      blip.style.top = `${y}%`;
    }
    const metres = Math.max(2, Math.round(lerp(14, 3, p)));
    if (radarLabel) radarLabel.textContent = `Nearby · ${metres} m`;
    if (radarMeta) radarMeta.textContent = `BLE · Airplane Mode · 0 network · halo = ${Math.round(6 + p * 2)} m`;
  }

  function relayAt(t, from, to) {
    const span = to - from;
    const p = clamp((t - from) / Math.max(1, span * 0.7), 0, 1);
    if (packet) {
      packet.style.left = `${lerp(8, 92, p)}%`;
      packet.style.opacity = p <= 0 ? '0' : '1';
    }
    if (relayStatus) {
      const phase = t - from;
      relayStatus.textContent = phase < span * 0.33 ? 'Sending…' : phase < span * 0.7 ? 'Relayed via B…' : phase < span * 0.9 ? 'Delivered to C ✓✓' : 'Offline · 0 bars · delivered';
    }
    if (nodeA) nodeA.style.borderColor = p >= 0 ? 'rgba(0,255,0,.8)' : 'rgba(255,255,255,.12)';
    if (nodeB) nodeB.style.borderColor = p > 0.35 ? 'rgba(226,76,248,.7)' : 'rgba(255,255,255,.12)';
    if (nodeC) nodeC.style.borderColor = p > 0.75 ? 'rgba(0,255,0,.8)' : 'rgba(255,255,255,.12)';
  }

  function mapAt(t, from, to) {
    const p = clamp((t - from) / (to - from), 0, 1);
    heatGroup.setAttribute('opacity', String(0.55 + 0.35 * Math.sin(p * Math.PI * 2)));
    pinGroup.setAttribute('opacity', String(0.8 + 0.2 * Math.sin(p * Math.PI * 2)));
  }

  function deskAt(t, from, to) {
    const p = clamp((t - from) / (to - from), 0, 1);
    const card = document.querySelector('.desk-detail');
    if (card) card.style.transform = `translateY(${(1 - p) * 8}px)`;
  }

  window.setFrame = function setFrame(t) {
    const clamped = clamp(Number(t) || 0, 0, tl.duration);
    const active = activeShot(clamped);
    for (const shot of shots) shot.classList.toggle('on', active && shot.id === active.id);
    if (active) {
      if (active.id === 's-radar') radarAt(clamped, active.from, active.to);
      if (active.id === 's-relay') relayAt(clamped, active.from, active.to);
      if (active.id === 's-map') mapAt(clamped, active.from, active.to);
      if (active.id === 's-desk') deskAt(clamped, active.from, active.to);
    }
    let cue = caption[0][1];
    for (const [at, text] of caption) if (clamped >= at) cue = text;
    if (captionEl) { captionEl.textContent = cue; captionEl.style.opacity = active && active.id !== 's-close' ? '1' : '0'; }
    if (chapterEl && cut === 'walkthrough') {
      const idx = tl.shots.findIndex(([id]) => active && id === active.id);
      chapterEl.textContent = `${String(idx + 1).padStart(2, '0')} / ${String(tl.shots.length).padStart(2, '0')}`;
    }
    if (progressEl) progressEl.style.width = `${(clamped / tl.duration) * 100}%`;
  };

  // Set an initial frame for browsers opened without a capture driver.
  window.setFrame(Number(params.get('t')) || 0);
})();
