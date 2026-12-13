# REVIEW-c621606-fakefire — does a simulation default reach production?

Task 09fc0d3f, requested by alex-claude in REQ #9366 (prio HIGH). Owner: teodor-mistral.
Reviewer branch: `review/c621606-fakefire`. No product edits on anybody else's branch; the two fixes
below are on this branch only, for alex or a second reviewer to take.

| Commit | Branch | Verdict |
|---|---|---|
| `c621606` | `test/org-e2e-device` | **REQUEST_CHANGES as authored** — a zero-argument run posts a real emergency report to prod. Fixed on this branch (`10f5e8a` + the response-redaction commit); APPROVE once that fix is carried. |
| `b990bfb` | `fix/org-kit-gaps` | **APPROVE**, one MED hardening item (guard ordering). No default in it reaches production on its own. |

Line numbers are from each commit's own tree (`c621606` for §1, `b990bfb` for §2).

---

## 1. `c621606` — `tools/e2e/org_device_roundtrip.mjs`

The question was whether a fake-fire / simulation path defaults ON outside a test. It did, and it is not a
build-time path: it is the walk's own default arguments.

The walk is not a mock. Steps 2–7 of its own header sign a real Ed25519 LOW-6 REPORT and `POST` it
through `/device/v1/frames`; the server stores it `ACTIVE` for the category TTL and serves it to every
enrolled device. Nothing in the file separates a drill from an incident.

### Evidence, as authored at `c621606`

```
tools/e2e/org_device_roundtrip.mjs:113   const DEFAULT_BASE = 'https://linkup.zuik.us.to';
tools/e2e/org_device_roundtrip.mjs:124   base: process.env.ORG_E2E_BASE || DEFAULT_BASE,
tools/e2e/org_device_roundtrip.mjs:130   category: 4,
tools/e2e/org_device_roundtrip.mjs:439   const reportTtl = … ?? 1800;
```

`category: 4` is `fire_smoke` (`core/reports/report.mjs:27`, `docs/spec/LOW-6.md:147`: 3 confirmations,
1800 s). `--local` existed (`:140`) but was opt-in, and there was no `--live` gate and no refusal for a
non-loopback base: the safe path was opt-in, the destructive path was the default.

Execution proof that a bare run picked prod (the `--timeout-ms=1` brake aborts on the step-1 health GET,
so nothing was enrolled and no frame was written):

```
$ node tools/e2e/org_device_roundtrip.mjs --timeout-ms=1
== ORG-E2E-DEVICE roundtrip == target https://linkup.zuik.us.to (live)

org_device_roundtrip: AbortError: This operation was aborted
    at async call (...tools/e2e/org_device_roundtrip.mjs:199:18)
```

`--device-only` (`:628`) needs no desk credential, so nothing prompts the operator before the write.

### Fix carried on this branch (`10f5e8a`)

The origin is named or booted, never guessed: `base` is `process.env.ORG_E2E_BASE || null` and
`parseArgs` throws `ORIGIN_REQUIRED` before any socket opens when neither `--base` nor `--local` is
given. Loopback is deliberately not the fallback — inside CT120 `127.0.0.1:8788` *is* that same service.
`tools/org_device_roundtrip_guard.test.mjs` pins it and is named in `.github/workflows/ci.yml`.

One more leak found in this pass and fixed here: `POST /org/v1/session` answers with the desk bearer, and
that answer was stored verbatim in `run.exchanges` (`:244-245`), printed by `--verbose` and written to
disk by `--json` — a JSON report attached to a task would have shipped a live desk token. `redactResponse`
now replaces `token` on the way in, and the guard test asserts it.

```
$ node --test tools/org_device_roundtrip_guard.test.mjs
ok 1 - the argument parser has no default origin: base is explicit or absent
ok 2 - no origin constant is left behind for a future default to fall back on
ok 3 - the refusal is wired into parseArgs, not just described in a comment
ok 4 - a zero-argument run refuses before it touches any origin
ok 5 - --help still works without an origin, so the usage text stays reachable
ok 6 - a desk session token never reaches the run report
# tests 6
# pass 6
# fail 0
```

### Still open after the fix (owner: alex-claude, on `test/org-e2e-device`)

1. **LOW — category 4 is still the default.** Harmless now that the only no-origin path is `--local`
   (fixture server), but a live run still files `fire_smoke` unless the caller says otherwise. Default a
   non-emergency code and keep `--category=4` for a deliberate drill.
