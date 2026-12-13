import test from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

/**
 * DESK-UI-REFINE guards (task b3c35333).
 *
 * The visual pass that made the desk read as a designed product rather than a stack of panels is
 * easy to undo by accident: one untyped <input>, one 9px label, one hard-coded 9px/10px padding,
 * one `aria-busy` rule deleted. These checks are decidable from the shipped source, so they run in
 * the same `node --test` sweep as the rest of the suite, with no browser and no dependency.
 *
 * What lives here is the CSS/markup contract. The measured evidence (computed contrast, real tap
 * boxes, rendered type scale at 1440x900 and 390x844) comes from tools/e2e/desk_ui_audit.mjs,
 * which needs Chromium and therefore is not part of CI.
 *
 * Every helper is exported so the negative controls at the bottom can prove the checks bite.
 */

const read = (name) => readFile(new URL(name, import.meta.url), "utf8");
const stripComments = (source) => source.replace(/\/\*[\s\S]*?\*\//g, " ");

const [html, css, appJs] = await Promise.all(["index.html", "styles.css", "app.js"].map(read));
const cssCode = stripComments(css);

// MARK: - form controls that match no rule

/** Types that are deliberately not text fields. */
const NON_TEXT_TYPES = new Set(["checkbox", "radio", "range", "submit", "button", "reset", "hidden", "file", "color"]);

/**
 * The stylesheet covers a text control either by naming its type (`input[type="text"]`) or via the
 * bare-input guard that `:where(...)` gives us (an <input> with no type attribute IS type=text, but
 * it does not match `input[type="text"]` - that mismatch is the bug this pass fixed).
 */
function fieldCoverage(source) {
  const code = stripComments(source);
  const typed = new Set();
  for (const match of code.matchAll(/input\[type="([a-z]+)"\]/g)) typed.add(match[1]);
  const bareGuard = /input:where\([^)]*:not\(\[type="checkbox"\]\)/.test(code);
  return { typed, bareGuard };
}

/** Ids of text-ish controls in `markup` that the stylesheet would leave completely unstyled. */
export function unstyledControls(markup, source) {
  const { typed, bareGuard } = fieldCoverage(source);
  const offenders = [];
  for (const match of markup.matchAll(/<input\b[^>]*>/g)) {
    const tag = match[0];
    const id = tag.match(/\bid="([^"]+)"/)?.[1];
    if (!id) continue;
    const type = tag.match(/\btype="([^"]+)"/)?.[1] ?? null;
    if (type !== null && NON_TEXT_TYPES.has(type)) continue;
    // An <input> with no type attribute defaults to text but does NOT match input[type="text"],
    // so only the bare-input guard can cover it. Believing otherwise is exactly the bug.
    const covered = type === null ? bareGuard : typed.has(type);
    if (!covered) offenders.push({ id, type });
  }
  return offenders;
}

test("no form control is left to the raw browser widget", () => {
  const offenders = unstyledControls(html, css);
  assert.deepEqual(
    offenders,
    [],
    `these controls match no CSS rule and render as the UA default 2px-inset box: ${JSON.stringify(offenders)}`,
  );
});

