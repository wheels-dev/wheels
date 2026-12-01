# #4694 Part 1 — error-email throttling implementation brief

**Status:** APPROVED for implementation (maintainer decision, 2026-12-01). Part 2 shipped in #4702 (`fdbae20e1`); this is the remaining Part 1 feature. The three settings and their defaults in §1 were approved as specified — including `errorEmailGlobalRateLimit`, which is not redundant: a per-fingerprint cap alone cannot stop a bot that requests unique paths, and each unique error is its own fingerprint.

This brief was recovered from a `/tmp` path after a host restart and committed here so the design is versioned rather than living in a scratch file. Written against develop `2c2a1354a`; the analysis is still structurally accurate, but re-read the cited files before implementing — line numbers drift.

## 1. Exact settings

Add three settings under the existing error settings in `vendor/wheels/events/init/debugging.cfm` (after `sendEmailOnError` / `includeErrorInEmailSubject`):

```cfm
// Error-email throttling. 0 = unlimited/current behaviour.
application.$wheels.errorEmailRateLimit = 0;          // per fingerprint, per window
application.$wheels.errorEmailRateWindowMinutes = 15; // fixed window; only used when a cap is > 0
application.$wheels.errorEmailGlobalRateLimit = 0;    // all error emails, per window
```

| setting | type | default | allowed values | meaning |
|---|---|---:|---|---|
| `errorEmailRateLimit` | whole number | `0` | `0`–`1000` | maximum emails for one fingerprint per window; `0` = unlimited |
| `errorEmailRateWindowMinutes` | whole number | `15` | `1`–`1440` | fixed window length; invalid/missing falls back to `15` |
| `errorEmailGlobalRateLimit` | whole number | `0` | `0`–`10000` | maximum error emails across all fingerprints per window; `0` = unlimited |

Defaults preserve today's behavior exactly: with both caps `0`, the throttle is bypassed and every configured error email is sent. Production still forces `sendEmailOnError = true` (`vendor/wheels/events/init/debugging.cfm:23-25`), so these defaults are the opt-in point. A production app can opt in with, for example:

```cfm
set(errorEmailRateLimit = 3);
set(errorEmailGlobalRateLimit = 30);
set(errorEmailRateWindowMinutes = 15);
```

**Validation:** there is no central type validator for `set()` (`vendor/wheels/global/settings.cfm:145-173` accepts any key/value), so follow the existing numeric-setting precedent in `JobTickEndpoint.$wholeSetting()` (`vendor/wheels/JobTickEndpoint.cfc:123-138`): accept plain digits only, no `Int()` truncation or scientific notation, and fall back to the default on missing/fractional/out-of-range values. Because this runs inside `onError`, never throw: log one warning to `wheels.log` and use the fallback. Use a small local helper (e.g. `$errorEmailWholeSettingAllowZero(name, fallback, maximum)`) so `0` is valid while `-1`, `1.5`, `"1e3"`, `"+5"`, arrays and structs all fall back.

Add the settings to the settings inventory surfaces for consistency:

- `vendor/wheels/public/views/info.cfm:58-68` (Error Handling list);
- `cli/src/commands/wheels/get/settings.cfc:171-205` (defaults inventory);
- the generated app's `config/settings.cfm`/`config/production/settings.cfm` comments, with a commented example (not an active setting);
- consumer docs (see §6).

There is no existing throttle hook: `onErrorCallbacks` runs **after** the email (`vendor/wheels/events/EventMethods.cfc:8-9`), and `excludeFromErrorEmail` is only a scope-redaction list (`vendor/wheels/events/onerror/cfmlerror.cfm:172-174`). These settings are therefore a new send-path feature, not a switch over an existing mechanism.

**Suppression summary:** when an allowed email follows suppressed occurrences, prepend one paragraph to the existing `cfmlerror.cfm` body:

```html
<p><strong>Wheels:</strong> 12 occurrence(s) of this error and 43 error email(s)
were suppressed in the last 15 minute(s).</p>
```

Use only the numeric counts and the configured window; no exception text is added to the summary. If only one cap fired, state the relevant count. Do not send a separate summary email.

## 2. Fingerprint definition

Build the fingerprint from the **root cause**, not the outer engine wrapper:

- `type`: `exception.rootCause.type` when available, else `exception.type`, else `"Application"`.
- `message`: `exception.rootCause.message` when available, else `exception.message`, else `""`.
- `frame`: the first **application** frame in `rootCause.tagContext` (fallback `exception.tagContext`):
  - accept an array of structs;
  - use `template` (fallback `file`) and `line`;
  - skip frames whose normalized path contains `/vendor/wheels/` or `\vendor\wheels\`;
  - if no app frame exists, use the first frame; if no frame at all, use `"no-frame"`;
  - normalize the file to `GetFileFromPath(template)` (or the normalized relative path if one is already available) so deployments/absolute roots do not split the fingerprint; include the line number.

Canonical string:

```cfm
LCase(Trim(type)) & "|" & LCase(Trim(Left(message, 1000))) & "|"
  & LCase(Trim(frameFile)) & ":" & line
