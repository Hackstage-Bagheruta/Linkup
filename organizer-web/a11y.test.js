import test from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

/**
 * Accessibility guards for the organizer desk (task 3334f049).
 *
 * Everything here runs on the shipped files, without a browser, so CI catches a regression in
 * the same run as the rest of the suite. The axe-core pass and the scripted keyboard walkthrough
 * live outside the repo (headless chromium) because they need a real engine; this file covers
 * the parts that are decidable from the source: landmark and live-region wiring, skip link,
 * aria-current, table semantics, focus indicators, reduced motion, and the WCAG contrast of the
 * colour tokens at the sizes they are actually used.
 *
 * `auditMarkup` is exported so a mutation test can prove the checks are not vacuous: feed it a
 * copy of the markup with one thing removed and it must report a finding.
 */

const read = (name) => readFile(new URL(name, import.meta.url), "utf8");

/** Comments explain the changes; they are not stylesheet declarations. */
const stripComments = (source) => source
  .replace(/\/\*[\s\S]*?\*\//g, " ")
  .replace(/^\s*\/\/[^\n]*$/gm, " ");

const [html, css, appJs] = await Promise.all(["index.html", "styles.css", "app.js"].map(read));

// MARK: - WCAG 2.1 contrast, computed here so the tokens are checked, not assumed

const toRgb = (hex) => {
  let value = hex.trim().replace("#", "");
  if (value.length === 3) value = [...value].map((c) => c + c).join("");
  if (!/^[0-9a-f]{6}$/i.test(value)) return null;
  return [0, 2, 4].map((index) => parseInt(value.slice(index, index + 2), 16) / 255);
};

const relativeLuminance = (hex) => {
  const rgb = toRgb(hex);
  if (!rgb) return null;
  const [r, g, b] = rgb.map((channel) => (channel <= 0.03928 ? channel / 12.92 : ((channel + 0.055) / 1.055) ** 2.4));
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
};

export function contrastRatio(foreground, background) {
  const a = relativeLuminance(foreground);
  const b = relativeLuminance(background);
  if (a === null || b === null) return null;
  const [hi, lo] = a > b ? [a, b] : [b, a];
  return (hi + 0.05) / (lo + 0.05);
}

/** Colour tokens declared in :root, e.g. { "--bg": "#080908", ... }. */
export function readTokens(source) {
  const block = source.match(/:root\s*\{([\s\S]*?)\}/);
  const tokens = {};
  if (!block) return tokens;
  for (const line of block[1].split(";")) {
    const match = line.match(/(--[a-z0-9-]+)\s*:\s*(#[0-9a-fA-F]{3,6})\b/);
    if (match) tokens[match[1]] = match[2];
  }
  return tokens;
}

/** Text colours that the desk actually renders on the surfaces that actually exist. */
const TEXT_ON_SURFACE = [
  ["--text", "--panel"],
  ["--text", "--bg"],
  ["--muted", "--panel"],
  ["--muted", "--bg"],
  ["--faint", "--panel"],
  ["--faint", "--bg"],
  ["--green", "--panel"],
  ["--coral", "--panel"],
  ["--yellow", "--panel"],
  ["--pink", "--panel"],
];

test("every text token meets WCAG AA (4.5:1) on the surfaces it is used on", () => {
  const tokens = readTokens(css);
  assert.ok(Object.keys(tokens).length >= 10, `parsed tokens: ${Object.keys(tokens).join(", ")}`);
  const failures = [];
  for (const [foreground, background] of TEXT_ON_SURFACE) {
    const ratio = contrastRatio(tokens[foreground], tokens[background]);
    assert.ok(ratio !== null, `${foreground} on ${background} must be computable`);
    // The desk renders 9-13px label text, so the normal-text 4.5:1 threshold applies everywhere.
    if (ratio < 4.5) failures.push(`${foreground} on ${background} = ${ratio.toFixed(2)}:1`);
  }
  assert.deepEqual(failures, [], "tokens below 4.5:1");
  // The focus ring is a non-text indicator: WCAG 1.4.11 needs 3:1.
  assert.ok(contrastRatio(tokens["--green"], tokens["--bg"]) >= 3, "the focus ring must be visible against the page");
});

test("the old failing token is gone and the reason is recorded", () => {
  assert.ok(!/#687068/.test(stripComments(css)), "#687068 was 3.4-3.9:1 and must not come back as a declaration");
  const faded = readTokens(css)["--faint"];
  assert.ok(contrastRatio(faded, "#111311") >= 4.5, `--faint ${faded} must pass on the panel`);
  assert.match(css, /was #687068/, "the stylesheet says why the token changed");
});

// MARK: - structure, live regions, focus indicators

export function auditMarkup(markup, styles) {
  const findings = [];
  const add = (id, detail) => findings.push({ id, detail });

  if (!/<html lang="[a-z]{2}/.test(markup)) add("html-lang", "the document needs a language");
  if (!/<main\b/.test(markup)) add("landmark-main", "a main landmark is required");
  if (!/<a class="skip-link" href="#report-list">/.test(markup)) add("skip-link", "a skip link to the list is required");
  if (!/<table/.test(markup) || !/<th scope="col"/.test(markup)) add("table-semantics", "the POI table needs column headers");
  if (!/<caption class="visually-hidden"/.test(markup)) add("table-caption", "the table needs a caption");
  if (!/id="desk-toast"[^>]*role="status"[^>]*aria-live="polite"/.test(markup)) add("toast-live", "confirmations need a polite live region");
  if (!/id="feed-status"[^>]*aria-live="polite"/.test(markup)) add("feed-live", "the feed needs its own polite status region");
  if (!/id="report-list"[^>]*aria-busy/.test(markup)) add("feed-busy", "the feed should expose aria-busy");
  if (!/prefers-reduced-motion: reduce/.test(styles)) add("reduced-motion", "reduced motion must be honoured");
  if (!/:focus-visible\s*\{/.test(styles)) add("focus-visible", "a focus indicator is required");

  // Every control named by a label, an aria-label or a wrapping label — never a placeholder.
  for (const control of markup.match(/<(input|select|textarea)\b[^>]*>/gi) ?? []) {
    const id = control.match(/\bid="([^"]+)"/)?.[1];
    const labelled = /\baria-label=|\baria-labelledby=/.test(control)
      || (id && new RegExp(`<label[^>]*\\bfor="${id}"`).test(markup));
    if (!labelled) add("control-label", control.slice(0, 90));
  }

  return findings;
}

/** Requirements that live in the rendered templates rather than in the shell. */
export function auditScripts(source) {
  const findings = [];
  const add = (id, detail) => findings.push({ id, detail });
  if (!/aria-current="true"/.test(source)) add("aria-current", "the active filter needs aria-current");
  if (!/<button type="button" class="report-card/.test(source)) add("real-buttons", "report cards must be real buttons");
  if (!/function announce\(/.test(source)) add("single-live-region", "confirmations need one announce helper");
  for (const id of ["detail-status", "announce-status", "poi-status"]) {
    const tag = source.match(new RegExp(`<p[^>]*id="${id}"[^>]*>`))?.[0] ?? "";
    if (!tag) add("inline-status", `#${id} is missing`);
    else if (/role="status"|aria-live/.test(tag)) add("inline-status-live", `#${id} must not be a second live region`);
  }
  return findings;
}

test("the shipped markup and templates pass the source-level accessibility audit", () => {
  assert.deepEqual(auditMarkup(html, css), []);
  assert.deepEqual(auditScripts(`${html}\n${appJs}`), []);
});

test("mutation check: the audit is not vacuous (negative control)", () => {
  // Each mutation removes exactly one thing a keyboard or screen-reader user depends on.
  const markupMutations = [
    ["skip link", (value) => value.replace(/<a class="skip-link"[^>]*>[^<]*<\/a>/, "")],
    ["live region", (value) => value.replace('id="desk-toast" class="toast" role="status" aria-live="polite"', 'id="desk-toast" class="toast"')],
    ["table headers", (value) => value.replace(/<th scope="col">/g, "<td>")],
    ["control label", (value) => value.replace(/<label class="field-label" for="announcement-title">[\s\S]*?<\/label>/, "")],
    ["language", (value) => value.replace('lang="en"', "")],
    ["skip target", (value) => value.replace('id="report-list"', 'id="report-feed"')],
  ];
  for (const [name, mutate] of markupMutations) {
    const mutated = mutate(html);
    assert.notEqual(mutated, html, `the ${name} mutation must change the markup`);
    assert.ok(auditMarkup(mutated, css).length > 0, `removing the ${name} must be reported`);
  }

  const scriptMutations = [
    ["aria-current", (value) => value.replace(/aria-current="true"/g, "")],
    ["real buttons", (value) => value.replace(/<button type="button" class="report-card/g, '<div class="report-card')],
    ["single live region", (value) => value.replace(/function announce\(/, "function sayNothing(")],
  ];
  for (const [name, mutate] of scriptMutations) {
    const mutated = mutate(appJs);
    assert.notEqual(mutated, appJs, `the ${name} mutation must change the templates`);
    assert.ok(auditScripts(`${html}\n${mutated}`).length > 0, `removing the ${name} must be reported`);
  }

  // And the stylesheet-driven checks.
  assert.ok(auditMarkup(html, css.replace(/@media \(prefers-reduced-motion: reduce\)[\s\S]*?\n\}/, "")).length > 0, "dropping reduced motion must be reported");
  assert.ok(auditMarkup(html, css.replace(/:focus-visible/g, ":focus")).length > 0, "dropping the focus ring must be reported");
});

test("focus indicators cover every interactive element, not just buttons", () => {
  for (const selector of ["a:focus-visible", "button:focus-visible", "select:focus-visible", "input:focus-visible", "textarea:focus-visible", "[tabindex]:focus-visible"]) {
    assert.ok(css.includes(selector), `missing focus style for ${selector}`);
  }
  assert.match(css, /outline:\s*3px solid var\(--green\)/, "the ring is a solid 3px outline");
  assert.match(css, /outline-offset:\s*2px/, "the ring is offset so it is not clipped");
  assert.match(css, /\.primary-button:focus-visible[\s\S]{0,120}outline-color:\s*#ffffff/, "a green control needs a contrasting ring");
});

test("reduced motion disables transitions and transforms globally", () => {
  const block = css.match(/@media \(prefers-reduced-motion: reduce\) \{([\s\S]*?)\n\}/);
  assert.ok(block, "no prefers-reduced-motion block");
  assert.match(block[1], /transition-duration:\s*\.001ms !important/, "transitions must be neutralised");
  assert.match(block[1], /animation-duration:\s*\.001ms !important/, "animations must be neutralised");
  assert.match(block[1], /transform:\s*none/, "hover transforms must be neutralised");
});

test("the report feed is a list of real buttons and the map is decorative", () => {
  assert.match(appJs, /<button type="button" class="report-card/, "report cards are buttons");
  assert.ok(!/report-pin[^`]*role="button"/.test(appJs), "no fake button in the map");
  assert.ok(!/report-pin[^`]*tabindex="0"/.test(appJs), "map pins are not tab stops");
  assert.match(html, /id="venue-map"[^>]*aria-hidden="true"[^>]*focusable="false"/, "the map is hidden from AT");
  assert.match(html, /The map is a visual aid; the report list is the accessible view/, "and the page says so");
});

test("the skip link is the first focusable thing on the desk and targets the list", () => {
  const desk = html.slice(html.indexOf('id="desk-view"'));
  const firstAnchor = desk.search(/<(a|button|input|select|textarea)\b/);
  const skipAt = desk.indexOf('class="skip-link"');
  assert.ok(skipAt > 0 && skipAt < firstAnchor + 40, "the skip link comes before the top bar controls");
  assert.match(desk, /href="#report-list"/);
  assert.match(desk, /id="report-list"/, "the skip target exists");
  assert.match(css, /\.skip-link:focus-visible,[\s\S]{0,80}transform: translate\(-50%, 0\)/, "the skip link becomes visible on focus");
});

test("action confirmations are announced once, from one persistent region", () => {
  assert.match(appJs, /function announce\(/, "there is a single announce helper");
  const announceCalls = (appJs.match(/announce\(/g) ?? []).length;
  assert.ok(announceCalls >= 5, `expected the confirmations to use it (${announceCalls} calls)`);
  // The inline statuses stay for sighted context but must not be live regions of their own.
  // #detail-status is rendered by app.js, the other two live in the shell.
  for (const id of ["detail-status", "announce-status", "poi-status"]) {
    const tag = `${html}\n${appJs}`.match(new RegExp(`<p[^>]*id="${id}"[^>]*>`))?.[0] ?? "";
    assert.ok(tag, `#${id} must exist in the shell or the templates`);
    assert.ok(!/role="status"|aria-live/.test(tag), `#${id} must not be a second live region`);
  }
});

test("the data contract and the LOW-6 labels are untouched by this pass", async () => {
  const domain = await read("domain.js");
  const expected = ["overcrowding", "medical", "fight", "lost_person", "fire_smoke", "blocked_exit", "toilets_unusable", "no_water", "spill_flooding", "long_queue"];
  for (const [code, id] of expected.entries()) {
    assert.ok(new RegExp(`code: ${code}, id: "${id}"`).test(domain), `category ${code} (${id}) must stay as LOW-6 defines it`);
  }
  assert.ok(!/severity/i.test(domain.replace(/no severity on the wire/g, "")), "no severity in the domain model");
  const api = await read("api.js");
  for (const route of ["/session", "/reports", "/announcements", "/heat", "/venues", "/pois"]) {
    assert.ok(api.includes(route), `route ${route} is still called`);
  }
});
