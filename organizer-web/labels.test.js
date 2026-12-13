import test from "node:test";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

/**
 * Front-end guard for the organizer desk (the LinkUp equivalent of the bus repo's
 * tests/test_web_labels.py): no shouting labels, no unlabelled controls, no inline
 * handlers, no CDN/bundler and no hover-only interactions.
 */

const read = (name) => readFile(new URL(name, import.meta.url), "utf8");

const [html, css, appJs, domainJs, apiJs, pollJs] = await Promise.all(
  ["index.html", "styles.css", "app.js", "domain.js", "api.js", "poll.js"].map(read),
);

const sources = { "index.html": html, "styles.css": css, "app.js": appJs, "domain.js": domainJs, "api.js": apiJs, "poll.js": pollJs };

/** Visible text nodes of a markup string, without comments, script or style bodies. */
function textNodes(markup) {
  const stripped = markup
    .replace(/<!--[\s\S]*?-->/g, " ")
    .replace(/<(script|style)\b[\s\S]*?<\/\1>/gi, " ");
  return stripped
    .split(/<[^>]*>/)
    .map((chunk) => chunk.replace(/&[a-z#0-9]+;/gi, " ").replace(/\s+/g, " ").trim())
    .filter(Boolean);
}

/** Every backtick template literal in a JS module, minus its ${...} expressions. */
function templateLiterals(source) {
  const literals = source.match(/`(?:\\[\s\S]|[^`\\])*`/g) ?? [];
  return literals.map((literal) => {
    let out = literal.slice(1, -1);
    for (let i = 0; i < 6; i += 1) out = out.replace(/\$\{[^{}]*\}/g, " ");
    return out;
  });
}

/** Short acronyms stay allowed; anything shouted in four or more capitals is a label smell. */
const ALLOWED_ACRONYMS = new Set(["UTC", "POI", "POIS", "TTL", "PATCH", "GET", "POST", "DELETE", "PUT"]);
function shoutingWords(text) {
  return (text.match(/\b[A-Z][A-Z0-9]{3,}\b/g) ?? []).filter((word) => !ALLOWED_ACRONYMS.has(word));
}

const withoutComments = (source) => source
  .replace(/\/\*[\s\S]*?\*\//g, " ")
  .replace(/^\s*\/\/[^\n]*$/gm, " ");

test("no CSS upper-casing anywhere in the desk", () => {
  assert.ok(!/text-transform\s*:\s*(uppercase|capitalize)/i.test(withoutComments(css)), "styles.css must not upper-case text");
  for (const [name, source] of Object.entries(sources)) {
    assert.ok(!/text-transform\s*:\s*uppercase/i.test(withoutComments(source)), `${name} must not use text-transform: uppercase`);
  }
  for (const style of html.match(/style="[^"]*"/gi) ?? []) {
    assert.ok(!/uppercase/i.test(style), `inline style must not upper-case: ${style}`);
  }
});

test("no all-caps text nodes in the shell or in rendered templates", () => {
  const shell = textNodes(html);
  assert.ok(shell.length > 20, "the shell carries real labels to check");
  const shellOffenders = shell.flatMap((node) => shoutingWords(node).map((word) => `${word} in "${node}"`));
  assert.deepEqual(shellOffenders, [], "index.html shouts at the operator");

  const templateText = templateLiterals(appJs).flatMap((literal) => textNodes(literal));
  const templateOffenders = templateText.flatMap((node) => shoutingWords(node).map((word) => `${word} in "${node}"`));
  assert.deepEqual(templateOffenders, [], "a rendered template shouts at the operator");
});

test("every form control in the markup has a real label", () => {
  const controls = html.match(/<(input|select|textarea)\b[^>]*>/gi) ?? [];
  assert.ok(controls.length >= 8, "the desk has controls to label");
  const missing = [];
  for (const control of controls) {
    const id = control.match(/\bid="([^"]+)"/)?.[1];
    const labelled = /\baria-label=|\baria-labelledby=/.test(control)
      || (id && new RegExp(`<label[^>]*\\bfor="${id}"`).test(html));
    if (!labelled) missing.push(control);
  }
  assert.deepEqual(missing, [], "every input, select and textarea needs a label or aria-label");
});

test("every button and every generated control is named", () => {
  const buttons = html.match(/<button\b[^>]*>[\s\S]*?<\/button>/gi) ?? [];
  assert.ok(buttons.length >= 6, "the desk has buttons to check");
  for (const button of buttons) {
    const hasAriaLabel = /\baria-label=/.test(button);
    const inner = button.replace(/<[^>]*>/g, "").replace(/&[a-z#0-9]+;/gi, " ").trim();
    const hasVisibleName = inner.length > 0 || /<span[^>]*\baria-hidden="true"/.test(button);
    assert.ok(hasAriaLabel || hasVisibleName, `button needs an accessible name: ${button.slice(0, 80)}`);
  }

  for (const literal of templateLiterals(appJs)) {
    const controls = literal.match(/<(input|select|textarea)\b[^>]*>/gi) ?? [];
    if (!controls.length) continue;
    assert.ok(
      /\baria-label(ledby)?=/.test(literal) || /\bfor="/.test(literal) || /\bvisually-hidden/.test(literal),
      `generated controls must be labelled by aria-label or a wrapping label: ${literal.slice(0, 120)}`,
    );
  }
});

test("labels live in the markup, not only in placeholders", () => {
  const controls = html.match(/<(input|select|textarea)\b[^>]*>/gi) ?? [];
  const placeholderOnly = controls.filter((control) => /placeholder=/.test(control) && !/\baria-label=/.test(control)
    && !new RegExp(`<label[^>]*\\bfor="${control.match(/\bid="([^"]+)"/)?.[1]}"`).test(html));
  assert.deepEqual(placeholderOnly, [], "a placeholder is not a label");
});

test("the desk stays keyboard reachable", () => {
  // tabindex="-1" is allowed only on programmatic focus targets (a heading or a region that we
  // focus after an action); it must never remove a control from the tab order.
  const negativeTargets = [...html.matchAll(/<([a-z0-9]+)\b[^>]*tabindex="-1"[^>]*>/gi)].map((match) => match[1].toLowerCase());
  for (const tag of negativeTargets) {
    assert.ok(["h1", "h2", "h3", "div", "section"].includes(tag), `tabindex="-1" on <${tag}> is not a focus target`);
  }
  assert.ok(negativeTargets.length >= 2, "the desk heading and the detail region are focus targets");
  const controlsWithNegative = (html.match(/<(input|select|textarea|button|a)\b[^>]*tabindex="-1"/gi) ?? []);
  assert.deepEqual(controlsWithNegative, [], "no control is removed from the tab order");
  assert.ok(!/tabindex="[1-9]"/.test(html), "no positive tabindex reorders the page");
  // No clickable non-button elements: the report cards are real <button>s and the map is
  // decorative, so there is no role="button" shim left to keep focusable.
  const roleButtons = appJs.match(/<[a-z]+[^>]*role="button"[^>]*>/gi) ?? [];
  assert.deepEqual(roleButtons, [], "no fake buttons in the templates");
  assert.match(appJs, /class="report-card/, "report cards are real buttons");
  // Real buttons activate on Enter/Space by themselves, so no template may hand-roll that. The
  // one keydown listener the desk carries is Escape, which closes the report detail and puts
  // focus back on the card: a keyboard escape hatch, not an activation shim.
  const keydownListeners = appJs.match(/addEventListener\("keydown"/g) ?? [];
  assert.ok(keydownListeners.length <= 1, "only the Escape handler listens for keydown");
  assert.match(
    appJs,
    /box\.__escapeHandler = \(event\) => \{\s*if \(event\.key !== "Escape"\) return;/,
    "the keydown listener is the Escape close handler"
  );
  assert.ok(!/event\.key === "(Enter| |Space)"/.test(appJs), "no hand-rolled Enter/Space activation");
  assert.ok(!/\bonclick=|\bonchange=|\boninput=|\bonmouseover=/i.test(html), "no inline event handlers in the markup");
  assert.ok(!/\bonclick=|\bonchange=|\boninput=|\bonmouseover=/i.test(appJs), "no inline event handlers in templates");
});

test("every desk module parses (a duplicate import once killed the whole desk)", () => {
  // A duplicated STATUS_LABELS in app.js's import list is a SyntaxError, so the module never
  // loads, the login form has no listener and every UI assertion fails at once - while a
  // source-level audit happily reports the markup as fine. node --check is the cheap truth.
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "desk-parse-"));
  try {
    for (const file of ["app.js", "domain.js", "api.js", "poll.js"]) {
      const copy = path.join(tmp, `${file}.mjs`);
      fs.copyFileSync(new URL(`./${file}`, import.meta.url), copy);
      // Throws on a SyntaxError, with the file name in the message.
      execFileSync(process.execPath, ["--check", copy], { stdio: "pipe" });
    }
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test("the detail confirmation is kept, and bounded", () => {
  // "Saved as Resolved." used to be written into a node that the next 5 s poll threw away, so it
  // flickered for under a second. The panel now renders it from state and clears it on the next
  // interaction or after DETAIL_CONFIRM_MS - guard all three parts, because dropping any one of
  // them brings the flicker (or an immortal line) back.
  assert.match(appJs, /const DETAIL_CONFIRM_MS = 30_000;/, "the confirmation has a 30 s upper bound");
  assert.match(appJs, /state\.detailConfirm = \{ reportId, message, tone, until: Date\.now\(\) \+ DETAIL_CONFIRM_MS \}/, "it records when it expires");
  assert.match(appJs, /addEventListener\("pointerdown", clear, \{ capture: true, once: true \}\)/, "the next interaction clears it");
  assert.match(appJs, /const kept = state\.detailConfirm && state\.detailConfirm\.reportId === report\.id/, "renderDetail reads it back from state");
  assert.match(appJs, /\$\{kept \? ` data-tone="\$\{esc\(kept\.tone\)\}"` : " hidden"\}/, "and hides the line when there is nothing to say");
  assert.match(appJs, /keepDetailConfirmation\(reportId, `Saved as \$\{STATUS_LABELS\[status\]/, "the success path goes through the keeper");
  assert.ok(/^\s+STATUS_LABELS,$/m.test(appJs), "STATUS_LABELS is imported, not assumed in scope");
});

test("the shell declares language, landmark structure and named images", () => {
  assert.match(html, /<html lang="[a-z]{2}"/);
  assert.match(html, /<meta name="viewport"/);
  // The venue map is decorative: it duplicates the report list, which carries the actions.
  for (const svg of html.match(/<svg\b[^>]*>/gi) ?? []) {
    assert.match(svg, /aria-hidden="true"/, "the decorative map is hidden from the accessibility tree");
    assert.match(svg, /focusable="false"/, "and it is not a tab stop in Internet Explorer either");
  }
  assert.match(appJs, /The map is decorative/, "app.js keeps the reason next to the pin rendering");
  assert.match(html, /<main\b/);
  assert.match(html, /<noscript>/);
  const ids = [...html.matchAll(/\bid="([^"]+)"/g)].map((match) => match[1]);
  const duplicates = ids.filter((id, index) => ids.indexOf(id) !== index);
  assert.deepEqual([...new Set(duplicates)], [], "ids must be unique");
});

test("live regions exist for every asynchronous status", () => {
  for (const id of ["login-status", "announce-status", "poi-status", "connection-banner", "banner-text"]) {
    assert.ok(new RegExp(`id="${id}"`).test(html), `#${id} must exist`);
  }
  assert.ok((html.match(/aria-live="polite"/g) ?? []).length >= 5, "status regions announce politely");
  assert.match(html, /id="connection-banner"[^>]*role="status"/);
});

test("the desk ships no framework, bundler or CDN dependency", () => {
  assert.ok(!/<script[^>]*\bsrc="(?:https?:)?\/\//i.test(html), "no remote script tags");
  assert.ok(!/<link[^>]*\bhref="(?:https?:)?\/\//i.test(html), "no remote stylesheets");
  for (const [name, source] of Object.entries(sources)) {
    assert.ok(!/from\s+["']https?:/.test(source), `${name} must not import from a CDN`);
    assert.ok(!/\brequire\(/.test(source), `${name} stays an ES module`);
    assert.ok(!/node_modules|webpack|rollup|vite|esbuild|babel/.test(source), `${name} must not reference a build step`);
  }
  assert.match(html, /<script type="module" src="app\.js"><\/script>/);
  assert.ok(!/\bdocument\.write\b/.test(appJs));
  assert.ok(!/innerHTML\s*=\s*(?:[a-zA-Z_$][\w$]*)\s*;/.test(appJs), "dynamic markup goes through the esc() helper");
  assert.ok(/const esc = /.test(appJs) && appJs.includes("esc(report.note"), "user text is escaped before it reaches the DOM");
});

test("with the network down the shell still explains itself", () => {
  const shell = textNodes(html).join(" ").toLocaleLowerCase();
  assert.match(shell, /waiting for the first sync/);
  assert.match(shell, /no heat snapshot received yet/);
  assert.match(shell, /no venue data yet/);
  assert.match(shell, /needs javascript/);
  assert.match(html, /id="retry-button"/, "the operator can retry by hand");
});
