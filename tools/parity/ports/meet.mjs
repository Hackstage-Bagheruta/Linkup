/**
 * BUGHUNT-3: MEET-1 link line — formatLink / formatMessage / parse.
 *
 * reference: core/meet/meet_link.mjs (:44 formatMicro, :49 formatLink, :62 formatMessage, :87 parseMessage);
 *            vectors core/meet/traces/meet_link_vectors.json.
 * ios:       ios/LinkUp/Models/MeetLink.swift (:78 micro, :83 formatMicro, :95 formatLink, :109
 *            formatMessage, :135 parse, :161 parseLinkLine, :176 isCoordinate).
 * android:   android/app/src/main/java/org/linkup/app/ui/MeetLinkCodec.kt (:59 toMicro, :67 formatMicro,
 *            :87 formatLink, :104 formatMessage, :134 parseMessage, :159 splitGraphemeClusters).
 *
 * The three differ only in *how* they split graphemes when the sentence must be cut: core uses
 * Intl.Segmenter, iOS iterates Swift Characters, Android runs BreakIterator + a ZWJ/VS/modifier merge.
 * That file is transcribed with Intl.Segmenter for all three and the residual risk is recorded in the audit
 * doc (it is reachable only for sentences with emoji/ZWJ clusters that need truncation).
 */

const SCHEME = 'linkup://meet?';
const MAX_MESSAGE_BYTES = 280;
const ELLIPSIS = '\u2026';
const BBOX = { minLat: 43.945, maxLat: 43.985, minLon: 28.61, maxLon: 28.665 };
const POI_RE = /^[a-z0-9-]{1,64}$/;
const COORD_RE = /^-?\d{1,3}\.\d{6}$/;
const LINE_RE = /^linkup:\/\/meet\?poi=([a-z0-9-]{1,64})&lat=(-?\d{1,3}\.\d{6})&lon=(-?\d{1,3}\.\d{6})$/;

const utf8Len = (s) => Buffer.byteLength(s, 'utf8');

/** Half away from zero. core :28 toMicro / iOS :78 micro / Android :59 toMicro — all three identical. */
export function toMicro(deg) {
  const m = Math.floor(Math.abs(deg) * 1e6 + 0.5);
  return deg < 0 ? -m : m;
}

/** Fixed 6 decimals. core :36 / iOS :83 / Android :67. */
export function formatMicro(micro) {
  const abs = Math.abs(micro);
  const frac = String(abs % 1_000_000).padStart(6, '0');
  return `${micro < 0 ? '-' : ''}${Math.floor(abs / 1_000_000)}.${frac}`;
}

export function inBounds(lat, lon) {
  return lat >= BBOX.minLat && lat <= BBOX.maxLat && lon >= BBOX.minLon && lon <= BBOX.maxLon;
}

export function formatLink(poiId, lat, lon) {
  if (!POI_RE.test(poiId)) return { error: 'invalid_poi' };
  const latS = formatMicro(toMicro(lat));
  const lonS = formatMicro(toMicro(lon));
  if (!inBounds(Number(latS), Number(lonS))) return { error: 'out_of_bounds' };
  return { link: `${SCHEME}poi=${poiId}&lat=${latS}&lon=${lonS}` };
}

const segmenter = new Intl.Segmenter('en', { granularity: 'grapheme' });

export function formatMessage(sentence, poiId, lat, lon) {
  const l = formatLink(poiId, lat, lon);
  if (l.error) return { error: l.error };
  const link = l.link;
  let text = sentence.trim();
  const budget = MAX_MESSAGE_BYTES - utf8Len(link) - 1;
  let truncated = false;
  if (utf8Len(text) > budget) {
    truncated = true;
    const room = budget - utf8Len(ELLIPSIS);
    let out = '';
    for (const { segment } of segmenter.segment(text)) {
      if (utf8Len(out + segment) > room) break;
      out += segment;
    }
    text = out.trimEnd() + ELLIPSIS;
  }
  const message = text.length === 0 ? link : `${text}\n${link}`;
  return { message, truncated, bytes: utf8Len(message) };
}

export function parseMessage(text) {
  const cut = text.lastIndexOf('\n');
  const last = cut < 0 ? text : text.slice(cut + 1);
  const m = LINE_RE.exec(last);
  if (!m) return null;
  const [, poiId, latS, lonS] = m;
  if (!COORD_RE.test(latS) || !COORD_RE.test(lonS)) return null;
  const lat = Number(latS);
  const lon = Number(lonS);
  if (!inBounds(lat, lon)) return null;
  return { card: true, sentence: cut < 0 ? '' : text.slice(0, cut).trimEnd(), poiId, lat: latS, lon: lonS };
}
