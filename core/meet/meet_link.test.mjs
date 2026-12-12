import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { formatLink, formatMessage, parseMessage, MEET_CONSTANTS } from './meet_link.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const vectors = JSON.parse(fs.readFileSync(path.join(__dirname, 'traces', 'meet_link_vectors.json'), 'utf8'));

test('format vectors', () => {
  for (const v of vectors.format) {
    const out = formatMessage(v.input.sentence, v.input.poi, v.input.lat, v.input.lon);
    assert.deepEqual({ message: out.message, bytes: out.bytes, truncated: out.truncated }, v.expected, v.id);
    assert.ok(out.bytes <= MEET_CONSTANTS.maxMessageBytes, v.id);
  }
});

test('format errors', () => {
  for (const v of vectors.format_errors) {
    assert.throws(() => formatLink(v.input.poi, v.input.lat, v.input.lon), RangeError, v.id);
  }
});

test('parse vectors', () => {
  for (const v of vectors.parse) {
    const out = parseMessage(v.text);
    assert.deepEqual(out ? { card: true, ...out } : { card: false }, v.expected, v.id);
  }
});

test('round trip: the link is never cut and parses back', () => {
  for (const v of vectors.format) {
    const parsed = parseMessage(v.expected.message);
    assert.ok(parsed, v.id);
    assert.equal(parsed.poiId, v.input.poi, v.id);
    assert.ok(v.expected.message.endsWith(formatLink(v.input.poi, v.input.lat, v.input.lon)), v.id);
  }
});
