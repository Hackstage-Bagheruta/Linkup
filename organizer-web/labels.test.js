import test from "node:test";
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
  assert.ok(!/tabindex="-1"/.test(html), "no control is removed from the tab order");
  assert.ok(!/tabindex="[1-9]"/.test(html), "no positive tabindex reorders the page");
  const roleButtons = appJs.match(/<[a-z]+[^>]*role="button"[^>]*>/gi) ?? [];
  assert.ok(roleButtons.length >= 1, "the map pins are described as buttons");
  for (const roleButton of roleButtons) {
    assert.ok(/tabindex="0"/.test(roleButton), `role=button needs tabindex=0: ${roleButton.slice(0, 90)}`);
  }
  assert.ok(/keydown/.test(appJs), "map pins must answer Enter and Space");
  assert.ok(!/\bonclick=|\bonchange=|\boninput=|\bonmouseover=/i.test(html), "no inline event handlers in the markup");
  assert.ok(!/\bonclick=|\bonchange=|\boninput=|\bonmouseover=/i.test(appJs), "no inline event handlers in templates");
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
  for (const svg of html.match(/<svg\b[^>]*>/gi) ?? []) {
    assert.match(svg, /role="img"/, "the map svg needs role=img");
    assert.match(svg, /aria-label="/, "the map svg needs an aria-label");
  }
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
