# Cross-Engine Compatibility Guide

Wheels runs on multiple CFML engines (Lucee 5/6/7, Adobe CF 2018/2021/2023/2025, BoxLang) and databases (SQLite, H2, MySQL, PostgreSQL, SQL Server, CockroachDB, Oracle). Each engine has runtime differences that can cause code to pass on one engine but fail on another. This guide documents the known gotchas.

**RustCFML (supported, JVM-free):** [RustCFML](https://github.com/RustCFML/RustCFML) — a young, JVM-free CFML interpreter written in Rust — is a supported engine. It has a required PR check (`.github/workflows/rustcfml-ci.yml`) and a release-matrix leg (`compat-matrix.yml`), running the full core suite against a pinned build (`tools/rustcfml/ENGINE_VERSION`, currently v0.637.0) with ~5,350 passing specs. Pass criteria is "no NEW failures versus `tools/rustcfml/baseline.json`" — one known failure (a Query-of-Queries bug, RustCFML/RustCFML#377) is baselined there, with the other tracked upstream issues listed in the baseline's `_notes`. The suite skips browser specs and JVM-dependent paths via `EngineCapabilities.hasJvmClassLoading()`. Remaining blockers are tracked upstream — chiefly an argument-scope-fidelity gap (undeclared/`argumentCollection`-forwarded named args lose their names) and no Query-of-Queries — so treat RustCFML support as young but gated, not experimental.

## Engine-Specific Gotchas

### struct.map() Collision (Lucee + Adobe)

Lucee and Adobe resolve `obj.map()` as the built-in struct member function, not the CFC method. This affects the DI container's `map()` method.

```cfm
// WRONG — triggers struct.map(callback) on Lucee/Adobe
arguments.container.map("myService").to("path").asSingleton();

// RIGHT — use the alias that avoids the collision
arguments.container.mapInstance("myService").to("path").asSingleton();
```

**Why**: When a CFC is typed as `any` or passed generically, the engine's native struct member function takes precedence over the CFC's own `map()` method.

### Application Scope Function Members (Adobe CF)

Adobe CF's `application` scope is a special Java-backed struct that doesn't reliably store closures or function references.

```cfm
// WRONG — works on Lucee, breaks on Adobe
application.registerMiddleware = function() { ... };

// RIGHT — use a plain struct context
var context = Duplicate(application);
context.registerMiddleware = function() { ... };
plugin.onPluginLoad(context);
```

**Why**: Adobe's application scope is implemented differently from a regular CFML struct. Function members get lost or throw errors during serialization.

### Application Scope Unreliable During onApplicationEnd() Teardown (Adobe CF 2023)

On Adobe CF 2023, `onApplicationEnd()` fires synchronously during `applicationStop()` teardown (triggered by a `?reload` restart or idle-timeout reclaim). Inside that teardown the live `application` scope is no longer reliable — bare `application.wo` can resolve against a stale/torn-down scope and land on a Java `String[]`, throwing `Element wo is undefined in a Java object of type class [Ljava.lang.String;` and erroring the whole site until a CF service restart.

The only dependable reference at shutdown is the passed-in `arguments.applicationScope` (already used by the `$wheelsBrowserLauncher` cleanup in the same handler). Route all `onApplicationEnd()` calls through it and guard with `StructKeyExists` so a partially reclaimed scope degrades to a no-op instead of a hard error. Lucee 6/7 and BoxLang are unaffected; this only manifests on Adobe CF during real teardown (issue #3379).

```cfm
// WRONG — bare application.wo breaks during Adobe CF applicationStop() teardown
public void function onApplicationEnd(struct ApplicationScope) {
    application.wo.$include(
        template = "../../#arguments.applicationScope.wheels.eventPath#/onapplicationend.cfm",
        argumentCollection = arguments
    );
}

// RIGHT — use the passed-in scope, the only reliable reference at shutdown
public void function onApplicationEnd(struct ApplicationScope) {
    if (
        StructKeyExists(arguments.applicationScope, "wo")
        && StructKeyExists(arguments.applicationScope, "wheels")
        && StructKeyExists(arguments.applicationScope.wheels, "eventPath")
    ) {
        arguments.applicationScope.wo.$include(
            template = "../../#arguments.applicationScope.wheels.eventPath#/onapplicationend.cfm",
            argumentCollection = arguments
        );
    }
}
```

**Existing apps**: apply this same change to `public/Application.cfc` — the CLI template (`wheels new`) and the demo app were fixed in Wheels 4.x (#3380).

The same torn-down-scope rule applies to `onSessionEnd()`. Adobe's `SessionTracker.SessionCleanUpAgent` can call it after the live application scope is already reclaimed, so bare `application.wo.$simpleLock` throws the same `Element wo is undefined...` error. Route through `arguments.applicationScope.wo` and guard with `StructKeyExists(arguments.applicationScope, "wo")` && `StructKeyExists(arguments.applicationScope, "wheels")` && `StructKeyExists(arguments.applicationScope.wheels, "eventPath")` — the same guard `onApplicationEnd()` uses, because `$runOnSessionEnd` reads `arguments.applicationScope.wheels.eventPath` (partially reclaimed scope hardening, #4813 follow-up). Existing 4.0.x apps must paste the same edit into their own `public/Application.cfc`.

### Closure `this` Captures Declaring Scope

CFML closures bind `this` to the component where they are DEFINED, not where they are ASSIGNED. This trips up test code that dynamically adds methods.

```cfm
// WRONG — this.renderText() calls renderText on the TEST spec, not the controller
_controller.myAction = function() {
    this.renderText("hello");  // ERROR: method not found
};

// RIGHT — capture the reference in a shared struct
var ctx = {ctrl: _controller};
_controller.myAction = function() {
    ctx.ctrl.renderText("hello");  // works
};
```

### Bracket-Notation Function Calls (Adobe CF 2021/2023)

`obj["key"]()` crashes the Adobe CF parser when used inside closures.

```cfm
// WRONG — crashes Adobe CF 2021/2023 inside closures
var result = obj["dynamicMethod"]();

// RIGHT — split into two statements
var fn = obj["dynamicMethod"];
var result = fn();
```

### Quoted Named Argument in a Direct Call (Adobe CF 2023)

A named argument whose *name* is a quoted string literal — `obj.method("name" = value)` — is a **compile error on Adobe CF 2023 only** (`MissingNameException: Invalid construct: Either argument or name is missing` / "each parameter must have a name"). Lucee 6/7, BoxLang, **and Adobe CF 2025** all accept it. This is the inverse footprint of the related invariants: the parenthesized-`new` receiver (invariant 16a) fails on both Adobe engines, the zero-arg `application`-scope call (16b/16b-ext) is Adobe 2025 only, and this one is the lone **Adobe 2023-only** shape — so an Adobe 2025 smoke, or Lucee-only local verification, does **not** cover it.

**Context-independent (unlike the closure-sensitive 16b-ext).** Probe-verified on adobe2023/62023, the quoted named-arg call fails identically in every call context tested — a single-expression arrow (`(x) => obj.method("n" = x)`), a block-bodied arrow, a regular `function()` closure, and a plain statement in a non-closure method body all throw the same `MissingNameException`. There is no "safe" context; only changing the call shape (below) helps.

You only reach for a quoted argument name when the name is otherwise illegal as a bare token — a `$`-prefixed or hyphenated argument. Measured boundaries that compile on adobe2023 (do **not** "fix" these):
- an *unquoted* named argument, `obj.method(name = value)`, compiles on every engine;
- a quoted key in a *struct literal*, `{"$x" = 1}`, compiles everywhere — it is a struct key, not a function-argument name;
- passing the same `$`-prefixed value via `argumentCollection` compiles everywhere.

Adobe misattributes the error to the enclosing `describe(...)` / `function` line, and because the core suite compiles via `directory="wheels.tests.specs"`, a single occurrence zeroes the **entire adobe2023 leg** (`tests="0"` on every database) while Lucee/BoxLang/Adobe 2025 stay green.

```cfm
// WRONG — MissingNameException on adobe2023 (compiles on Lucee/BoxLang/adobe2025)
var out = c.URLFor(controller = "posts", action = "index", "$argsResolved" = true);

// RIGHT — the $-prefixed name lives on a struct key, not an argument name
var args = {controller = "posts", action = "index"};
args["$argsResolved"] = true;
var out = c.URLFor(argumentCollection = args);
```

**Reference**: `vendor/wheels/tests/specs/view/linkToUrlForDifferentialSpec.cfc` ([#4192](https://github.com/wheels-dev/wheels/pull/4192)). It was pre-existing and only the adobe2023 matrix legs caught it. Bisect against a running container (~13s vs ~19min), using the Adobe 2023 port `62023`:

```bash
curl -s "http://localhost:62023/wheels/core/tests?db=sqlite&format=json&cli=true" | \
  python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('totalPass','COMPILE FAIL'), d.get('RootCause',{}).get('snippet',''))"
```

### Method Reference Extraction Loses Receiver (BoxLang)

BoxLang implements method dispatch with JavaScript-style semantics: pulling a method off an object into a local variable produces a bare function reference with no bound receiver. Calling that local then runs the function in an empty context, and any in-component call inside (helpers prefixed with `$`, `this.x()`, etc.) fails to resolve. The lookup-and-call **must** stay in a single expression for BoxLang to bind the receiver.

```cfm
// WRONG — drops the receiver on BoxLang, so $helper() throws
//          "Function [$helper] not found" when publicMethod runs
local.method = arguments.object[arguments.methodName];
local.method();

// RIGHT — single-expression bracket-call binds the receiver
arguments.object[arguments.methodName]();
```

**Why**: BoxLang treats `obj["method"]` as a property access that returns a callable, not a bound method. Only an immediate invocation `obj["method"]()` lets BoxLang's call dispatcher know which object is the receiver. Lucee and Adobe CF preserve the receiver across both forms, so this trap only fires on BoxLang.

**On `invoke()`**: The `invoke()` BIF is the Lucee/Adobe path via `Base.cfc` and preserves the receiver on those engines. Whether it preserves the receiver on BoxLang has **not** been verified — the `invokeMethod` override in `BoxLangAdapter.cfc` exists precisely because earlier BoxLang versions had `invoke()` parity gaps. Until a BoxLang run confirms the BIF binds the receiver, prefer the single-expression bracket-call on BoxLang. If a future audit confirms parity, the override can be deleted entirely.

**Reference example**: `vendor/wheels/engineAdapters/BoxLang/BoxLangAdapter.cfc::invokeMethod`. The original two-statement form silently worked until #2241 added `$blockInProduction()` calls inside every `Public.cfc` handler — at which point every internal Wheels route (`/wheels/info`, `/wheels/routes`, ...) started 500-ing on BoxLang. Regression test: `vendor/wheels/tests/specs/dispatch/InvokeMethodSpec.cfc` (issue #2646).

### Inline Closure as Constructor Named Argument (Adobe CF)

Passing a function literal directly as a named argument to a `new Component(...)` call crashes Adobe CF's bytecode generator with `java.lang.ArrayStoreException: coldfusion.compiler.ASTcffunction`. The compile error fires from `getComponentMetadata()` and crashes the **entire** TestBox bundle for the engine — not just the one spec — because Adobe CF eagerly compiles every CFC in the bundle directory before any test runs.

```cfm
// WRONG — crashes Adobe CF at compile time
var mw = new wheels.middleware.RateLimiter(
    maxRequests = 5,
    keyFunction = function(req) { return "client-1"; }
);

// RIGHT — hoist the closure into a local var first
var keyFn = function(req) { return "client-1"; };
var mw = new wheels.middleware.RateLimiter(
    maxRequests = 5,
    keyFunction = keyFn
);
```

**Why**: Adobe CF's `ExprAssembler.invokeNew` (called via `generateSetVarCode` → `assignStatement`) tries to store the function AST node into a typed array that doesn't accept `ASTcffunction` entries. The bug only manifests when the function literal appears in the argument list of `new` (not bare function calls).

**Reference examples**: `vendor/wheels/tests/specs/middleware/RateLimiterSpec.cfc` (12 sites) and the original `SessionStrategySpec.cfc` workaround. Lucee and BoxLang compile both forms identically — there is no behavior change from hoisting, only better cross-engine portability.

### Array By-Value in Struct Literals (Adobe CF)

Adobe CF copies arrays by value when they appear in struct literal syntax. Closures that append to the copy won't affect the original.

```cfm
// WRONG — myArray is copied by value into the struct
var config = {arr: myArray};
// Closures that modify config.arr don't affect myArray

// RIGHT — reference via parent struct
var parent = {arr: myArray};
var config = {owner: parent};
// config.owner.arr is a reference, not a copy
```

### `$appKey()` Returns `"$wheels"` (All Engines)

The `$appKey()` function returns `"$wheels"` when `application.$wheels` exists. Test setup must set defaults in BOTH scopes.

```cfm
// WRONG — only sets one scope
application.wheels.myNewSetting = "value";

// RIGHT — set both (CI app reloads can break the struct reference)
application.$wheels.myNewSetting = "value";
application.wheels.myNewSetting = "value";
```

### `createDynamicProxy` Requires a CFC on Lucee 7

Lucee 6 accepted a CFML struct with named function entries as the first argument to `createDynamicProxy` — Lucee wired struct keys to interface methods. Lucee 7 tightened the signature to require a Component instance. Passing a struct fails with a misleading error: `"Can't cast Complex Object Type Struct to String"` — Lucee 7 is trying the CFC-path-string overload and choking on the struct argument.

```cfm
// WRONG — works on Lucee 6, fails on Lucee 7
var handler = {
    accept: function(dialog) {
        dialog.accept();
    }
};
createDynamicProxy(handler, ["java.util.function.Consumer"]);

// RIGHT — CFC instance, works on Lucee 6 AND Lucee 7
component MyConsumer {
    public any function init(required struct state) {
        variables.state = arguments.state;
        return this;
    }
    public void function accept(required any dialog) {
        variables.state.value = dialog.message();
        dialog.accept();
    }
}

var consumer = new MyConsumer(state={value: ""});
createDynamicProxy(consumer, ["java.util.function.Consumer"]);
```

**Why**: Lucee 7 adds overload dispatch prefers the `createDynamicProxy(cfcPathString, interfaces)` signature and rejects struct arguments at the cast step. The struct-argument legacy path was removed.

**Reference example**: [`vendor/wheels/wheelstest/DialogConsumer.cfc`](../../vendor/wheels/wheelstest/DialogConsumer.cfc) shows the CFC-based pattern used by `BrowserClient` to proxy Playwright's `Consumer<Dialog>`. The probe in `$requireDialogSupport` mirrors the real call shape so engine compatibility is verified on the same code path.

### `for` Loops Inside `finally` Blocks Miscompile on Lucee 7

Lucee 7.0.1+100 throws `variable [local] doesn't exist` at runtime when a `for` loop declares or iterates `local`-/`var`-scoped variables inside a `finally` block. Both loop forms are affected — `for (init; cond; step)` and `for (item in collection)`. Isolated with minimal probes: bare assignments and function calls inside `finally` compile and run fine; loops do not. One probe shape even produced a JVM `Expecting a stackmap frame` bytecode-verifier error, pointing at a codegen bug in Lucee's `finally`-block compilation.

```cfm
// WRONG — crashes at runtime on Lucee 7
try {
    doWork();
} finally {
    for (local.key in local.savedState) {
        variables[local.key] = local.savedState[local.key];
    }
}

// RIGHT — hoist the loop into a helper; the finally body is just a call
try {
    doWork();
} finally {
    $restoreState(local.savedState);
}
```

**Why**: Lucee 7's bytecode generation for `finally` blocks mishandles the `local` scope frame for loop constructs. Adobe CF and BoxLang are unaffected.

**Reference example**: `$restoreEmailViewVariables()` in [`vendor/wheels/controller/miscellaneous.cfc`](../../vendor/wheels/controller/miscellaneous.cfc) — the `sendEmail` variables-scope restore runs from `finally` via a `public` `$`-prefixed helper (mixin invariant: helpers must be public). Found while addressing review on [#2922](https://github.com/wheels-dev/wheels/pull/2922).

### `continue` and `break` in One `try`/`catch` Inside a Loop: `continue` Exits the Loop (Lucee 6/7)

Inside a loop, a `try`/`catch` that contains **both** a `continue` and a `break` makes the `continue` leave the loop, as if it were a `break`. The `break` doesn't have to run: an `if (false) break;` in the `catch` is enough. Where the two keywords sit doesn't matter either: `continue` in the `try` and `break` in the `catch`, or both in the `catch`.

```cfm
// WRONG: on Lucee 6/7 this returns "first", not "first,second,third"
local.trace = "";
for (local.item in ["first", "second", "third"]) {
    local.trace = ListAppend(local.trace, local.item);
    try {
        if (true) {
            continue;
        }
    } catch (any e) {
        break;
    }
}

// RIGHT: no continue; let if/else carry control to the end of the iteration
for (local.item in local.items) {
    try {
        if (skip(local.item)) {
            recordSkip(local.item);
        } else {
            process(local.item);
        }
    } catch (any e) {
        if (stopOnError) break;
    }
}
```

**Measured** with the same probe spec (compat-matrix dispatch, SQLite):

| Engine (build) | `continue` + `break` in one `try`/`catch` inside a loop |
|---|---|
| Lucee 6.2.5.48 | **`continue` exits the loop** |
| Lucee 7.0.1.100 (the CI pin) | **`continue` exits the loop** |
| Lucee 7.0.0.395 (local) | **`continue` exits the loop** |
| Adobe CF 2023.0.11, 2025.0.06 | correct |
| BoxLang 1.11.0+52 | correct |

The RustCFML v0.693.0 lane reported no failures in the same run; its per-spec result wasn't checked individually.

**Measured as correct on every engine above:**
- the same `try`/`catch` with a `continue` but no `break`;
- a loop **inside** a `try` that uses both `continue` and `break` for that loop. This covers a `for`-in loop that continues and then breaks, a `while` with `break` around a nested `for` with `continue`, and one loop with both.

The failing shape reproduces with `for`-in and index loops, with or without an outer `try`/`finally`.

**Where it bit:** `TenantMigrator.migrateAll()`. A `continue` in the inner `try` (after recording a failed tenant), next to `if (arguments.stopOnError) break;` in its `catch`, recorded only the first failed tenant with `stopOnError = false`. The fix uses `if`/`else` ([#4169](https://github.com/wheels-dev/wheels/pull/4169)). A source sweep of `vendor/wheels/` when this was found turned up no other occurrence of the failing shape.

### `DirectoryCreate()` Second Argument Is Lucee-Only

Lucee accepts `DirectoryCreate(path, createPath, mode)` and recurses parent directories when `createPath=true`. Adobe CF's signature varies by version and at least some Adobe builds reject any second argument with `"The function takes 1 parameter"` (issue #2567).

```cfm
// WRONG — crashes on Adobe CF
DirectoryCreate(path, true);

// RIGHT — engine-agnostic recursive mkdir via Java NIO
if (!DirectoryExists(path)) {
    CreateObject("java", "java.io.File").init(path).mkdirs();
}
```

**Why**: `java.io.File.mkdirs()` is part of the JDK on every CFML engine and recurses parents the same way on Lucee, Adobe CF, and BoxLang. Reach for it whenever a path's parents may be missing — relying on the BIF's `createPath` extension is a portability trap.

### Binary Data Representation (BoxLang / Lucee 6 vs Lucee 7 / Adobe)

`FileReadBinary()` and multipart-upload byte content are surfaced differently across engines:

| Engine | `IsArray(bytes)` | `IsBinary(bytes)` | Shape |
|--------|-----------------|-------------------|-------|
| Lucee 7, Adobe CF | `false` | `true` | `byte[]` Java array |
| BoxLang, Lucee 6 (some configs) | `true` | `false` | CFML array of integers |

Both shapes are valid representations that the JDBC driver accepts when binding a `cf_sql_blob` / `cf_sql_varbinary` parameter. Wheels' model property setter (`$setProperty`) is aware of this: the scalar-column type guard exempts binary columns so the array shape passes through to the JDBC layer unchanged (fix: #2660).

```cfm
// Works on all engines — the model exempts blob/longblob/bytea columns from
// the array-rejection guard regardless of which shape the engine produces.
local.bytes = FileReadBinary(expandPath("/uploads/tmp/") & cffile.serverFile);
local.photo = model("Photo").new(filename="avatar.png", fileData=local.bytes);
local.photo.save();
```

**When this matters**: only for columns whose `cf_sql_*` type resolves to `validationtype == "binary"` — blob, longblob, bytea, varbinary, and clob. (Note: `clob` stores character data, not bytes — it's grouped here only because Wheels' internal `$getValidationType` maps `CF_SQL_CLOB` to `"binary"` for guard-exemption purposes.) All other scalar columns (varchar, integer, datetime, ...) still reject array/struct values; structs bound to *any* column, including binary ones, also still throw — the exemption is array-shape-only.

### `getMetadata().type` Returns FQN on BoxLang

`getMetadata(obj).type` returns the literal string `"component"` on Lucee and Adobe CF, but returns the fully-qualified class name (e.g. `wheels.tests._assets.models.BulkItem`) on BoxLang. Test assertions that hardcode the string `"component"` silently pass on Lucee/Adobe and silently fail on BoxLang.

```cfm
// WRONG — passes on Lucee/Adobe, fails on BoxLang
expect(found).toBeInstanceOf("component");

// RIGHT — asserts against the Model base class via IsInstanceOf (all engines)
expect(found).toBeWheelsModel();
```

**Why**: `IsInstanceOf(obj, "Model")` walks the inheritance chain identically on Lucee, Adobe CF, and BoxLang. `toBeWheelsModel()` is a wrapper on `wheels.wheelstest.system.Expectation` that routes through `toBeInstanceOf("Model")`.

**Reference**: `vendor/wheels/wheelstest/system/Expectation.cfc::toBeWheelsModel`, issue #2662.

### `local.X = ...` Inside `catch` Doesn't Persist (BoxLang)

Writes to the `local` scope inside a `catch` block don't survive past the block on BoxLang. The catch body apparently runs under a nested `local` that gets discarded when control leaves; on Lucee and Adobe CF the catch shares the enclosing function's `local`, so the assignment sticks.

```cfm
// WRONG — passes on Lucee/Adobe, fails on BoxLang
local.caught = false;
try {
    Throw(type = "TestException", message = "boom");
} catch (TestException e) {
    local.caught = true;   // discarded when catch exits on BoxLang
}
expect(local.caught).toBeTrue();   // reads outer local — still false

// RIGHT — struct field assignment targets a heap object (all engines)
var state = {caught = false};
try {
    Throw(type = "TestException", message = "boom");
} catch (TestException e) {
    state.caught = true;
}
expect(state.caught).toBeTrue();

// ALSO RIGHT — var-declared name without `local.` prefix
var caught = false;
try {
    Throw(type = "TestException", message = "boom");
} catch (TestException e) {
    caught = true;
}
expect(caught).toBeTrue();
```

**Why the bare-`var` form survives**: BoxLang's catch-scoped local only shadows keys written via explicit `local.X = ...`; an unscoped write to a `var`-declared name appears to resolve through the var-declaration slot and escapes the catch-scope shadow. Prefer the struct-field form anyway — it's cleaner, mirrors the prior-art `TenantResolverSpec` pattern, and doesn't rely on this behaviour being preserved across BoxLang releases.

**Why this fires only in specs**: production code rarely needs a catch to flip a boolean for a later read in the same function — typical catch blocks rethrow, log, or assign struct fields. Specs that use `try/catch` to *assert* exception propagation are the natural trap, since they need the post-catch flag.

**Reference**: issue #2744, regression test `vendor/wheels/tests/specs/model/lockingSpec.cfc :: "releases lock even when callback throws an exception"`. The same pattern works in `vendor/wheels/tests/specs/middleware/TenantResolverSpec.cfc` because it tracks state via `var result = {threw = false}; result.threw = true`.

### Private View Helpers Not Integrated

`$integrateComponents()` only copies `public` methods into controllers. Private helper functions in view CFCs are never available.

```cfm
// WRONG — private function won't be integrated
private string function myHelper() { ... }

// RIGHT — use public access with $ prefix for internal helpers
public string function $myHelper() { ... }
```

### `attributeCollection` with the `arguments` Scope (Adobe CF 2023/2025)

Adobe CF 2023 and 2025 reject the raw `arguments` scope when passed as `attributeCollection` to *any* built-in CFML tag, throwing engine-specific errors (`cfheader` reports `"Failed to add HTML header"`) and aborting the request. Lucee 6/7, BoxLang, and Adobe CF 2018/2021 all accept the `arguments` scope without complaint. Both the string-interpolated form (`attributeCollection = "#arguments#"`) and the CFScript direct-struct form (`attributeCollection = arguments`) are affected.

```cfm
// WRONG — crashes Adobe CF 2023 and 2025
cfheader(attributeCollection = "#arguments#");
cfimage(attributeCollection = arguments);

// RIGHT — copy to a plain struct first; either invocation form works once
// `local.args` is a plain struct (the engine's stricter check only objects
// to the special `arguments` scope object, not to the form of the call).
local.args = {};
for (local.key in arguments) {
    local.args[local.key] = arguments[local.key];
}
cfheader(attributeCollection = "#local.args#");
cfimage(attributeCollection = local.args);
```

**Why**: Adobe CF 2023 and 2025 impose a stricter type check on `attributeCollection` and require a plain CFML struct, not the special `arguments` scope object. The struct-copy pattern is safe and idiomatic across all engines. `$header()` is the dispatch-path blocker (runs on every request) — the others surface as soon as the corresponding helper is called.

**Reference fix**: [#2750](https://github.com/wheels-dev/wheels/pull/2750) (closes #2741) — patches all 13 affected tag wrappers in `vendor/wheels/global/tags.cfm` (included into the `wheels.Global` mixin at runtime) uniformly: `$header`, `$cache`, `$content`, `$mail`, `$directory`, `$file`, `$location`, `$htmlhead`, `$image`, `$dbinfo`, `$invoke`, `$wddx`, `$zip`. `$dbinfo()` rebuilds the local copy before each of its four `cfdbinfo` calls because the catch path mutates `arguments` between calls — a useful pattern when a helper writes through `arguments` between tag invocations.

### `cfheader` / `cfcontent` on a Committed Response (Adobe CF 2023/2025)

Adobe CF 2023/2025 throws `InvalidHeaderException: Failed to add HTML header` from `cfheader`, and a similar exception from `cfcontent`, once the servlet response has been committed (the output buffer flushed). This bites hardest inside `onError` handlers, where partial view output has typically already flushed before the handler runs — the secondary `cfheader` failure then replaces the original exception in the response. Lucee and BoxLang tolerate the same call as a no-op.

Use the canonical `$responseCommitted()` probe — `public boolean function $responseCommitted()` in `vendor/wheels/global/tags.cfm` (mixed into `wheels.Global` at runtime) — to short-circuit defensively. Wrap the actual tag call in `try/catch` and re-probe in the catch to rethrow only when the response is still uncommitted (a genuine caller bug):

```cfm
public void function $myTagWrapper() {
    local.args = {};
    for (local.key in arguments) local.args[local.key] = arguments[local.key];
    if ($responseCommitted()) return;
    try {
        cfheader(attributeCollection = "#local.args#");
    } catch (any e) {
        if (!$responseCommitted()) rethrow;
    }
}
```

`$header()` and `$content()` already adopt this shape. Future tag wrappers (`$location`, `$cache`, `$htmlhead`, `$mail`, …) should pick up `$responseCommitted()` rather than reinventing the probe.

**Reference fix**: [#2756](https://github.com/wheels-dev/wheels/pull/2756) — adds `$responseCommitted()` and applies the defensive shape to `$header()` and `$content()`.

### A Parameter Named `request` Makes the Bare `request` Token Ambiguous (Adobe CF 2025, and Adobe CF 2023 2023.0.27+331060)

`wheels.middleware.MiddlewareInterface` fixes the signature
`handle(required struct request, required any next)`, so *every* middleware
component (and many spec handlers) has a parameter named `request`. On two
Adobe builds the bare `request` token inside such a function cannot be trusted:

- **Adobe CF 2025** resolves the token inconsistently across expression
  positions. Passed as a function argument it can resolve to the built-in
  `request` scope, while a `request.x` member-access expression in the same
  function resolves to `arguments.request`. A guard written in one position
  cannot protect an access written in the other — the guard passes and the
  access throws `Element WHEELS is undefined in REQUEST`.
- **Adobe CF 2023 2023.0.27+331060** flips the pairing: a bare
  `request.x = ...` assignment writes the **built-in** `request` scope while
  `IsDefined("request.x")` and `StructKeyExists(request, ...)` resolve to
  **`arguments.request`**. A function that writes through `request.x` and
  guards/cleans through `IsDefined` sees the guard disagree with its own write.

Neither `IsDefined("request...")` nor assign-before-use is enough on its own for
a function that declares a parameter named `request`, because those forms still
name the bare token. The pattern that works on every engine is to move every
access to the **built-in** scope into helpers that do **not** have a parameter
named `request`, and keep `arguments.request` for the middleware request struct:

```cfm
public string function handle(required struct request, required any next) {
    // arguments.request is the pipeline request struct; the built-in scope is
    // only touched from the helpers below.
    local.tenant = $resolveTenant(arguments.request);
    if ($isResolved(local.tenant)) {
        $setRequestTenant(local.tenant);          // built-in request.wheels.tenant
    } else {
        $clearRequestTenant();
    }
    try {
        return arguments.next(arguments.request);
    } finally {
        $clearRequestTenant();
    }
}

// No parameter named `request` here, so `request` is unambiguously the
// built-in scope on every engine (2023 u27, 2025, Lucee, BoxLang, RustCFML).
private void function $setRequestTenant(required struct tenant) {
    if (!StructKeyExists(request, "wheels")) {
        request.wheels = {};
    }
    request.wheels.tenant = arguments.tenant;
}
private void function $clearRequestTenant() {
    if (IsDefined("request.wheels.tenant")) {
        StructDelete(request.wheels, "tenant");
    }
}
```

**In Wheels code:** `wheels.middleware.TenantResolver.handle()` uses
`$setRequestTenant()` / `$clearRequestTenant()` for the built-in scope and
`arguments.request` for the pipeline struct; its other private helpers
(`$resolveTenant`, `$resolveFromSubdomain`, `$resolveFromHeader`,
`$resolveFromCustom`, `$invokeResolver`) only pass `arguments.request` and never
touch the built-in scope. `RequestParamScopeSpec` source-guards that `handle()`
has no bare `request.wheels` / `IsDefined("request` / `StructKeyExists(request`.

**In specs:** a handler passed to `Pipeline.run()` / `TenantResolver` usually
declares `function(required struct request)` and wants to assert on
`request.wheels.tenant`. Read and clean the built-in scope through the
`WheelsTest` helpers that have no `request` parameter:
`$builtInRequestTenant()` (returns the struct or `{}`),
`$hasBuiltInRequestTenant()`, and `$clearBuiltInRequestTenant()` — never
`IsDefined("request...")` or `request.wheels.*` inside a function with that
parameter. `TenantResolverSpec`, `MultiTenantIntegrationSpec` and
`MiddlewareHardenerShouldSpec` use them, and `RequestParamScopeSpec` guards
that no `request`-parameter closure in those files contains the mixed forms.

**Why**: Lucee 6/7, BoxLang and Adobe CF 2023 *before* u27 resolve the bare
token consistently, so a green local Lucee run and green Adobe 2023 smokes do
NOT cover either Adobe failure — only the Adobe 2025 matrix legs and the
`adobe-patch-watch` run on u27 catch them. (u27 is not in pinned CI.)

**Applications are still exposed.** Fixing Wheels' `TenantResolver` does not
fix application middleware that declares a parameter named `request` and mixes
bare-token writes with `IsDefined`/`StructKeyExists` reads. App authors should:

- move built-in-scope access into a private helper with no `request` parameter
  (the pattern above), or
- read tenant state through `tenant()` / `$tenantDataSource()`, neither of which
  has a `request` parameter, or
- pin Adobe CF 2023 below u27 / wait for an Adobe fix when neither is possible.

No framework change can make every third-party `request`-parameter function
consistent.

Note the interaction with anti-pattern 11 (reserved scope names shadowing
parameters): that entry says never *name* a parameter after a reserved scope.
Middleware can't follow that rule — the interface mandates it — so middleware
must use the no-parameter-helper pattern above.

**References**: [#3338](https://github.com/wheels-dev/wheels/pull/3338) (Adobe
2025 tenant-context hardening that first exposed the token ambiguity) and
[#4763](https://github.com/wheels-dev/wheels/issues/4763) slice 3 (u27's
opposite pairing; this helper pattern). Separately, u27's `ReFind`/`ReMatch`
~64 KB cap is a different change — see PR #4771 and its u27 regex-cap section
in this file.

### First Subclass Created Inside a Mixin UDF Breaks the Super-Scope Stack (Adobe CF 2023/2025)

**Symptom.** The first request after every cold start returns HTTP 500. `wheels-errors.log`
has `Event handler exception (onApplicationStart)`, caused by `java.util.EmptyStackException`
at `NeoPageContext.popSuperScope`, from `UDFMethod.invoke` for the
`application.wo.$createObjectFromRoot(path = "wheels", fileName = "Public", method = "$init")`
line in `onapplicationstart.cfc`. The second request succeeds.

**Cause: an Adobe engine bug.** Reproduced with no Wheels code:

```cfm
// Base.cfc
component { include "mix.cfm"; promote(); }
// mix.cfm
public any function make() { return CreateObject("component", "Child"); }
public void function promote() { this.make = variables.make; }   // Global's promote scan, reduced
// Child.cfc
component extends="Base" {}
// index.cfm: the first request throws, the second passes
CreateObject("component", "Base").make();
```

A mixin (include-declared) UDF runs on object A and creates a subclass B, and B's
pseudo-constructor assigns that same UDF to B's `this`. The first time this happens in a JVM,
the UDF's prologue does not push a super scope but its epilogue pops one:

- `NullPointerException: "this.SymTab_superScopes" is null` when nothing has been pushed yet
  in the request.
- `EmptyStackException` otherwise.

The body completes normally. The following do **not** trigger it:

- copying a different UDF;
- a UDF declared in the component itself rather than included;
- creating any subclass of the same hierarchy first, outside a mixin call (this initializes
  the state).

Creating an unrelated subclass (`Foo extends Bar`) first does not help. Lucee 7 and BoxLang
are unaffected.

**Wheels mapping.** `application.wo` is a plain `wheels.Global`. `$createObjectFromRoot` is
included from `global/objects.cfm`. Global's pseudo-constructor calls
`$promoteIncludedGlobalsToThis()`, which copies every included UDF onto `this`. `wheels.Public`
is the first Global subclass the JVM creates, and it is created by `$createObjectFromRoot`
on `application.wo`. So that line always fails first.

**Why it hid.** Any earlier request absorbs the once-per-JVM failure: the compose healthcheck
`GET /` every 20s, readiness retries, or an unguarded `onError` that creates
`wheels.events.EventMethods` via `$simpleLock` → `$invoke`. The test suite runs in an
already-started JVM, and "graphqlclient installed" looked like a fix only because the
healthcheck ran first. 51edf9dce blamed an include nest in `Public.$init` and un-nested it.
The failure recurred ([#3730](https://github.com/wheels-dev/wheels/issues/3730)).

**Fix.** `onapplicationstart.$init()` creates `wheels.events.SuperScopePrimer`, an empty
`extends="wheels.Global"` component, as its first statement, before any `application.wo`
call. Keep it first, and keep the primer empty. Any new code path that creates a Global
subclass from inside a Global mixin before `onApplicationStart` runs, for example in
`onError` before the application starts, can still absorb the one-time failure there.

**Verifying.** The suite cannot reproduce it. Use a cold first request with the healthcheck
disabled (compose override `healthcheck: {disable: true}`). Wait for the engine's
`Server is up` log line, **not** an HTTP poll, then issue exactly one `GET /`. Structural
guard: `vendor/wheels/tests/specs/events/SuperScopePrimerSpec.cfc`.

### ReFind / ReMatch Return No Match Above ~64KB (Adobe CF 2023 2023.0.27+331060)

Adobe CF 2023 **2023.0.27+331060** changed the regex entry points: `ReFind`,
`ReMatch` and `ReMatchNoCase` return **no match** for inputs above roughly 64 KB
(64,000 characters matches; 100,000 returns 0). This is a different change from
u26/u14's replacement-backreference corruption and from the u27 `request`-token
ambiguity (see `.ai/wheels/testing/adobe-engine-pins.md` and issue #4763), and it
is silent: a scan simply finds nothing.

**Fixed for this (#4763 slice 2 and its r2/qa follow-up):**

- `GuidesLinkSpec` and `onerrorSpec` no longer run a regex over a document. They
  scan with plain `Find`/`FindNoCase` via `vendor/wheels/tests/_assets/LargeTextScan.cfc`
  (`Module.cfc` is 634 KB; the rendered error page ~1 MB). `LargeTextScanSpec`
  feeds >100 KB inputs to those scans and fails if either spec or the helper
  regains a regex call.
- `view/links.cfc` `autoLink` used `ReFind`/`ReMatchNoCase` over the whole text.
  `$findAutoLinkMatch` now runs the same URL/email patterns over bounded windows
  (32 KB, widened once to 60 KB when a match reaches the window end; windows
  overlap by 1,900 chars so a token at a boundary is not missed). New-anchor
  detection (`$findAnchorTags`) and trailing-punctuation trimming
  (`$autoLinkPunctuation`, which also guards `Left(str, 0)` for Lucee 7) use
  plain substring/character loops. A single token longer than ~60 KB is still
  outside the workaround (pathological; not a real URL or email). As a side
  effect the URL patterns no longer contain `\b` inside a character class
  (`[^\s\b]`), which Adobe u26 rejected as a malformed regular expression.
- `view/links.cfc` `$decodeHtmlEntities` (also reached from `view/pagination.cfc`
  `$paginationSanitizeWrapper`) decodes `&#xHH;` and `&#NNN;` entities with plain
  scanning passes instead of `reFindNoCase`/`reFind` over the whole input.
- `view/links.cfc` `$sanitizeLinkToHref` uses a plain prefix scan instead of
  `ReFindNoCase("^(javascript|data)\s*:", href)`; a long href no longer skips the
  scheme check on u27.
- `wheelstest/TestClient.cfc` `$extractCsrfToken` scans `<meta>`/`<input>` tags
  with plain `Find`/`FindNoCase` (`$findHtmlTags`) instead of `ReMatchNoCase`
  over the response HTML, so a >64KB page no longer loses the CSRF token in app
  tests.
- `model/properties.cfm` `$validateCalculatedPropertySql` runs its short,
  fixed dangerous-SQL pattern set over bounded overlapping windows (32 KB, 1,000
  char overlap) instead of the whole calculated expression.
- Two anchored SQL checks now match a 200-character prefix instead of the whole
  string: `databaseAdapters/Base.cfc` `$isAggregateFunction` and the calculated
  property aggregate check in `model/sql.cfm`. Their patterns start with `^`, so
  the prefix is equivalent.

**Audit of `ReFind`/`ReFindNoCase`/`ReMatch`/`ReMatchNoCase` sites.** Enumerate
the current set (the number depends on whether `wheelstest/`, comments and
`ReFindNoCase` are included, so it is not quoted here) with:

```bash
grep -rnE '\b(ReFind|ReFindNoCase|ReMatch|ReMatchNoCase)\s*\(' vendor/wheels --include='*.cfc' --include='*.cfm' --exclude-dir=tests
```

and classify each hit:

- *Fixed above*: the two test scans, `autoLink`, `$decodeHtmlEntities`,
  `$sanitizeLinkToHref`, `TestClient.$extractCsrfToken`,
  `$validateCalculatedPropertySql`, and the two anchored prefix checks.
- *Bounded by the protocol or input shape* (recorded, not changed):
  `global/request.cfm` request URL and `controller/redirection.cfc` URL (bounded
  by the server's request-line/header limit, ~8 KB); `public/CliBridge.cfc` CLI
  argument parsing (OS argument limits); SQL Server date parsers and
  `$unwrapDateLiteral` (their `\d{1,9}`/strict patterns bound any match to a
  short literal); `model/sql.cfm` `$matchOdbcDateLiteral` (60-character window);
  `global/strings.cfm` `$inflect` (called on words/property names; a caller
  passing a single >64 KB word would only lose the camelCase split);
  `public/helpers.cfm` doc-tag helpers (function doc comments); route patterns,
  identifiers, file paths, version strings, numeric/date validators and config
  values in `Mapper.cfc`, `mapper/matching.cfc`, `Dispatch.cfc`, `Migrator.cfc`,
  `migrator/Base.cfc`, `storage/drivers/LocalDisk.cfc`, `model/properties.cfm`,
  `model/query/QueryBuilder.cfc`, `model/sql.cfm`, `model/miscellaneous.cfm`,
  `model/nestedproperties.cfm`, `view/miscellaneous.cfc`, `view/formsobject.cfc`,
  `events/*`, `Public.cfc`, `GuidesLink.cfc`, `JobTickEndpoint.cfc`, `Seeder.cfc`,
  `public/mcp/McpServer.cfc`, `public/CliChallenge.cfc`, `global/routing.cfm`,
  `global/util.cfm` date/numeric helpers, `databaseAdapters/Base.cfc` numeric
  checks, `databaseAdapters/Oracle/OracleModel.cfc`,
  `databaseAdapters/MySQL/MySQLModel.cfc`,
  `databaseAdapters/MicrosoftSQLServer/MicrosoftSQLServerModel.cfc` value checks,
  and `testcontext` path checks.
- *Known u27 exposure — listed, not fixed*:
  - `model/validations.cfm` `$validatesFormatOf`:
    `ReFindNoCase(arguments.regEx, this[arguments.property])` runs a
    developer-supplied validation regex over a model property value. A >64 KB
    property value stops matching on u27 and raises a validation error. There is
    no generic safe chunking for an arbitrary user regex (anchors, lookarounds,
    cross-chunk matches), so this stays a known limit.
  - `view/pagination.cfc` `paginationLinks` (~305-308) and the equivalent
    `view/links.cfc` helper (~591-595): `reFindNoCase`/`reReplaceNoCase` over
    `prependToPage` / `sanitizedPrepend` (developer-configured wrapper markup,
    not user document text) inject the active class; a wrapper over ~64 KB would
    not get the class injected on u27. The `reReplaceNoCase` XSS passes in
    `view/pagination.cfc` `$paginationSanitizeWrapper` also still run over the
    wrapper input (the entity-decode step before them is fixed; `ReReplace`'s
    own behaviour above 64 KB on u27 was not measured here).
  - `model/sql.cfm` `ReFind(RESQLWhere, ...)` on the WHERE clause
    (`$replaceWhereValuesWithPlaceholders`, `$boundWhereValue`, `$whereClause`);
    a single WHERE clause over ~64 KB — for example a >32 KB string literal,
    which the mask doubles into hex — would stop matching on u27.
  - `global/util.cfm` `$cleanInlist` is an unused legacy helper with the same
    unbounded `ReFind` on a WHERE clause.

None of these "known exposure" sites is exercised by normal workloads, but they
are real: do not claim u27 is fully supported until they are addressed.

## Database-Specific Gotchas

### H2 Database (Lucee-Only Matrix Leg)

H2 is a Lucee-only database in the compat matrix (SQLite is the default for local tests and the PR CI leg). Key differences:
- Case-sensitive by default for identifiers
- Some MySQL-specific functions (e.g., `GROUP_CONCAT`) not available
- Simpler locking model than production databases

### Auto-Derived Property Casing — `$lowerCaseColumnNames()` Adapter Capability

When a model declares no `property()` mappings, Wheels infers its properties from `cfdbinfo` column metadata. The reported column casing varies by database, so the adapter layer carries a capability flag — `$lowerCaseColumnNames()` on `Base.cfc` — that controls whether the derived property name keeps the reported case or is forced to lowercase. Adapters override this when their database folds unquoted identifiers to a non-meaningful default that would otherwise leak into Wheels-side property names.

| Database | Folding behavior | `$lowerCaseColumnNames()` | Resulting property for column `isHidden` |
|----------|------------------|---------------------------|-------------------------------------------|
| SQL Server, MySQL, SQLite | Preserves declared case | `false` (Base default) | `isHidden` |
| PostgreSQL, CockroachDB | Folds unquoted identifiers to lowercase | `false` (Base default) | `ishidden` (database-reported) |
| Oracle | Folds unquoted identifiers to UPPERCASE | `true` (override) | `ishidden` (lowercased from `ISHIDDEN`) |
| H2 | Folds unquoted identifiers to UPPERCASE | `true` (override) | `ishidden` (lowercased from `ISHIDDEN`) |

```cfm
// vendor/wheels/databaseAdapters/Base.cfc
public boolean function $lowerCaseColumnNames() {
    return false;   // preserve reported case by default
}

// vendor/wheels/databaseAdapters/Oracle/OracleModel.cfc — override
public boolean function $lowerCaseColumnNames() {
    return true;    // ISHIDDEN → ishidden (Oracle folds to UPPERCASE)
}

// vendor/wheels/databaseAdapters/H2/H2Model.cfc — override
public boolean function $lowerCaseColumnNames() {
    return true;    // ISHIDDEN → ishidden (H2 folds to UPPERCASE)
}
```

**When adding a new database adapter**: check whether the database's unquoted-identifier folding rule produces case the Wheels developer actually declared. If it folds to UPPERCASE (Oracle/H2 family), override `$lowerCaseColumnNames()` to return `true`. If it preserves case (SQL Server/MySQL/SQLite) or folds to lowercase (PostgreSQL/CockroachDB), keep the Base default — the reported name is already the right property name.

**Explicit `property(name=..., column=...)` declarations bypass this entirely** — they always win, regardless of the adapter flag. The capability only affects the auto-derived path.

**Reference**: `vendor/wheels/Model.cfc` (auto-derivation site), `vendor/wheels/databaseAdapters/Base.cfc::$lowerCaseColumnNames`, regression spec `vendor/wheels/tests/specs/model/propertyCasePreservationSpec.cfc`, [#2852](https://github.com/wheels-dev/wheels/pull/2852).

### Migration Date Functions

Use `CURRENT_TIMESTAMP` for cross-database dates in migrations — it works on MySQL, PostgreSQL, SQL Server, H2, AND SQLite:

```cfm
// WRONG — NOW() fails on SQLite (the `wheels new` default DB) and SQL Server
execute("INSERT INTO users (name, createdAt) VALUES ('Admin', NOW())");

// RIGHT — CURRENT_TIMESTAMP is portable across every supported database
execute("INSERT INTO users (name, createdAt, updatedAt) VALUES ('Admin', CURRENT_TIMESTAMP, CURRENT_TIMESTAMP)");
```

This matches root `CLAUDE.md` anti-pattern #5 — keep the two in agreement.

### Parameter Binding in Migrations

Direct SQL with `execute()` is more reliable than parameter binding for seed data:

```cfm
// WRONG — parameter binding unreliable in migrations
execute(sql="INSERT INTO roles (name) VALUES (?)", parameters=[{value="admin"}]);

// RIGHT — direct SQL with a portable timestamp
execute("INSERT INTO roles (name, createdAt, updatedAt) VALUES ('admin', CURRENT_TIMESTAMP, CURRENT_TIMESTAMP)");
```

### PostgreSQL / CockroachDB — Migration DDL Differences

`PostgreSQLMigrator.addColumnOptions` (shared by `CockroachDBMigrator`) diverges from `Abstract.addColumnOptions` in two intentional ways:

- **Empty string defaults**: Abstract-based adapters (MySQL, SQLite, H2, Oracle, MSSQL) omit the `DEFAULT` clause entirely when `default=""` on string/text/char columns. The PostgreSQL family emits `DEFAULT ''` explicitly.
- **Boolean literals**: Abstract-based adapters serialize `true` as `1` / `false` as `0`. The PostgreSQL family emits `DEFAULT true` / `DEFAULT false`.

When writing migrator spec assertions that check generated DDL, branch on `adapter.adapterName()`:

```cfm
var name = adapter.adapterName();
var isPostgresFamily = (name == "PostgreSQL" || name == "CockroachDB");
if (isPostgresFamily) {
    expect(sql).toInclude("DEFAULT true");
} else {
    // Abstract-based adapters (MySQL, SQLite, H2, Oracle, MSSQL)
    expect(sql).toInclude("DEFAULT 1");
}
```

See `vendor/wheels/tests/specs/migrator/addColumnOptionsSpec.cfc` and `migrationSpec.cfc` for working examples of this branching idiom.

### MySQL — TEXT and FLOAT DEFAULT suppression

`MySQLMigrator.optionsIncludeDefault` returns `false` for `text`, `mediumtext`, `longtext`, and `float` columns. The inherited `Abstract.addColumnOptions` short-circuits the entire `DEFAULT` clause when `optionsIncludeDefault` returns false — meaning a non-empty `default="long body"` on a `text` column is silently dropped in the emitted DDL on MySQL. Rationale: pre-8.0.13 MySQL rejects `DEFAULT` on `TEXT`/`BLOB` columns outright.

When writing migrator spec assertions that involve TEXT-family columns with non-empty defaults, add an `isMySQLFamily` carve-out alongside the `isPostgresFamily` one:

```cfm
var name = adapter.adapterName();
var isPostgresFamily = (name == "PostgreSQL" || name == "CockroachDB");
var isMySQLFamily = (name == "MySQL");

if (isMySQLFamily) {
    // DEFAULT clause is suppressed entirely for text/float on MySQL
    expect(sql).notToInclude("DEFAULT");
} else {
    expect(sql).toInclude("DEFAULT");
    expect(sql).toInclude("'long body'");
}
```

### CockroachDB (Full Matrix Leg)

CockroachDB is a full (non-soft-fail) leg of the compat matrix — each engine × cockroachdb combination runs as its own parallel job in `.github/workflows/compat-matrix.yml`. No database is soft-fail any more: Oracle became a hard leg in #3738 (`SOFT_FAIL_DBS` in the same workflow is empty). Oracle readiness uses `tools/ci/oracle-ready.sh` (a checked SQL probe), and every leg waits for the engine itself to reach its datasource via `tools/ci/wait-engine-db.sh` before the suite starts.

### Oracle — Bulk INSERT, RETURNING and Generated Keys

The Oracle JDBC driver implements `Statement.RETURN_GENERATED_KEYS` by appending `RETURNING ROWID INTO ?` to every INSERT it is handed, and Oracle rejects that clause after two bulk shapes:

- a multi-row `VALUES (?,?), (?,?)` table value constructor — `returning clause is not allowed with INSERT and Table Value Constructor` on Oracle 23 (#2745);
- `INSERT INTO t (cols) SELECT ... FROM dual UNION ALL ...` — `ORA-03048: SQL reserved word 'ROWID' is not syntactically valid following '... FROM dual RETURNING'` (#3653).

Lucee requests generated keys for any `cfquery` that carries a `result` attribute. Probed on Lucee 7 + ojdbc11, the same `INSERT ... SELECT` succeeds once `result` is dropped, and a leading `/* comment */` does not help because the driver skips comments when it classifies the statement.

How the framework handles it:

- `OracleModel::$bulkInsertSQL` emits `INSERT INTO t (cols) SELECT ... FROM dual UNION ALL SELECT ... FROM dual`: one driving row per record, so identity defaults are evaluated per row. The older `INSERT ALL ... SELECT 1 FROM dual` form had a single driving row and handed every record the same generated key (#3302), so don't reintroduce it.
- `insertAll()` and `upsertAll()` run their statements with `$performQuery(..., $captureResult = false)`, which omits the `result` attribute, so no RETURNING clause is appended. Anything else that runs a multi-row INSERT through `$performQuery` and does not read the result or a key should opt out the same way.
- Don't dodge the rewrite with a PL/SQL block (`BEGIN INSERT ...; END;`). It works, but it halves the bind capacity: 1,000 rows × 40 columns fails with `ORA-16951` where the plain statement passes. It was also several times slower in the same probe.

### SQL Server — Explicit Identity Values and Multi-Statement Batches

`create()` with an explicit primary key needs `SET IDENTITY_INSERT <table> ON` when that key is an IDENTITY column (#3647). `MicrosoftSQLServerModel::$identityInsertSQL` sends the ON, the INSERT and the OFF as one batch, guarded by a `sys.identity_columns` lookup. Two engine facts shaped it, both probed on Lucee 7 + SQL Server:

- **Lucee drops an error raised after a batch's first result.** Wrapping the INSERT in `BEGIN TRY ... END TRY BEGIN CATCH ... THROW; END CATCH` made a duplicate-key insert report success: the failed statement's result came back first, and Lucee never surfaced the re-raised error that followed it. Don't use CATCH + THROW (or `RAISERROR` after other output) to report failures from a multi-statement batch.
- **A `SET` in a statement with inlined values outlives the batch** and stays on the pooled connection. With `parameterize = false`, a leftover `IDENTITY_INSERT ON` made the connection's next plain insert fail ("Explicit value must be specified for identity column"). So the OFF must run even when the INSERT fails. A constraint violation only ends its own statement, so a trailing OFF in the same batch still runs.

### Oracle — DDL Auto-Commit and Transaction Wrapper

Oracle implicitly commits DDL statements (RENAME, CREATE, ALTER, DROP, …) and closes the JDBC statement as part of that commit. If the DDL is wrapped in `transaction action="begin" { ... commit }`, the subsequent `transaction action="commit"` runs against a closed statement and raises `ORA: Closed statement`. PostgreSQL and SQLite (via SAVEPOINT) honor the wrapper and will roll back DDL on error. MySQL DDL also causes an implicit commit (the wrapper is a no-op there), but MySQL's multi-rename form — `RENAME TABLE a TO a', b TO b'` — is itself a single atomic statement, so no partial-rename scenario arises. Oracle cannot use the wrapper at all.

If you write code that runs DDL inside a transaction block, branch on the adapter and run the DDL bare on Oracle. The canonical implementation is `vendor/wheels/Migrator.cfc::renameSystemTables`:

```cfm
if (FindNoCase("Oracle", dbType)) {
    for (var sql in rv.sql) {
        $query(datasource = dsn, sql = sql);
    }
} else {
    transaction action="begin" {
        try {
            for (var sql in rv.sql) {
                $query(datasource = dsn, sql = sql);
            }
            transaction action="commit";
        } catch (any e) {
            transaction action="rollback";
            rethrow;
        }
    }
}
```

There is no rollback to forfeit on Oracle — the implicit commit makes each DDL atomic on its own.

## Testing Across Engines

### Local Test Procedure

The canonical local matrix runner is `tools/test-matrix.sh` (mirrors compat-matrix.yml exactly):

```bash
tools/test-matrix.sh                      # Lucee 7 + SQLite (fastest)
tools/test-matrix.sh lucee7 mysql
tools/test-matrix.sh --all               # full matrix
```

Always test on at least TWO engines before pushing — Lucee and Adobe catch different bugs. The low-level equivalent (useful when iterating on one container) is:

```bash
cd /path/to/wheels/repo    # repo root with compose.yml

docker compose up -d lucee6 adobe2025

# Wait ~60s, then test both with SQLite (works on ALL engines — H2 is Lucee-only)
curl -s "http://localhost:60006/wheels/core/tests?db=sqlite&format=json" > /tmp/lucee6.json
curl -s "http://localhost:62025/wheels/core/tests?db=sqlite&format=json" > /tmp/adobe2025.json
```

### Engine Ports

| Engine | Port |
|--------|------|
| lucee5 | 60005 |
| lucee6 | 60006 |
| lucee7 | 60007 |
| adobe2018 | 62018 |
| adobe2021 | 62021 |
| adobe2023 | 62023 |
| adobe2025 | 62025 |
| boxlang | 60001 |

### Why Both Engines Matter

- "It passed on Lucee" is not sufficient — Adobe CF has different struct member functions, application scope handling, and closure behavior
- "It's just a docs change" can still break test discovery if file naming affects CFC compilation
- CI runs take 20+ minutes across all matrix combinations; catching failures locally saves everyone time
