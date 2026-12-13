/**
 * MEET-1 (584a9bee): "Meet here" link line carried inside an ordinary MSG text.
 * Reference implementation of docs/spec/MEET-1.md. Deterministic; its bounds come from
 * fixtures/map/venues.json (task 850023c5) instead of a literal, so `constants.bbox` stays the default venue's
 * `selection_bbox`.
 *
 *   <sentence>\n linkup://meet?poi=<featureId>&lat=<6dp>&lon=<6dp>
 *
 * No wire-format change: old clients show the link line as text.
 */

import { defaultVenueBounds } from '../reports/venue_bounds.mjs';

/** The MEET-1 bounds are the default venue's `selection_bbox` from fixtures/map/venues.json (task 850023c5). */
const defaultVenueBox = defaultVenueBounds();

export const MEET_CONSTANTS = Object.freeze({
  scheme: 'linkup://meet?',
  /** SPEC §5.3 MSG text limit (UTF-8 bytes). */
  maxMessageBytes: 280,
  /** Appended when the sentence is cut to fit (U+2026, 3 UTF-8 bytes). */
  ellipsis: '…',
  maxPoiIdBytes: 64,
  /** Default venue bounding box (`venues.json` selection_bbox, inclusive) — never a literal. */
  bbox: Object.freeze({
    minLat: defaultVenueBox.minLat,
    maxLat: defaultVenueBox.maxLat,
    minLon: defaultVenueBox.minLon,
    maxLon: defaultVenueBox.maxLon,
  }),
});

const POI_RE = /^[a-z0-9-]{1,64}$/;
const COORD_RE = /^-?\d{1,3}\.\d{6}$/;
const LINE_RE = /^linkup:\/\/meet\?poi=([a-z0-9-]{1,64})&lat=(-?\d{1,3}\.\d{6})&lon=(-?\d{1,3}\.\d{6})$/;

const utf8Len = (s) => Buffer.byteLength(s, 'utf8');

/** Integer microdegrees, rounding half away from zero (same on every platform). */
export function toMicro(deg) {
  if (!Number.isFinite(deg)) throw new RangeError('non-finite coordinate');
  const scaled = Math.abs(deg) * 1e6;
  const micro = Math.floor(scaled + 0.5);
  return deg < 0 ? -micro : micro;
}

/** Fixed 6 decimals from microdegrees: 43964269 -> "43.964269", -500 -> "-0.000500". */
export function formatMicro(micro) {
  const neg = micro < 0;
  const abs = Math.abs(micro);
  const int = Math.floor(abs / 1e6);
  const frac = String(abs % 1e6).padStart(6, '0');
  return `${neg ? '-' : ''}${int}.${frac}`;
}

export function inBounds(lat, lon, bbox = MEET_CONSTANTS.bbox) {
  return lat >= bbox.minLat && lat <= bbox.maxLat && lon >= bbox.minLon && lon <= bbox.maxLon;
}

/** The link line for a place. Throws on an invalid POI id or a place outside the festival. */
export function formatLink(poiId, lat, lon) {
  if (!POI_RE.test(poiId)) throw new RangeError(`invalid poi id: ${poiId}`);
  const latS = formatMicro(toMicro(lat));
  const lonS = formatMicro(toMicro(lon));
  if (!inBounds(Number(latS), Number(lonS))) throw new RangeError('outside festival bbox');
  return `${MEET_CONSTANTS.scheme}poi=${poiId}&lat=${latS}&lon=${lonS}`;
}

/**
 * Full MSG text: the trimmed sentence, a newline, the link. The sentence (never the link) is cut on a
 * grapheme boundary, trailing whitespace removed and an ellipsis appended, so the whole text fits
 * maxMessageBytes. An empty sentence gives the link alone.
 */
export function formatMessage(sentence, poiId, lat, lon) {
  const link = formatLink(poiId, lat, lon);
  let text = sentence.trim();
  const budget = MEET_CONSTANTS.maxMessageBytes - utf8Len(link) - 1; // 1 = "\n"
  let truncated = false;
  if (utf8Len(text) > budget) {
    truncated = true;
    const room = budget - utf8Len(MEET_CONSTANTS.ellipsis);
    const seg = new Intl.Segmenter('en', { granularity: 'grapheme' });
    let out = '';
    for (const { segment } of seg.segment(text)) {
      if (utf8Len(out + segment) > room) break;
      out += segment;
    }
    text = out.trimEnd() + MEET_CONSTANTS.ellipsis;
  }
  const message = text.length === 0 ? link : `${text}\n${link}`;
  return { message, truncated, bytes: utf8Len(message) };
}

/**
 * Parses a received MSG text. Returns { sentence, poiId, lat, lon } when the LAST line is a valid link
 * inside the festival bbox, else null (show the whole text unchanged). `sentence` is everything before
 * the last line with trailing whitespace removed.
 */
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
  const sentence = cut < 0 ? '' : text.slice(0, cut).trimEnd();
  return { sentence, poiId, lat: latS, lon: lonS };
}