```

Hash it once with `Hash(canonical, "SHA-256")` (64-char hex key). Do not store the raw type/message/frame in application state; only the hash and counters. Do not normalize request-specific IDs or paths out of the message in the MVP: that can merge unrelated failures. Unique bot paths therefore produce unique fingerprints; the **global cap** is what stops that flood.

**Engine differences:** Adobe `tagContext` is an array of exception-frame structs; Lucee/BoxLang expose similar `template`/`line` structs but field presence varies; RustCFML may omit `tagContext` or expose a different shape. The code must use `IsArray`/`IsStruct`/`StructKeyExists` and fall back to `"no-frame"` rather than assuming Adobe's shape. Empty/missing `tagContext` is a valid fingerprint bucket for the same type+message; it must not throw or silently disable throttling.

## 3. State and concurrency

Use one application-scope struct, only after the existing recipient check has passed:

```cfm
application.wheels.errorEmailThrottle = {
  global = {windowStart = now, count = 0, suppressed = 0},
  fingerprints = {} // hash -> {windowStart, count, suppressed}
};
```

- **Lock:** mutate under a named exclusive lock, e.g. `wheels.errorEmailThrottle.#application.applicationName#`, timeout 5s. This follows the `$simpleLock`/named-lock precedent in `vendor/wheels/global/locking.cfm:40-98`, but the state is a struct mutation, so a direct `lock` (or `$simpleLock` around one `$errorEmailThrottleReserve` method) is appropriate. Do not use the `reloadLock`: nesting inside the existing onError read lock is unnecessary and the names must differ.
- **Fail open on lock failure:** if the lock cannot be acquired, send the email and log one warning; do not turn a throttling failure into a lost error. If that is unacceptable for a flood, the alternative is fail-closed with a warning, but the default should preserve delivery.
- **Fixed window:** on each decision, roll `windowStart` forward when `DateDiff("n", windowStart, Now()) >= window`. Reset `count`; keep `suppressed` until the next allowed email so it can be summarized.
- **State bound:** hard-cap the fingerprints map at **512** entries. Prune entries with no suppressed count and an expired window; if still over the cap, evict the oldest `windowStart`. Hashes are fixed 64 chars; values are small numeric/date structs. Never grow state with every bot path indefinitely.
- **Multi-server caveat:** this state is per application instance/per node. A `3 × 15m` cap on four nodes can send up to 12 emails; the global cap is approximate too. Exact cross-node caps require a shared store (database/cache/Redis) or provider-side rate limiting; that is explicitly out of MVP. State resets on app reload and is not persistent.
- **Per-tenant:** not in MVP. `$runOnErrorSendEmail` reads `application.wheels` directly, not `$get`/tenant config, so an app with tenant overrides gets one global counter. If a future requirement needs per-tenant counters, add the tenant key to the map key then; do not invent a tenant identity now.

## 4. Code path change

Keep `$runOnErrorSendEmail` (`vendor/wheels/events/EventMethods.cfc:34-80`) small:

1. Resolve `to`/`from` exactly as today; if `to` is empty, call `$warnNoErrorEmailRecipient()` and return (no state, no email). This preserves the current no-recipient behavior.
2. After recipient validation and before building/sending, call one helper:

```cfm
local.throttle = $errorEmailThrottleReserve(arguments.exception);
if (!local.throttle.allowed) {
    return;
}
```

3. Build the existing `args` and `tagContent`; if `local.throttle.summary` is non-empty, prepend it to `tagContent`.
4. Call `$mail` inside the existing catch.

`$errorEmailThrottleReserve(exception)` returns `{allowed, summary}`:

- Computes the fingerprint and the two effective caps/window (validated/fallback).
- With both caps `0`, returns `{allowed=true, summary=""}` without touching state (true current behavior).
- Under the lock, for the fingerprint entry and global entry:
  - roll expired windows; retain `suppressed`;
  - `allowed = (perCap == 0 || fingerprint.count < perCap) && (globalCap == 0 || global.count < globalCap)`;
  - if allowed: increment both counts; `summary` is built from the retained `suppressed` counts; reset `suppressed` to 0;
  - if not allowed: increment `fingerprint.suppressed` and `global.suppressed` once; return `{allowed=false}`.
- The per-fingerprint decision only touches that hash; a different fingerprint can still pass while another is suppressed. The global cap intentionally can suppress everything, but that is the separate, opt-in safety valve.

Reserve the count **before `$mail`** (this implementation reserves before body construction). If `$mail` throws, the count remains consumed; that is deliberate: a failing SMTP server must not be retried on every request. Do not store the exception, message, or request in state.

## 5. Tests

Add `vendor/wheels/tests/specs/events/ErrorEmailThrottleSpec.cfc`, using the existing `OnErrorEventDouble` (`vendor/wheels/tests/_assets/events/OnErrorEventDouble.cfc`; it records `$mail` calls and args) and the setup/restore pattern in `ErrorEmailRecipientSpec.cfc:16-37`.

No real mail server is needed: `OnErrorEventDouble.$mail()` captures `mailArgs`, so assertions are on `mailCalls`, `mailArgs[n].to`, and `mailArgs[n].tagContent`.

