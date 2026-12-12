#!/usr/bin/env node
/**
 * Generates (or with --check verifies byte-for-byte) core/meet/traces/meet_link_vectors.json,
 * the shared MEET-1 vectors for iOS and Android (docs/spec/MEET-1.md).
 *
 *   node core/meet/gen_meet.mjs          # write
 *   node core/meet/gen_meet.mjs --check  # verify, exit 1 on drift
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { MEET_CONSTANTS, formatLink, formatMessage, parseMessage } from './meet_link.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const OUT_PATH = path.join(__dirname, 'traces', 'meet_link_vectors.json');

const MAIN = { poi: 'stage-main', lat: 43.96585, lon: 28.64305 };
const WC = { poi: 'wc-north', lat: 43.968123, lon: 28.641987 };

function formatCase(id, sentence, place) {
  const out = formatMessage(sentence, place.poi, place.lat, place.lon);
  return {
    id,
    input: { sentence, poi: place.poi, lat: place.lat, lon: place.lon },
    expected: { message: out.message, bytes: out.bytes, truncated: out.truncated },
  };
}

function formatErrorCase(id, place, reason) {
  let threw = false;
  try {
    formatLink(place.poi, place.lat, place.lon);
  } catch {
    threw = true;
  }
  if (!threw) throw new Error(`${id} should have been rejected`);
  return { id, input: { sentence: 'Meet here?', poi: place.poi, lat: place.lat, lon: place.lon }, expected: { error: reason } };
}

function parseCase(id, text) {
  const out = parseMessage(text);
  return { id, text, expected: out ? { card: true, ...out } : { card: false } };
}

const longName = 'The Very Long Sunset Chill Garden Lounge Bar Next To The Ferris Wheel By The Beach';
const vectors = {
  spec: 'docs/spec/MEET-1.md',
  constants: {
    scheme: MEET_CONSTANTS.scheme,
    max_message_bytes: MEET_CONSTANTS.maxMessageBytes,
    ellipsis: MEET_CONSTANTS.ellipsis,
    max_poi_id_bytes: MEET_CONSTANTS.maxPoiIdBytes,
    bbox: MEET_CONSTANTS.bbox,
  },
  format: [
    formatCase('basic_stage', 'Meet at Main Stage?', MAIN),
    formatCase('trims_sentence', '   Meet at WC North?  \n', WC),
    formatCase('empty_sentence_link_only', '   ', MAIN),
    formatCase('rounds_to_6dp_down', 'Meet here?', { poi: 'food-north', lat: 43.96426949, lon: 28.64299949 }),
    formatCase('rounds_to_6dp_up', 'Meet here?', { poi: 'food-north', lat: 43.96426951, lon: 28.64299951 }),
    formatCase('long_name_truncated', `Meet at ${longName}? ${longName}. ${longName}. ${longName}!`, MAIN),
    formatCase('emoji_not_split', `Meet here ${'🎉👨‍👩‍👧'.repeat(40)}`, MAIN),
    formatCase('exactly_fits', 'x'.repeat(280 - 1 - formatLink(MAIN.poi, MAIN.lat, MAIN.lon).length), MAIN),
    formatCase('one_byte_over', 'x'.repeat(281 - 1 - formatLink(MAIN.poi, MAIN.lat, MAIN.lon).length), MAIN),
  ],
  format_errors: [
    formatErrorCase('outside_bbox_bucharest', { poi: 'stage-main', lat: 44.4268, lon: 26.1025 }, 'out_of_bounds'),
    formatErrorCase('outside_bbox_just_north', { poi: 'stage-main', lat: 43.985001, lon: 28.64 }, 'out_of_bounds'),
    formatErrorCase('poi_uppercase', { poi: 'Stage-Main', lat: MAIN.lat, lon: MAIN.lon }, 'invalid_poi'),
    formatErrorCase('poi_too_long', { poi: 'a'.repeat(65), lat: MAIN.lat, lon: MAIN.lon }, 'invalid_poi'),
  ],
  parse: [
    parseCase('card_basic', 'Meet at Main Stage?\nlinkup://meet?poi=stage-main&lat=43.965850&lon=28.643050'),
    parseCase('card_link_only', 'linkup://meet?poi=stage-main&lat=43.965850&lon=28.643050'),
    parseCase('card_multiline_sentence', 'Hey!\nMeet at the bar  \nlinkup://meet?poi=bar-promenade&lat=43.962000&lon=28.645000'),
    parseCase('card_unknown_poi_uses_latlon', 'Meet here\nlinkup://meet?poi=not-on-map&lat=43.960000&lon=28.640000'),
    parseCase('card_bbox_edge_inclusive', 'Edge\nlinkup://meet?poi=edge&lat=43.985000&lon=28.665000'),
    parseCase('plain_out_of_bbox', 'Meet here\nlinkup://meet?poi=stage-main&lat=44.426800&lon=26.102500'),
    parseCase('plain_not_last_line', 'linkup://meet?poi=stage-main&lat=43.965850&lon=28.643050\nsee you'),
    parseCase('plain_5dp', 'Meet\nlinkup://meet?poi=stage-main&lat=43.96585&lon=28.64305'),
    parseCase('plain_param_order', 'Meet\nlinkup://meet?lat=43.965850&lon=28.643050&poi=stage-main'),
    parseCase('plain_extra_param', 'Meet\nlinkup://meet?poi=stage-main&lat=43.965850&lon=28.643050&x=1'),
    parseCase('plain_trailing_space', 'Meet\nlinkup://meet?poi=stage-main&lat=43.965850&lon=28.643050 '),
    parseCase('plain_uppercase_poi', 'Meet\nlinkup://meet?poi=Stage-Main&lat=43.965850&lon=28.643050'),
    parseCase('plain_other_scheme', 'Meet\nhttps://meet?poi=stage-main&lat=43.965850&lon=28.643050'),
    parseCase('plain_no_link', 'Meet at Main Stage?'),
    parseCase('plain_crlf', 'Meet\r\nlinkup://meet?poi=stage-main&lat=43.965850&lon=28.643050\r'),
  ],
};

const json = JSON.stringify(vectors, null, 2) + '\n';
if (process.argv.includes('--check')) {
  const current = fs.existsSync(OUT_PATH) ? fs.readFileSync(OUT_PATH, 'utf8') : '';
  if (current !== json) {
    console.error(`${OUT_PATH} is out of date; run node core/meet/gen_meet.mjs`);
    process.exit(1);
  }
  console.log('meet_link_vectors.json up to date');
} else {
  fs.mkdirSync(path.dirname(OUT_PATH), { recursive: true });
  fs.writeFileSync(OUT_PATH, json);
  console.log(`wrote ${OUT_PATH}`);
}
