/* Offline "3D festival map" — an orthographic tilted projection of the real MAP-v1 geometry in
   fixtures/map/nibiru.geojson, drawn with the palette locked in
   android/app/src/main/java/org/linkup/app/map/MapPalette.kt (shared with iOS by MAP-3/MAP-4).
   Camera defaults match MapPalette.DEFAULT_PITCH_DEG (55°) and venues.json (zoom, bearing).
   Pure function of its arguments: no randomness, no time, no network. */
(function () {
  'use strict';
  const C = {
    BG_DARK: '#111318',
    AREA_DARK: '#1E2430',
    STAGE: '#0A84FF',
    TENT: '#5E5CE6',
    BAR: '#FF9F0A',
    FOOD: '#FF6B35',
    WC: '#30D158',
    MEDICAL: '#FF453A',
    INFO: '#64D2FF',
    CHARGING: '#FFD60A',
    WATER: '#32ADE6',
    ENTRANCE: '#34C759',
    EXIT: '#FF3B30',
    CAMPING: '#2C6E49',
    FENCE: '#8E8E93',
    PATH: '#636366',
    FALLBACK: '#8E8E93',
  };

  const KIND_COLOR = {
    stage: C.STAGE, tent: C.TENT, bar: C.BAR, food: C.FOOD, wc: C.WC, medical: C.MEDICAL,
    info: C.INFO, charging: C.CHARGING, water: C.WATER, entrance: C.ENTRANCE, exit: C.EXIT,
    camping: C.CAMPING, fence: C.FENCE, path: C.PATH, area: C.AREA_DARK,
  };

  const M_PER_DEG_LAT = 111320;
  const M_PER_DEG_LON = 111320 * Math.cos((43.964 * Math.PI) / 180);

  const hexA = (hex, a) => {
    const n = parseInt(hex.replace('#', ''), 16);
    return `rgba(${(n >> 16) & 255},${(n >> 8) & 255},${n & 255},${a})`;
  };
  const shade = (hex, f) => {
    const n = parseInt(hex.replace('#', ''), 16);
    const c = [(n >> 16) & 255, (n >> 8) & 255, n & 255].map((v) => Math.max(0, Math.min(255, Math.round(v * f))));
    return `rgb(${c[0]},${c[1]},${c[2]})`;
  };

  /**
   * Camera: { lon, lat, scalePxPerM, bearingDeg, pitchDeg, cx, cy }
   * Orthographic tilt — far/near depth is faked by the painter's order below, which is all this
   * map needs: the venue is a flat site with low extrusions.
   */
  function makeProjector(cam) {
    const b = (cam.bearingDeg * Math.PI) / 180;
    const cosB = Math.cos(b), sinB = Math.sin(b);
    const tilt = (cam.pitchDeg * Math.PI) / 180;
    const cosT = Math.cos(tilt), sinT = Math.sin(tilt);
    const s = cam.scalePxPerM;

    function project(lon, lat, h = 0) {
      // world metres, right-handed with +y north
      const wx = (lon - cam.lon) * M_PER_DEG_LON;
      const wy = (lat - cam.lat) * M_PER_DEG_LAT;
      // rotate the world so the camera bearing points "up" on screen
      const rx = wx * cosB - wy * sinB;
      const ry = wx * sinB + wy * cosB;
      // tilt: vertical metre scale is compressed by cos(pitch); height lifts by sin(pitch)
      return [
        cam.cx + rx * s,
        cam.cy - ry * s * cosT - h * s * sinT,
      ];
    }

    /** Screen-space "depth" used for painter's order (larger = nearer the viewer/bottom). */
    const depth = (lon, lat) => {
      const wy = (lat - cam.lat) * M_PER_DEG_LAT;
      const wx = (lon - cam.lon) * M_PER_DEG_LON;
      return wx * sinB + wy * cosB;
    };

    return { project, depth, cam };
  }

  function polygonPath(ctx, pts) {
    ctx.beginPath();
    ctx.moveTo(pts[0][0], pts[0][1]);
    for (let i = 1; i < pts.length; i++) ctx.lineTo(pts[i][0], pts[i][1]);
    ctx.closePath();
  }

  /**
   * Draws the venue. Options:
   *   features      LU_DATA.map.features
   *   heatByZone    optional Map<featureId or 1-based index, level> -> not used; heat is a separate layer
   *   heatZones     [{polygon:[[lon,lat]...], level}] to overlay, already resolved to a level
   *   opacity       overall alpha (used for fades)
   *   extrudeBy     multiplier on height_m (animates the buildings rising)
   *   labels        draw stage labels
   */
  function drawVenue(ctx, cam, opts = {}) {
    const p = makeProjector(cam);
    const features = opts.features ?? [];
    const extrude = opts.extrudeBy ?? 1;
    const alpha = opts.opacity ?? 1;
    ctx.save();
    ctx.globalAlpha = alpha;

    const paintHeat = () => {
      if (!opts.heatZones || !opts.heatZones.length) return;
      for (const z of opts.heatZones) {
        if (!z.polygon || z.polygon.length < 3) continue;
        const pts = z.polygon.map(([lon, lat]) => p.project(lon, lat, (opts.heatLift ?? 0.4)));
        polygonPath(ctx, pts);
        ctx.fillStyle = z.color;
        ctx.fill();
        ctx.strokeStyle = z.stroke ?? 'rgba(255,255,255,0.10)';
        ctx.lineWidth = 1;
        ctx.stroke();
      }
    };
    if (opts.heatFirst) paintHeat();

    // Paint far → near so near walls overdraw far ones.
    const ordered = features
      .map((f) => {
        const c = f.rings[0];
        let sl = 0, sn = 0;
        for (const [lon, lat] of c) { sl += lon; sn += lat; }
        return { f, d: p.depth(sl / c.length, sn / c.length) };
      })
      .sort((a, b) => a.d - b.d)
      .map((x) => x.f);

    for (const f of ordered) {
      const color = KIND_COLOR[f.kind] ?? C.FALLBACK;
      const isLine = f.line;

      for (const ring of f.rings) {
        if (isLine) {
          const pts = ring.map(([lon, lat]) => p.project(lon, lat, 0));
          ctx.beginPath();
          ctx.moveTo(pts[0][0], pts[0][1]);
          for (let i = 1; i < pts.length; i++) ctx.lineTo(pts[i][0], pts[i][1]);
          ctx.strokeStyle = f.kind === 'fence' ? hexA(C.FENCE, 0.5) : hexA(C.PATH, 0.42);
          ctx.lineWidth = f.kind === 'fence' ? 1.6 : 3.4;
          ctx.stroke();
          continue;
        }

        const h = (f.height_m ?? 0) * extrude;
        const base = ring.map(([lon, lat]) => p.project(lon, lat, 0));
        const top = ring.map(([lon, lat]) => p.project(lon, lat, h));

        if (h > 0) {
          // Side walls: only faces whose outward normal points toward the viewer are visible.
          for (let i = 0; i < ring.length - 1; i++) {
            const a = base[i], b = base[i + 1];
            const ta = top[i], tb = top[i + 1];
            if (b[1] + a[1] < ta[1] + tb[1]) continue; // back-facing
            ctx.beginPath();
            ctx.moveTo(a[0], a[1]);
            ctx.lineTo(b[0], b[1]);
            ctx.lineTo(tb[0], tb[1]);
            ctx.lineTo(ta[0], ta[1]);
            ctx.closePath();
            ctx.fillStyle = shade(color, 0.40);
            ctx.fill();
          }
          polygonPath(ctx, top);
          ctx.fillStyle = hexA(color, 0.96);
          ctx.fill();
          ctx.strokeStyle = shade(color, 1.45);
          ctx.lineWidth = 1.2;
          ctx.stroke();
        } else {
          polygonPath(ctx, base);
          ctx.fillStyle = f.kind === 'area' ? hexA(C.AREA_DARK, 0.92) : hexA(color, 0.85);
          ctx.fill();
          if (f.kind !== 'area') {
            ctx.strokeStyle = hexA(color, 0.9);
            ctx.lineWidth = 1;
            ctx.stroke();
          }
        }
      }
    }

    if (!opts.heatFirst) paintHeat();

    // Stage labels last so they sit on top of the geometry.
    if (opts.labels) {
      ctx.font = '600 15px Inter, "Noto Sans", sans-serif';
      ctx.letterSpacing = '2.4px';
      ctx.textAlign = 'center';
      for (const f of features) {
        if (f.kind !== 'stage' || !f.name) continue;
        const c = f.rings[0].reduce((a, [lon, lat]) => [a[0] + lon / f.rings[0].length, a[1] + lat / f.rings[0].length], [0, 0]);
        const [x, y] = p.project(c[0], c[1], (f.height_m ?? 0) * extrude);
        ctx.fillStyle = '#FFFFFF';
        ctx.fillText(f.name.toUpperCase(), x, y - 14);
      }
      ctx.letterSpacing = '0px';
    }

    ctx.restore();
    return p;
  }

  /**
   * Auto-frames the venue inside a pixel box: returns a camera whose projected geometry fits
   * `boxW` x `boxH` centred on (`boxCx`, `boxCy`). Deterministic — pure geometry, no guessing.
   */
  function frameVenue(features, opts) {
    const { bearingDeg = 0, pitchDeg = 55, boxW, boxH, boxCx, boxCy, lon, lat, widthPx } = opts;
    const probe = makeProjector({ lon, lat, scalePxPerM: 1, bearingDeg, pitchDeg, cx: 0, cy: 0 });
    let minX = Infinity, maxX = -Infinity, minY = Infinity, maxY = -Infinity;
    for (const f of features) {
      for (const ring of f.rings) {
        for (const [x, y] of ring) {
          const q = probe.project(x, y, (f.height_m ?? 0) * 0.5);
          if (q[0] < minX) minX = q[0];
          if (q[0] > maxX) maxX = q[0];
          if (q[1] < minY) minY = q[1];
          if (q[1] > maxY) maxY = q[1];
        }
      }
    }
    const scale = (widthPx ?? 1) * Math.min(boxW / (maxX - minX), boxH / (maxY - minY));
    return {
      lon, lat, bearingDeg, pitchDeg,
      scalePxPerM: scale,
      cx: boxCx - ((minX + maxX) / 2) * scale,
      cy: boxCy - ((minY + maxY) / 2) * scale,
    };
  }

  window.LUMap = { C, KIND_COLOR, makeProjector, drawVenue, frameVenue, hexA, shade, M_PER_DEG_LAT, M_PER_DEG_LON };
})();