Cases:

1. **Defaults:** caps `0`; every call sends (preserves today).
2. **Per-fingerprint cap:** cap 2, same exception/tagContext; calls 1–2 send, 3–4 suppressed; a different root message or different app frame still sends.
3. **Global cap:** cap 2, three distinct fingerprints; third suppressed; a fourth after the window sends and includes the global suppressed count.
4. **Window reset:** set the state's `windowStart` back beyond the window (no sleeping), then the next call sends and the summary appears; reset counts after.
5. **Summary:** assert body contains the expected per-fingerprint/global counts and the configured minutes; assert it is absent on a normal first email.
6. **Fingerprint isolation:** same message from two app frames is two keys; same type/message with no tagContext is one stable `"no-frame"` key; Adobe-like `{template,line}` and Lucee-like `{template,line}` arrays both work; no `tagContext` does not throw.
7. **No recipient:** no mail, no throttle state created, warning once (existing behavior).
8. **Invalid settings:** negative/fractional/scientific values fall back to defaults; caps `0` bypass state.
9. **Lock/exception safety:** a failing `$mail` does not throw out of `$runOnErrorSendEmail`; state remains consistent.
10. **Engine-safe:** avoid engine-specific functions; run the spec on Lucee and Adobe in the matrix if an Adobe runner is available.

One cheap end-to-end check: call `$runOnError()` with `sendEmailOnError=true` and a stub `$mail`; assert the error page still renders and the throttle only affects email, not the HTML path. A real SMTP test is not required.

## 6. Docs and changelog

- **Consumer docs:** add this subsection to `docs/consumer-ai/.ai/views.md` (Development Error Page section, after `:43-54`), and mirror it in `cli/lucli/templates/app/.ai/views.md`:

```md
### Error-email throttling

Production turns `sendEmailOnError` on; configure `errorEmailAddress` (or `errorEmailToAddress`) or no email is sent. To keep a bot scan or a repeating error
from flooding the inbox, set:

- `errorEmailRateLimit` — most emails for one error fingerprint per window
  (default `0`, unlimited);
- `errorEmailGlobalRateLimit` — most error emails across all fingerprints per
  window (default `0`, unlimited);
- `errorEmailRateWindowMinutes` — the fixed window in minutes (default `15`).

A fingerprint is the root cause type + message + first application stack frame.
When a window expires, the next allowed email includes a short count of the
occurrences suppressed since the last one. These counters live in the
application scope per server; on a multi-server deployment the caps are per
node, not global across the fleet.
```
- **Generated-app copy:** mirror the same subsection in `cli/lucli/templates/app/.ai/views.md` so `wheels new` apps get it. If the project has a settings reference elsewhere, update it with the same names/defaults.
- **Config comments:** add a commented example to `cli/lucli/templates/app/config/settings.cfm` near `:29-31` and `config/production/settings.cfm` near `:6-8`; do not enable it by default.
- **Changelog:** new feature → `changelog.d/4694-error-email-throttling.added.md`, one bullet:

```markdown
- Error emails can be throttled per error fingerprint and globally with `errorEmailRateLimit`, `errorEmailRateWindowMinutes`, and `errorEmailGlobalRateLimit`; all defaults remain unlimited (#4694)
```

Do not edit `CHANGELOG.md` directly.
- **Tier check:** `docs/consumer-ai/` must remain consumer-facing; no maintainer-only runbooks/numbers go there. Run:

```bash
./tools/build/scripts/ship-consumer-docs.sh check
```

It must print `consumer-docs check OK`.

## 7. Effort, risk, MVP

**Effort:** MVP implementation plus tests/docs is **3–5 engineer-days**, including cross-engine/Adobe checks and docs; review/rework makes it roughly one week. A distributed store, per-tenant granularity, digesting/queueing, persistence, or a UI is additional and not in MVP.

**Risks:**

- Per-node state is approximate on multi-server deployments; say so in docs and do not imply exact global caps.
- Fingerprints are intentionally not semantic: dynamic messages split; unique bot paths rely on the global cap.
- Lock contention or a state failure must never break error handling; fail-open vs fail-closed is a deliberate choice.
- The summary is additive HTML inside an email that already includes request/session data; keep it numbers-only.
- A new public setting surface and docs create an ongoing support/validation obligation; invalid values must be quiet and safe.

**MVP slice:** the three settings + `$errorEmailThrottleReserve` + application-scope state/lock + bounded fingerprints + suppression summary + unit specs + consumer docs/changelog. Leave out: distributed/shared counters, per-tenant counters, persistent throttle state, email digests/queues/backoff, a settings CLI/UI, and any change to `excludeFromErrorEmail` (it remains scope redaction only).

## 8. One-line decision

**Approve these names/types/defaults and the per-node application-scope semantics — `errorEmailRateLimit=0`, `errorEmailRateWindowMinutes=15`, `errorEmailGlobalRateLimit=0`, ranges `0–1000` / `1–1440` / `0–10000` — or specify alternatives; no implementation is proposed until that decision.**