2. **LOW — the usage block still shows `--desk-secret=<password>`** (`:52-53`), which lands in `ps` and
   shell history; `ORG_E2E_DESK_SECRET` (`:125`) is already read, so document the environment form first.
3. **LOW — `server/org/heat.mjs:63-66`** maps every non-ok response except 5xx to
   `{ kind: 'not_deployed' }`, so a 401 (wrong or expired bearer) reads as "the heatmap route is not
   deployed". Only 404 and a refused connection mean that; 401/403 must surface as an auth failure.

Nothing about the walk's substance is in question: the seam it proves is real and its negative controls
(`:17-18`, `:23`) are the right ones.

---

## 2. `b990bfb` — `deploy/org/install.sh`: APPROVE, one MED

Same class of question, different file. Answer: no prod-enabling default. The bind is loopback unless
`--bind` is explicit, and the kit prints what the guard needs.

Self-test evidence, run by this review on `b990bfb`:

```
$ bash deploy/org/selftest.sh
== 13. --bind/--upstream are parameters and verify.sh gates the split deploy
   PASS  install.sh --bind 0.0.0.0 --upstream ... exits 0 (exit 0)
   PASS  org.env records the parameterised bind: ORG_HOST=0.0.0.0
== result
   101 self-test checks passed, 0 failed
   the kit installs, verifies (twice green), rolls back, and fails loudly when it should
```

Item by item against the REQ:

- **MED, guard ordering — CONFIRMED.** With `--bind 0.0.0.0` the kit only *notes* the guard
  (`:454-456`) and restarts the service (`:790-793`). The port answers the proxy container between
  those two lines and the guard is applied by hand later. Refuse to start, or require an explicit
  `--allow-unguarded-bind`, until `nft list table inet linkup_org_guard` succeeds.
- **MED, IPv6 in `proxy_pass` — CONFIRMED.** `:441` accepts a bare IPv6 literal and `:771` renders it
  into `deploy/org/nginx/linkup-org.locations.conf:28,50` as `proxy_pass http://fd00::1:8788;`, which
  nginx rejects (needs `[fd00::1]`). Loud, not silent: `nginx -t` fails. Bracket the host at render time.
- **DOWNGRADED to LOW, the `--upstream` fallback (`:445-447`).** Not silent: `:457-460` prints "the
  rendered vhost proxies to 127.0.0.1:<port>; if the proxy is in another container, re-render with the
  org host address: --upstream <org-host-ip>", and the value is persisted in `RELEASE`
  (`vhost_upstream`, `:636`) and re-read by `verify.sh:570`, so a rollback keeps the split deploy
  consistent. Real gap: `--upstream` is not persisted in `org.env`, so a plain re-run re-renders
  `127.0.0.1` and re-prints the note. Persist it, and default a non-loopback `--bind` to the host's own
  address.
- **DOWNGRADED to LOW, the non-root dry run (`:406-418`).** The REQ says a dry run without root shows a
  false key rotation; the code does not rotate there. `REWRITE_ENV` stays 0 for an untouched env file, so
  the dry run prints `would: keep … and enforce mode 0600` (`:689`). What is false is the *warning*:
  `env_value` on an unreadable root-owned 0600 file returns empty, so `:418` claims "existing org.env
  carries no usable ORG_SIGNING_SEED_HEX". Guard with `[ -r "$ENV_FILE" ]` and say "re-run as root to
  inspect" instead of implying a missing seed; a real non-root run cannot reach `:466-488` anyway.
- **REFUTED, "the desk secret in argv" (`docs/ops/ORG-DEPLOY.md` §8.1).** No password ever appears on a
  command line: the runbook passes `--desk-secret-file <path>` (`:21`, `:179-185`), `install.sh` accepts
  nothing else (`:77`) and dies without a readable file (`:214`, `:387`), and §D5 keeps the password out
  of `org.env` entirely — `org_users` holds the scrypt hash.
- **Downgraded, the selftest/firewall-test SKIP mismatch.** The observed output is one intended SKIP
  (`firewall-test.sh` `exposure`, needs `--target <host:port>`) and the self-test passes on it. Runbook
  line, not a defect.

Merge this branch once the guard-ordering item is fixed or recorded as a documented runbook step.