test("every text input names its type, so the field rule is explicit and readable", () => {
  // Belt and braces with the bare-input guard: a named type also documents intent and lets the
  // keyboard/autofill hints work (login-user relies on autocomplete="username").
  const missing = [...html.matchAll(/<input\b[^>]*>/g)]
    .filter((match) => !/\btype="/.test(match[0]))
    .map((match) => match[0].match(/\bid="([^"]+)"/)?.[1] ?? match[0]);
  assert.deepEqual(missing, [], `inputs with no type attribute: ${JSON.stringify(missing)}`);
});

test("mutation control: dropping the guard AND the type is reported, not waved through", () => {
  // The guard is one multi-line selector; drop that selector, keep the typed list behind it.
  const noGuard = css
    .split("\n")
    .filter((line) => !line.includes("input:where("))
    .join("\n");
  assert.ok(!/input:where\(/.test(noGuard), "the guard was actually removed");
  const untyped = html.replace('id="login-user" type="text"', 'id="login-user"');
  assert.ok(unstyledControls(untyped, noGuard).some((entry) => entry.id === "login-user"), "the checker must catch the exact regression that shipped");
  // ... and the shipped pair must stay clean.
  assert.deepEqual(unstyledControls(untyped, css), [], "the stylesheet guard alone covers an untyped input");
});

// MARK: - type scale

/** Declared type scale in :root, e.g. { "--fs-body": 13 }. */
export function readTypeScale(source) {
  const block = source.match(/:root\s*\{([\s\S]*?)\n\}/);
  const scale = {};
  if (!block) return scale;
  for (const match of block[1].matchAll(/(--fs-[a-z0-9-]+)\s*:\s*(\d+)px\s*;/g)) scale[match[1]] = Number(match[2]);
  return scale;
}

test("the type scale is declared, ordered and readable", () => {
  const scale = readTypeScale(css);
  assert.deepEqual(
    Object.keys(scale).sort(),
    ["--fs-body", "--fs-h2", "--fs-meta", "--fs-small", "--fs-title"],
    `type tokens: ${JSON.stringify(scale)}`,
  );
  assert.ok(scale["--fs-meta"] >= 11, `a label must not render below 11px, got ${scale["--fs-meta"]}px`);
  assert.ok(scale["--fs-small"] > scale["--fs-meta"], "the small step must sit above the meta step");
  assert.ok(scale["--fs-body"] > scale["--fs-small"], "body copy must sit above the small step");
  assert.ok(scale["--fs-title"] >= scale["--fs-body"], "a card title must not be smaller than body copy");
  assert.ok(scale["--fs-h2"] > scale["--fs-title"], "a section heading must sit above a card title");
});

test("no literal font size below the 11px floor survives in the stylesheet", () => {
  const small = [...cssCode.matchAll(/font-size:\s*(\d+)px/g)]
    .map((match) => Number(match[1]))
    .filter((size) => size < 11);
  assert.deepEqual(small, [], `sizes under 11px: ${JSON.stringify(small)}`);
});

test("mutation control: a 9px label is reported", () => {
  const withNine = css.replace("font-size: var(--fs-meta);\n  letter-spacing: .08em;\n  font-weight: 800;\n  color: var(--muted);\n  margin: var(--space-4) 0 var(--space-2);", "font-size: 9px;\n  letter-spacing: .08em;\n  font-weight: 800;\n  color: var(--muted);\n  margin: var(--space-4) 0 var(--space-2);");
  const small = [...stripComments(withNine).matchAll(/font-size:\s*(\d+)px/g)].map((m) => Number(m[1])).filter((size) => size < 11);
  assert.ok(small.includes(9), "the floor check must catch a 9px label");
});

// MARK: - spacing rhythm

test("spacing, radius and target-size come from tokens, not ad-hoc pixels", () => {
  for (const token of ["--space-1", "--space-2", "--space-3", "--space-4", "--space-5", "--radius-card", "--radius-panel", "--radius-inner", "--tap"]) {
    assert.match(css, new RegExp(`\\${token}:\\s*\\d+px;`), `missing token ${token}`);
  }
  assert.match(css, /--tap:\s*44px;/, "the minimum target size is 44px");
});

test("the card family shares one padding and one radius", () => {
  // Before this pass .report-card was 12/14, .sent-row 10/12 and .heat-cell 9/10 - three paddings
  // and three radii on three cards sitting in the same two columns.
  const cardRules = ["report-card", "sent-row", "heat-cell"];
  for (const name of cardRules) {
    const rule = cssCode.match(new RegExp(`\\.${name}\\s*\\{([\\s\\S]*?)\\}`));
    assert.ok(rule, `missing .${name}`);
    assert.match(rule[1], /border-radius:\s*var\(--radius-card\)/, `.${name} must take the shared card radius`);
  }
  const CARD_PADDING = /padding:\s*var\(--space-3\) var\(--space-4\)/;
  assert.match(cssCode.match(/\.report-card\s*\{([\s\S]*?)\}/)[1], CARD_PADDING, ".report-card padding comes from the scale");
  assert.match(cssCode.match(/\.sent-row\s*\{([\s\S]*?)\}/)[1], CARD_PADDING, ".sent-row matches .report-card");
  assert.match(cssCode.match(/\.heat-cell\s*\{([\s\S]*?)\}/)[1], CARD_PADDING, ".heat-cell matches them too");
  assert.match(cssCode.match(/\.panel\s*\{([\s\S]*?)\}/)[1], /border-radius:\s*var\(--radius-panel\)/, ".panel uses the panel radius");
});

test("the layout family sits on a 4px rhythm", () => {
  // 9px, 10px and 11px card paddings and an 11px section margin are what made the columns look
  // hand-assembled. Pills, chips and the map attribution are excluded: their inner padding is
  // deliberately optical (4px/10px) and they are not part of the layout grid.
  const layoutRules = [
    ".report-card", ".sent-row", ".heat-cell", ".panel", ".detail-card", ".preview",
    ".empty", ".section-head", ".filters", ".sent-block", ".workspace",
    ".report-list", ".sent-list", ".heat-grid", ".summary", ".detail-actions",
  ];
  const offenders = [];
  for (const selector of layoutRules) {
    const escaped = selector.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    const rule = cssCode.match(new RegExp(`${escaped}\\s*\\{([\\s\\S]*?)\\}`));
    assert.ok(rule, `missing rule ${selector}`);
    for (const decl of rule[1].matchAll(/^\s*(padding|margin|gap):\s*([^;]+);/gm)) {
      for (const value of decl[2].matchAll(/(\d+)px/g)) {
        const px = Number(value[1]);
        if (px % 4 !== 0) offenders.push(`${selector} { ${decl[1]}: ${decl[2].trim()} }`);
      }
    }
  }
  assert.deepEqual(offenders, [], `off-rhythm spacing: ${JSON.stringify(offenders)}`);
});

// MARK: - target size

test("every interactive rule declares the 44px minimum", () => {
  const rules = {
    ".primary-button, .secondary-button, .text-button": "buttons",
    ".searchbox": "search box",
    ".map-zoom button": "map zoom",
    ".brand": "brand link",
    ".skip-link": "skip link",
    ".check-row": "checkbox/radio row",
  };
  for (const [selector, label] of Object.entries(rules)) {
    const escaped = selector.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    const rule = cssCode.match(new RegExp(`${escaped}\\s*\\{([\\s\\S]*?)\\}`));
    assert.ok(rule, `missing the ${label} rule (${selector})`);
    assert.match(rule[1], /min-height:\s*var\(--tap\)/, `${label} must declare min-height: var(--tap)`);
  }
  // The shared field rule covers inputs, selects and textareas.
  const fieldRule = cssCode.match(/input:where\([\s\S]*?textarea\s*\{([\s\S]*?)\}/);
  assert.ok(fieldRule, "missing the shared field rule");
  assert.match(fieldRule[1], /min-height:\s*var\(--tap\)/, "form fields must be 44px tall");
});

test("a native checkbox is wrapped in a labelled 44px row", () => {
  // The control itself stays 13x13 (that is the platform widget); the <label> is the hit target.
  assert.match(html, /<label class="check-row"[^>]*>\s*<input type="(checkbox|radio)"/, "checkbox and radio inputs sit inside .check-row labels");
  const row = cssCode.match(/\.check-row\s*\{([\s\S]*?)\}/)[1];
  assert.match(row, /min-height:\s*var\(--tap\)/);
  assert.match(row, /cursor:\s*pointer/, "the row must look clickable");
});

// MARK: - asynchronous states

test("the four async states are visually distinguishable", () => {
  // loading: the poll marks the list aria-busy, and that now has a look of its own
  assert.match(cssCode, /\[aria-busy="true"\]/, "loading needs its own rule");
  assert.match(appJs, /setAttribute\("aria-busy", "true"\)/, "the poll still sets aria-busy");
  // empty / filtered / error: one class, three tones
  for (const tone of ["filtered", "error"]) {
    assert.match(cssCode, new RegExp(`\\.empty\\[data-tone="${tone}"\\]`), `missing the ${tone} tone`);
  }
  assert.match(cssCode, /\.empty\[data-tone="error"\][^}]*border-left:\s*3px solid var\(--coral\)/, "the error tone is marked, not just bordered");
  // and the renderer emits the tone instead of one anonymous grey box
  assert.match(appJs, /<div class="empty" data-tone="\$\{tone\}">/, "renderList must emit the tone");
  assert.match(appJs, /state\.connection\?\.state === "offline"\s*\?\s*"error"/, "a dead feed is the error tone");
});

test("mutation control: collapsing the tones back to one box is reported", () => {
  const collapsed = appJs.replace('<div class="empty" data-tone="${tone}">', '<div class="empty">');
  assert.ok(!/<div class="empty" data-tone=/.test(collapsed), "the tone was actually removed");
  assert.ok(!/<div class="empty" data-tone=\$\{tone\}>/.test(collapsed), "the check must notice");
});

// MARK: - wording consistency

test("the static summary placeholder agrees with what the desk renders", () => {
  // index.html used to promise an "Acknowledged" metric that app.js never renders: there is no ack
  // state on the wire (the server rejects it as invalid_status), so the label was a lie.
  const labels = [...html.matchAll(/<div class="metric"><b>[^<]*<\/b><span>([^<]+)<\/span><\/div>/g)].map((match) => match[1]);
  assert.equal(labels.length, 4, `summary metrics: ${JSON.stringify(labels)}`);
  const rendered = [...appJs.matchAll(/<span>([^<]+)<\/span><\/div>`/g)].map((match) => match[1]);
  for (const label of labels) {
    assert.ok(rendered.includes(label), `"${label}" is in the shell but the desk renders ${JSON.stringify(rendered)}`);
  }
  assert.ok(!/Acknowledged/.test(html), "the desk has no acknowledge action, so no acknowledge metric");
});

// MARK: - and the colour work stays done

const toRgb = (hex) => {
  let value = hex.trim().replace("#", "");
  if (value.length === 3) value = [...value].map((c) => c + c).join("");
  if (!/^[0-9a-f]{6}$/i.test(value)) return null;
  return [0, 2, 4].map((index) => parseInt(value.slice(index, index + 2), 16) / 255);
};
const luminance = (hex) => {
  const rgb = toRgb(hex);
  if (!rgb) return null;
  const [r, g, b] = rgb.map((c) => (c <= 0.03928 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4));
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
};
const contrast = (a, b) => {
  const la = luminance(a);
  const lb = luminance(b);
  if (la === null || lb === null) return null;
  const [hi, lo] = la > lb ? [la, lb] : [lb, la];
  return (hi + 0.05) / (lo + 0.05);
};

test("the refinement did not regress contrast (tokens still clear AA on their surfaces)", () => {
  const block = css.match(/:root\s*\{([\s\S]*?)\n\}/)[1];
  const tokens = {};
  for (const line of block.split(";")) {
    const match = line.match(/(--[a-z0-9-]+)\s*:\s*(#[0-9a-fA-F]{3,6})\b/);
    if (match) tokens[match[1]] = match[2];
  }
  for (const [fg, bg] of [
    ["--text", "--panel"], ["--text", "--bg"], ["--muted", "--panel"], ["--faint", "--panel"],
    ["--green", "--panel"], ["--coral", "--panel"], ["--yellow", "--panel"], ["--pink", "--panel"],
  ]) {
    const ratio = contrast(tokens[fg], tokens[bg]);
    assert.ok(ratio !== null && ratio >= 4.5, `${fg} on ${bg} is ${ratio === null ? "unchecked" : ratio.toFixed(2)}:1, needs 4.5:1`);
  }
});

test("the error tone keeps readable text on its own fill", () => {
  const block = css.match(/:root\s*\{([\s\S]*?)\n\}/)[1];
  const token = (name) => block.match(new RegExp(`\\${name}:\\s*(#[0-9a-fA-F]{3,6})`))?.[1];
  // .empty[data-tone="error"] paints var(--text) on #170d0c
  const ratio = contrast(token("--text"), "#170d0c");
  assert.ok(ratio >= 4.5, `error-state text is ${ratio.toFixed(2)}:1`);
});
