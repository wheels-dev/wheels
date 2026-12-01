component extends="wheels.Global" implements="wheels.interfaces.events.EventHandlerInterface" {
	public string function $runOnError(required exception, required eventName) {
		if (StructKeyExists(application, "wheels") && StructKeyExists(application.wheels, "initialized")) {
			$restoreTestRunnerApplicationScope();
			if (application.wheels.sendEmailOnError) {
				$runOnErrorSendEmail(arguments.exception);
			}
			// Fire registered onError callbacks (packages like Sentry hook in here).
			$fireOnErrorCallbacks(arguments.exception);
			// Development only, and only while showErrorInformation is on: an error
			// asked for as JSON or Markdown gets the structured error-page payload
			// (agent-readable). Testing and production are unchanged.
			local.agentFormat = $agentErrorFormat();
			if (Len(local.agentFormat)) {
				local.rv = $runOnErrorRenderAgentError(arguments.exception, local.agentFormat);
			} else if ($get("showErrorInformation")) {
				// Detect request format for format-specific error handling
				local.format = $getRequestFormat();
				local.wheelsError = $runOnErrorResolveWheelsError(arguments.exception);
				if (!StructIsEmpty(local.wheelsError)) {
					local.rv = $runOnErrorRenderWheelsError(local.wheelsError, local.format);
				} else {
					local.rv = $runOnErrorRenderException(arguments.exception, local.format);
				}
			} else {
				local.rv = $runOnErrorRenderTemplate(arguments.exception, arguments.eventName);
			}
		} else {
			Throw(object = arguments.exception);
		}
		return local.rv;
	}

	public void function $runOnErrorSendEmail(required exception) {
		local.args = {};
		$args(name = "sendEmail", args = local.args);
		// Only configured addresses: errorEmailToAddress, else errorEmailAddress.
		// The sender falls back to the recipient.
		local.args.to = application.wheels.errorEmailToAddress;
		if (!Len(local.args.to)) {
			local.args.to = application.wheels.errorEmailAddress;
		}
		local.args.from = application.wheels.errorEmailFromAddress;
		if (!Len(local.args.from)) {
			local.args.from = application.wheels.errorEmailAddress;
		}
		if (!Len(local.args.from)) {
			local.args.from = local.args.to;
		}
		if (!Len(local.args.to)) {
			$warnNoErrorEmailRecipient();
			return;
		}
		// Throttle after the recipient check (no state for an unconfigured app)
		// and before building/sending. With both caps 0 this returns
		// allowed=true without reading or creating any state.
		local.throttle = $errorEmailThrottleReserve(arguments.exception);
		if (!local.throttle.allowed) {
			return;
		}
		if (Len(local.args.from) && Len(local.args.to)) {
			if (StructKeyExists(application.wheels, "errorEmailServer") && Len(application.wheels.errorEmailServer)) {
				local.args.server = application.wheels.errorEmailServer;
			}
			local.args.subject = application.wheels.errorEmailSubject;
			local.rootCause = "";
			if (
				StructKeyExists(arguments.exception, "rootCause") && StructKeyExists(arguments.exception.rootCause, "message")
			) {
				local.rootCause = arguments.exception.rootCause.message;
			}
			if (application.wheels.includeErrorInEmailSubject && Len(local.rootCause)) {
				local.args.subject &= ": " & local.rootCause;
			}
			local.args.type = "html";
			local.args.tagContent = $includeAndReturnOutput(
				$template = "/wheels/events/onerror/cfmlerror.cfm",
				exception = arguments.exception
			);
			if (Len(local.throttle.summary)) {
				local.args.tagContent = local.throttle.summary & local.args.tagContent;
			}
			StructDelete(local.args, "layouts", false);
			StructDelete(local.args, "detectMultiPart", false);
			try {
				$mail(argumentCollection = local.args);
			} catch (any e) {
			}
		}
	}

	/**
	 * Internal: one error-email throttle setting as a whole number from 0 to
	 * `maximum`, written as plain digits (an engine double may carry a ".0" tail).
	 * Anything else — missing, fractional, signed, exponent notation, an array or
	 * struct, or out of range — is the fallback; 0 is a valid value (unlimited).
	 * Mirrors JobTickEndpoint.$wholeSetting(), but lives here because onError must
	 * never throw: the one warning is best-effort and the fallback is always used.
	 */
	public numeric function $errorEmailWholeSettingAllowZero(
		required string name,
		required numeric fallback,
		required numeric maximum
	) {
		return $errorEmailWholeSetting(
			name = arguments.name,
			fallback = arguments.fallback,
			maximum = arguments.maximum,
			minimum = 0
		);
	}

	/**
	 * Internal: one error-email throttle setting as a whole number from `minimum`
	 * to `maximum`, written as plain digits. A ".0" tail is accepted because the
	 * JobTickEndpoint.$wholeSetting() precedent accepts it for engine doubles
	 * (that allowance is documented there and deliberately mirrored here).
	 * Anything else — missing, fractional, signed, exponent notation, an array or
	 * struct, or out of range — is the fallback, with one warning per setting.
	 * Never throws: this runs inside onError.
	 */
	public numeric function $errorEmailWholeSetting(
		required string name,
		required numeric fallback,
		required numeric maximum,
		numeric minimum = 0
	) {
		local.value = "";
		try {
			if (StructKeyExists(application, "wheels") && StructKeyExists(application.wheels, arguments.name)) {
				local.value = application.wheels[arguments.name];
			}
		} catch (any e) {
		}
		local.valid = false;
		if (IsSimpleValue(local.value)) {
			local.text = Trim(ToString(local.value));
			if (ReFind("^[0-9]+(\.0+)?$", local.text)) {
				local.number = Val(ListFirst(local.text, "."));
				if (local.number >= arguments.minimum && local.number <= arguments.maximum) {
					local.valid = true;
				}
			}
		}
		if (local.valid) {
			return local.number;
		}
		// Best-effort single warning per setting per application; never throw.
		try {
			if (!StructKeyExists(application.wheels, "$errorEmailThrottleSettingsWarned")) {
				application.wheels["$errorEmailThrottleSettingsWarned"] = {};
			}
			if (!StructKeyExists(application.wheels.$errorEmailThrottleSettingsWarned, arguments.name)) {
				application.wheels.$errorEmailThrottleSettingsWarned[arguments.name] = true;
				WriteLog(
					file = "wheels",
					type = "warning",
					text = "Wheels: #arguments.name# must be a whole number from #arguments.minimum# to #arguments.maximum#; using the default #arguments.fallback# for error-email throttling."
				);
			}
		} catch (any e) {
		}
		return arguments.fallback;
	}

	/**
	 * Internal: the defensive part of fingerprinting — root-cause type/message and
	 * the tagContext frames, from either the root cause or the outer exception.
	 * Every field is optional on some engine; this must never throw.
	 */
	public struct function $errorEmailRootDetails(required any exception) {
		local.details = {type = "Application", message = "", frames = []};
		try {
			local.root = {};
			if (StructKeyExists(arguments.exception, "rootCause") && IsStruct(arguments.exception.rootCause)) {
				local.root = arguments.exception.rootCause;
			}
			if (StructKeyExists(local.root, "type") && IsSimpleValue(local.root.type) && Len(Trim(ToString(local.root.type)))) {
				local.details.type = ToString(local.root.type);
			} else if (StructKeyExists(arguments.exception, "type") && IsSimpleValue(arguments.exception.type) && Len(Trim(ToString(arguments.exception.type)))) {
				local.details.type = ToString(arguments.exception.type);
			}
			if (StructKeyExists(local.root, "message") && IsSimpleValue(local.root.message)) {
				local.details.message = ToString(local.root.message);
			} else if (StructKeyExists(arguments.exception, "message") && IsSimpleValue(arguments.exception.message)) {
				local.details.message = ToString(arguments.exception.message);
			}
			if (StructKeyExists(local.root, "tagContext") && IsArray(local.root.tagContext)) {
				local.details.frames = local.root.tagContext;
			} else if (StructKeyExists(arguments.exception, "tagContext") && IsArray(arguments.exception.tagContext)) {
				local.details.frames = arguments.exception.tagContext;
			} else if (StructKeyExists(local.root, "tagContext") && IsStruct(local.root.tagContext)) {
				local.details.frames = [local.root.tagContext];
			} else if (StructKeyExists(arguments.exception, "tagContext") && IsStruct(arguments.exception.tagContext)) {
				local.details.frames = [arguments.exception.tagContext];
			}
		} catch (any e) {
		}
		return local.details;
	}

	/**
	 * Internal: first application frame as {file, line}. Framework frames under
	 * vendor/wheels are skipped; with no app frame the first frame is used, and
	 * with no frames at all the file is "no-frame". Defensive on every shape.
	 */
	public struct function $errorEmailApplicationFrame(required array frames) {
		local.first = {};
		local.firstApplication = {};
		try {
			for (local.frame in arguments.frames) {
				if (!IsStruct(local.frame)) {
					continue;
				}
				local.path = "";
				if (StructKeyExists(local.frame, "template") && IsSimpleValue(local.frame.template) && Len(Trim(ToString(local.frame.template)))) {
					local.path = ToString(local.frame.template);
				} else if (StructKeyExists(local.frame, "file") && IsSimpleValue(local.frame.file)) {
					local.path = ToString(local.frame.file);
				}
				local.line = 0;
				if (StructKeyExists(local.frame, "line") && IsNumeric(local.frame.line)) {
					local.line = Int(Val(local.frame.line));
				}
				local.candidate = {path = local.path, line = local.line};
				if (StructIsEmpty(local.first)) {
					local.first = local.candidate;
				}
				local.normalized = Replace(local.path, "\", "/", "all");
				if (!FindNoCase("/vendor/wheels/", "/" & local.normalized & "/")) {
					local.firstApplication = local.candidate;
					break;
				}
			}
		} catch (any e) {
		}
		local.use = StructIsEmpty(local.firstApplication) ? local.first : local.firstApplication;
		local.file = "no-frame";
		local.line = 0;
		if (!StructIsEmpty(local.use)) {
			local.normalized = Replace(local.use.path, "\", "/", "all");
			if (Len(local.normalized)) {
				local.file = GetFileFromPath(local.normalized);
				if (!Len(local.file)) {
					// GetFileFromPath can return "" on Windows for a normalized path
					// (e.g. a trailing separator or a drive-relative form). Fall back
					// to the last path segment, never the full path: a deployment root
					// in the fingerprint would split the same failure across installs.
					local.file = ListLast(local.normalized, "/");
				}
				if (!Len(local.file)) {
					local.file = "no-frame";
				}
			}
			local.line = local.use.line;
		}
		return {file = local.file, line = local.line};
	}

	/**
	 * Internal: SHA-256 fingerprint of an exception's root cause — type, message
	 * (first 1000 chars) and the first application stack frame's file basename and
	 * line. Only the hash is stored in application state.
	 */
	public string function $errorEmailFingerprint(required any exception) {
		local.details = $errorEmailRootDetails(arguments.exception);
		local.frame = $errorEmailApplicationFrame(local.details.frames);
		local.canonical = LCase(Trim(local.details.type)) & "|" & LCase(Trim(Left(local.details.message, 1000))) & "|" & LCase(Trim(local.frame.file)) & ":" & local.frame.line;
		return Hash(local.canonical, "SHA-256", "utf-8");
	}

	/**
	 * Internal: warn once per application that the throttle lock was unavailable.
	 * Fail-open is deliberate, but a missing lock on every error must not write a
	 * log line per error — that is the flood this feature exists to prevent,
	 * moved into the log. Mirrors $legacyDebugIpBlockWarned (settings.cfm).
	 * Best-effort: never throws.
	 */
	public void function $warnErrorEmailThrottleLockFailure() {
		try {
			if (StructKeyExists(application.wheels, "$errorEmailThrottleLockWarned")) {
				return;
			}
			application.wheels["$errorEmailThrottleLockWarned"] = true;
			$errorEmailThrottleLogWarning(
				text = "Wheels: the error-email throttle lock was not available; sending error emails unthrottled (fail-open). This warning is logged once per application start."
			);
		} catch (any e) {
		}
	}

	/**
	 * Internal seam for the lock warning: the spec replaces this method with a
	 * counter, so the "one warning per application, not one per error" contract
	 * is actually observed rather than inferred from the flag. Production writes
	 * one wheels.log warning; the try/catch keeps logging failures harmless.
	 */
	public void function $errorEmailThrottleLogWarning(required string text) {
		try {
			WriteLog(file = "wheels", type = "warning", text = arguments.text);
		} catch (any e) {
		}
	}

	/**
	 * Internal: decides whether this error email may be sent and, when one is
	 * allowed after suppressions, returns the numbers-only summary paragraph.
	 * Fails open: with both caps 0 it never touches state, and a lock failure is
	 * logged and treated as allowed (a throttling failure must not lose an error).
	 */
	public struct function $errorEmailThrottleReserve(required any exception) {
		local.perCap = $errorEmailWholeSettingAllowZero(name = "errorEmailRateLimit", fallback = 0, maximum = 1000);
		local.globalCap = $errorEmailWholeSettingAllowZero(name = "errorEmailGlobalRateLimit", fallback = 0, maximum = 10000);
		// Approved range is 1..1440: 0 is out of range and falls back with one
		// warning (the helper logs it), never a silent clamp.
		local.window = $errorEmailWholeSetting(
			name = "errorEmailRateWindowMinutes",
			fallback = 15,
			maximum = 1440,
			minimum = 1
		);
		if (local.perCap == 0 && local.globalCap == 0) {
			return {allowed = true, summary = ""};
		}
		local.hash = $errorEmailFingerprint(arguments.exception);
		local.result = {allowed = true, summary = ""};
		try {
			lock name="wheels.errorEmailThrottle.#application.applicationName#" type="exclusive" timeout="5" {
				local.result = $errorEmailThrottleUnderLock(
					hash = local.hash,
					perCap = local.perCap,
					globalCap = local.globalCap,
					window = local.window
				);
			}
		} catch (any e) {
			$warnErrorEmailThrottleLockFailure();
			return {allowed = true, summary = ""};
		}
		return local.result;
	}

	/**
	 * Internal: the locked half of $errorEmailThrottleReserve. Fixed window; a
	 * rolled window keeps `suppressed` until an allowed email reports it, so the
	 * next send still summarises everything suppressed since the previous one.
	 * State is capped at 512 fingerprints (expired, unsuppressed entries pruned
	 * first, then the oldest windowStart evicted).
	 */
	public struct function $errorEmailThrottleUnderLock(
		required string hash,
		required numeric perCap,
		required numeric globalCap,
		required numeric window
	) {
		if (!StructKeyExists(application.wheels, "errorEmailThrottle") || !IsStruct(application.wheels.errorEmailThrottle)) {
			application.wheels["errorEmailThrottle"] = {
				global = {windowStart = Now(), count = 0, suppressed = 0},
				fingerprints = {}
			};
		}
		local.state = application.wheels.errorEmailThrottle;
		local.now = Now();
		if (DateDiff("n", local.state.global.windowStart, local.now) >= arguments.window) {
			local.state.global.windowStart = local.now;
			local.state.global.count = 0;
		}
		if (!StructKeyExists(local.state.fingerprints, arguments.hash)) {
			local.state.fingerprints[arguments.hash] = {windowStart = local.now, count = 0, suppressed = 0};
		}
		local.fingerprint = local.state.fingerprints[arguments.hash];
		if (DateDiff("n", local.fingerprint.windowStart, local.now) >= arguments.window) {
			local.fingerprint.windowStart = local.now;
			local.fingerprint.count = 0;
		}

		local.allowed = true;
		if (arguments.perCap > 0 && local.fingerprint.count >= arguments.perCap) {
			local.allowed = false;
		}
		if (arguments.globalCap > 0 && local.state.global.count >= arguments.globalCap) {
			local.allowed = false;
		}

		if (!local.allowed) {
			local.fingerprint.suppressed = local.fingerprint.suppressed + 1;
			local.state.global.suppressed = local.state.global.suppressed + 1;
			$errorEmailThrottlePrune(state = local.state, window = arguments.window, now = local.now);
			return {allowed = false, summary = ""};
		}

		local.fingerprintSuppressed = local.fingerprint.suppressed;
		local.globalSuppressed = local.state.global.suppressed;
		local.fingerprint.count = local.fingerprint.count + 1;
		local.state.global.count = local.state.global.count + 1;
		local.fingerprint.suppressed = 0;
		local.state.global.suppressed = 0;
		$errorEmailThrottlePrune(state = local.state, window = arguments.window, now = local.now);
		return {
			allowed = true,
			summary = $errorEmailThrottleSummary(
				fingerprintSuppressed = local.fingerprintSuppressed,
				globalSuppressed = local.globalSuppressed,
				window = arguments.window
			)
		};
	}

	/**
	 * Internal: the numbers-only summary paragraph; no exception text. Empty when
	 * nothing was suppressed since the previous allowed email.
	 */
	public string function $errorEmailThrottleSummary(
		required numeric fingerprintSuppressed,
		required numeric globalSuppressed,
		required numeric window
	) {
		local.minutes = arguments.window;
		if (arguments.fingerprintSuppressed > 0 && arguments.globalSuppressed > 0) {
			return "<p><strong>Wheels:</strong> #arguments.fingerprintSuppressed# occurrence(s) of this error and #arguments.globalSuppressed# error email(s) were suppressed in the last #local.minutes# minute(s).</p>";
		}
		if (arguments.fingerprintSuppressed > 0) {
			return "<p><strong>Wheels:</strong> #arguments.fingerprintSuppressed# occurrence(s) of this error were suppressed in the last #local.minutes# minute(s).</p>";
		}
		if (arguments.globalSuppressed > 0) {
			return "<p><strong>Wheels:</strong> #arguments.globalSuppressed# error email(s) were suppressed in the last #local.minutes# minute(s).</p>";
		}
		return "";
	}

	/**
	 * Internal: bound the throttle state to 512 fingerprints. Expired entries with
	 * nothing suppressed are dropped first; if that is not enough, the oldest
	 * windowStart goes. Hashes are 64 characters and values are small, so the cap
	 * keeps a bot hitting unique paths from growing state without limit.
	 */
	public void function $errorEmailThrottlePrune(required struct state, required numeric window, required any now) {
		local.max = 512;
		if (StructCount(arguments.state.fingerprints) <= local.max) {
			return;
		}
		for (local.key in StructKeyArray(arguments.state.fingerprints)) {
			local.entry = arguments.state.fingerprints[local.key];
			if (local.entry.suppressed == 0 && DateDiff("n", local.entry.windowStart, arguments.now) >= arguments.window) {
				StructDelete(arguments.state.fingerprints, local.key);
			}
		}
		while (StructCount(arguments.state.fingerprints) > local.max) {
			local.oldestKey = "";
			local.oldest = "";
			for (local.key in StructKeyArray(arguments.state.fingerprints)) {
				local.entry = arguments.state.fingerprints[local.key];
				if (!Len(local.oldestKey) || DateCompare(local.entry.windowStart, local.oldest) < 0) {
					local.oldestKey = local.key;
					local.oldest = local.entry.windowStart;
				}
			}
			if (!Len(local.oldestKey)) {
				break;
			}
			StructDelete(arguments.state.fingerprints, local.oldestKey);
		}
	}

	/**
	 * sendEmailOnError is on but no recipient is configured: say so once per
	 * application start in wheels.log instead of sending anything.
	 */
	public void function $warnNoErrorEmailRecipient() {
		if (StructKeyExists(application.wheels, "$errorEmailRecipientWarned")) {
			return;
		}
		application.wheels["$errorEmailRecipientWarned"] = true;
		try {
			WriteLog(
				file = "wheels",
				type = "warning",
				text = "Wheels: sendEmailOnError is on but no error email recipient is configured, so no error email was sent. Set errorEmailAddress (or errorEmailToAddress) in config/settings.cfm or config/production/settings.cfm."
			);
		} catch (any e) {
		}
	}

	// Untyped return: this returns either {} or a cfcatch/exception object,
	// and Adobe's struct return-type validator rejects the latter.
	public any function $runOnErrorResolveWheelsError(required exception) {
		// Returns {} when the exception is not a Wheels-raised error.
		local.wheelsError = {};
		if ($engineAdapter().isBoxLang()) {
			if (StructKeyExists(arguments.exception, "type") && Left(arguments.exception.type, 6) == "Wheels") {
				local.wheelsError = arguments.exception;
			} else if (
				StructKeyExists(arguments.exception, "cause")
				&& !IsNull(arguments.exception.cause) && IsStruct(arguments.exception.cause)
				&& StructKeyExists(arguments.exception.cause, "rootCause")
				&& !IsNull(arguments.exception.cause.rootCause)
				&& IsStruct(arguments.exception.cause.rootCause)
				&& StructKeyExists(arguments.exception.cause.rootCause, "type")
				&& Left(arguments.exception.cause.rootCause.type, 6) == "Wheels"
			) {
				local.wheelsError = arguments.exception.cause.rootCause;
			}
		} else {
			// IsDefined (not IsStruct): the production error path can hand us a
			// rootCause that is a real caught exception / Java Throwable, not a plain
			// struct, so IsStruct would wrongly drop a genuine Wheels error to 500.
			// IsDefined string-resolves the whole dotted path in one evaluation —
			// true for a struct OR an object that exposes `.type`, false when
			// rootCause is absent, null, or has no type (so a typeless rootCause
			// falls through to {} instead of crashing the error page).
			if (
				IsDefined("arguments.exception.rootCause.type")
				&& Left(arguments.exception.rootCause.type, 6) == "Wheels"
			) {
				local.wheelsError = arguments.exception.rootCause;
			} else if (
				StructKeyExists(arguments.exception, "cause")
				&& !IsNull(arguments.exception.cause) && IsStruct(arguments.exception.cause)
				&& StructKeyExists(arguments.exception.cause, "rootCause")
				&& !IsNull(arguments.exception.cause.rootCause)
				&& IsStruct(arguments.exception.cause.rootCause)
				&& StructKeyExists(arguments.exception.cause.rootCause, "type")
				&& Left(arguments.exception.cause.rootCause.type, 6) == "Wheels"
			) {
				local.wheelsError = arguments.exception.cause.rootCause;
			}
		}
		return local.wheelsError;
	}

	/**
	 * Maps a `Wheels.*` error type to the HTTP status its error page should carry.
	 * Single source of truth for both the render path and onerrorSpec.
	 *
	 * 404 is a client-triggerable ALLOW-LIST, not "any `Wheels.*NotFound`". Only the
	 * not-found types a client URL can produce get a 404; every other `*NotFound`
	 * (and every unmatched type) defaults to 500 so monitoring sees the server
	 * fault. This reverses the earlier "any `*NotFound` -> 404" rule.
	 *
	 * - 404: `Wheels.RouteNotFound`, `Wheels.RecordNotFound`, `Wheels.ViewNotFound`
	 *   (a URL naming a non-existent view-only action), `Wheels.ActionNotAllowed`
	 *   (a helper/$-named action treated as missing, #2845/#3075),
	 *   `Wheels.ActionParameterMissing` (a /wheels/ dev-GUI URL that names no
	 *   action), and `Wheels.FileNotFound` (`sendFile()` for a missing file: it
	 *   usually serves a client-addressed download route). `Wheels.ImageFileNotFound`
	 *   stays 500. #2319/#3075.
	 * - 403: a policy denial (`Wheels.NotAuthorized`, #3156) or a missing/invalid
	 *   CSRF token (`Wheels.InvalidAuthenticityToken`) — a forged or expired-form
	 *   post is a client error, not a server error (A-F7).
	 * - 406: `Wheels.FormatNotAcceptable` — an explicit `.ext` / `?format=` the
	 *   action cannot answer (#3866).
	 * - 500: everything else, including server-side schema/config misses
	 *   (`Wheels.TableNotFound`, `Wheels.DataSourceNotFound`,
	 *   `Wheels.ColumnNotFound` — a misconfigured or unmigrated deploy, A-F4),
	 *   every other `*NotFound` (Model, Method, Filter, Association, Package,
	 *   Vite assets/manifest, …), and any future type. Serving 404 for these
	 *   hides a server fault from monitoring.
	 */
	public numeric function $wheelsErrorStatusCode(required string type) {
		// 404 is a client-triggerable ALLOW-LIST: only the not-found types a client
		// URL can produce — an unknown route, or a missing record/view/action for a
		// resolved route. The framework commits 404 at these throw sites via
		// $throwErrorOrShow404Page (RouteNotFound in Dispatch; RecordNotFound and
		// ViewNotFound — a URL naming a non-existent view-only action — in
		// controller/processing; ActionNotAllowed, a helper/$-named action treated
		// as missing, #2845/#3075), plus FileNotFound: sendFile() usually serves a
		// client-addressed download route, so a missing file is the client's "not
		// found" (ImageFileNotFound is not on the list). Every OTHER Wheels.*NotFound is a server-side
		// config/code fault (a missing table, datasource, column, model, method,
		// filter, association, calculated property, group column, identity, key,
		// object, package, query handle, service, job class, Vite asset/manifest,
		// image file, …) and defaults to 500 so monitoring sees it — including any
		// future *NotFound type. (A-F4; follows #2319/#3075/#3156.)
		if (
			ReFindNoCase("^Wheels\.(Route|Record|View|File)NotFound$", arguments.type)
			|| arguments.type == "Wheels.ActionNotAllowed"
			|| arguments.type == "Wheels.ActionParameterMissing"
		) {
			return 404;
		}
		// 403: a policy denial (#3156) or a missing/invalid CSRF token (A-F7).
		if (ReFindNoCase("^Wheels\.(NotAuthorized|InvalidAuthenticityToken)$", arguments.type)) {
			return 403;
		}
		// 406: an explicit .[format] / ?format= the action cannot answer (#3866).
		if (arguments.type == "Wheels.FormatNotAcceptable") {
			return 406;
		}
		return 500;
	}


	public string function $runOnErrorRenderWheelsError(required wheelsError, required format) {
		// Map Wheels error types to HTTP status codes via the
		// $wheelsErrorStatusCode allow-list: the client-triggerable
		// not-found types (RouteNotFound, RecordNotFound, ViewNotFound,
		// FileNotFound, ActionNotAllowed, ActionParameterMissing) are 404; a policy
		// denial or missing/invalid CSRF token is 403; FormatNotAcceptable
		// is 406; everything else — including server-side *NotFound
		// (table/datasource/column/model/package/…) — is 500. See
		// $wheelsErrorStatusCode for the full rationale (#2319/#3075/#3156).
		// Set the status BEFORE writing the body so the response
		// header is committed at the right code regardless of
		// when the servlet engine flushes (HTML-format Wheels
		// errors used to render with HTTP 200 because no
		// $header(statusCode=...) fired before the body was
		// written — see GH #2319). Note: $throwErrorOrShow404Page
		// already calls $header(statusCode=404) before throwing
		// (and the authorization mixin's $notAuthorized() calls
		// $header(statusCode=403)), but onError reaches us via
		// Application.cfc which can reset the response, so we
		// re-assert the status here.
		$header(
			statusCode = StructKeyExists(arguments.wheelsError, "type")
				? $wheelsErrorStatusCode(arguments.wheelsError.type)
				: 500
		);
		local.rv = "";
		if (arguments.format == "json") {
			$header(name = "Content-Type", value = "application/json");
			local.rv = SerializeJSON(arguments.wheelsError);
		} else if (arguments.format == "xml") {
			$header(name = "Content-Type", value = "text/xml");
			local.rv = $toXml(arguments.wheelsError);
		} else {
			// Default HTML error display
			if (!StructKeyExists(request.wheels, "internalHeaderLoaded")) {
				local.rv &= $includeAndReturnOutput($template = "/wheels/public/layout/_header_simple.cfm");
			}
			local.rv &= $includeAndReturnOutput(
				$template = "/wheels/events/onerror/wheelserror.cfm",
				wheelsError = arguments.wheelsError
			);
			if (!StructKeyExists(request.wheels, "internalHeaderLoaded")) {
				local.rv &= $includeAndReturnOutput($template = "/wheels/public/layout/_footer_simple.cfm");
			}
		}
		return local.rv;
	}

	/**
	 * "json", "md" or "" (not an agent-readable error response). Only in the
	 * development environment with showErrorInformation on; with it off the
	 * response is today's. An explicit ?format= decides first (json or md; any
	 * other value keeps today's handling); otherwise JSON when the request asks for
	 * it, and Markdown when the Accept header lists text/markdown without
	 * application/json. "md" is a format for error responses only, never added to
	 * the formats setting, so controller content negotiation is unaffected.
	 */
	public string function $agentErrorFormat() {
		if ($get("environment") != "development" || !$get("showErrorInformation")) {
			return "";
		}
		local.param = $errorFormatParam();
		if (Len(local.param)) {
			return ListFindNoCase("json,md", local.param) ? LCase(local.param) : "";
		}
		local.accept = $errorAcceptHeader();
		if (FindNoCase("application/json", local.accept) || $getRequestFormat() == "json") {
			return "json";
		}
		if (FindNoCase("text/markdown", local.accept)) {
			return "md";
		}
		return "";
	}

	/**
	 * The request's ?format= value when it is alphanumeric (the same guard as
	 * $getRequestFormat), else "".
	 */
	public string function $errorFormatParam() {
		if (StructKeyExists(url, "format") && IsSimpleValue(url.format) && ReFind("^[A-Za-z0-9]+$", url.format)) {
			return url.format;
		}
		return "";
	}

	public string function $errorAcceptHeader() {
		return IsDefined("request.cgi.http_accept") ? request.cgi.http_accept : "";
	}

	public any function $errorCopyPayloadBuilder() {
		return CreateObject("component", "wheels.events.onerror.ErrorCopyPayload");
	}

	/**
	 * The development JSON / Markdown error response: the error-page payload plus
	 * statusCode, with the same status mapping as the HTML page.
	 */
	public string function $runOnErrorRenderAgentError(required exception, required string format) {
		local.wheelsError = $runOnErrorResolveWheelsError(arguments.exception);
		local.isWheelsError = !StructIsEmpty(local.wheelsError);
		local.statusCode = local.isWheelsError && StructKeyExists(local.wheelsError, "type")
			? $wheelsErrorStatusCode(local.wheelsError.type)
			: 500;
		// Drop whatever the request wrote before it failed, so the body is only the
		// JSON or Markdown (best-effort: a no-op once the response is committed).
		$content(reset = true);
		$header(statusCode = local.statusCode);
		local.payload = $agentErrorPayload(local.isWheelsError ? local.wheelsError : arguments.exception);
		local.payload["statusCode"] = local.statusCode;
		if (arguments.format == "md") {
			$header(name = "Content-Type", value = "text/markdown; charset=utf-8");
			return $errorCopyPayloadBuilder().toMarkdown(local.payload);
		}
		$header(name = "Content-Type", value = "application/json; charset=utf-8");
		return SerializeJSON(local.payload);
	}

	/**
	 * The error-page payload for an error, or just its type and message when
	 * building the payload fails, so the original error is never masked.
	 */
	public struct function $agentErrorPayload(required source) {
		try {
			return $errorCopyPayloadBuilder().build(wheelsError = arguments.source);
		} catch (any e) {
			return {
				"source" = "wheels-error-page",
				"exception" = {
					"type" = IsStruct(arguments.source) && StructKeyExists(arguments.source, "type") && IsSimpleValue(arguments.source.type) ? arguments.source.type : "",
					"message" = IsStruct(arguments.source) && StructKeyExists(arguments.source, "message") && IsSimpleValue(arguments.source.message) ? arguments.source.message : ""
				},
				"payloadError" = e.message
			};
		}
	}

	public string function $runOnErrorRenderException(required exception, required format) {
		if (arguments.format == "json") {
			$header(name = "Content-Type", value = "application/json");
			$header(statusCode = 500);
			local.rv = SerializeJSON(arguments.exception);
		} else if (arguments.format == "xml") {
			$header(name = "Content-Type", value = "text/xml");
			$header(statusCode = 500);
			local.rv = $toXml(arguments.exception);
		} else {
			// Generic HTML error: normalize it to the Wheels error shape and render
			// the styled page. Throwing here relied on the engine's onError, but the
			// app's outer catch intercepted it and showed the minimal "Application
			// Error" fallback, losing the file/line/stack/copy page (#4688). This
			// branch only runs with showErrorInformation on; the production path
			// ($runOnErrorRenderTemplate) and startup/teardown are unchanged.
			local.root = arguments.exception;
			if (
				StructKeyExists(arguments.exception, "rootCause")
				&& IsStruct(arguments.exception.rootCause)
			) {
				local.root = arguments.exception.rootCause;
			}
			local.type = "Application";
			if (
				StructKeyExists(local.root, "type")
				&& IsSimpleValue(local.root.type)
				&& Len(local.root.type)
			) {
				local.type = local.root.type;
			}
			local.message = "Application error";
			if (
				StructKeyExists(local.root, "message")
				&& IsSimpleValue(local.root.message)
				&& Len(local.root.message)
			) {
				local.message = local.root.message;
			}
			local.extendedInfo = "";
			if (StructKeyExists(local.root, "detail") && IsSimpleValue(local.root.detail)) {
				local.extendedInfo = local.root.detail;
			}
			// The styled template interpolates message/extendedInfo raw (it only
			// rewrites backticks to <code>). A generic DB/Java exception can carry
			// attacker-influenced SQL or request text, so encode at this seam —
			// the same protection the minimal fallback provided. Wheels.* errors
			// keep their own (already-safe) shape and are not re-encoded.
			// Some engines (RustCFML) encode the backtick itself, which would stop
			// wheelserror.cfm's backtick-><code> rewrite from matching. Restore the
			// backtick entity to a literal backtick (hex `&#x60;` / `&#X60;` or
			// decimal `&#96;`, zero-padded too); backticks are not XSS-dangerous on
			// their own, and everything else (<, >, &, quotes) stays encoded. The
			// regex is built with Chr() so CFML does not interpolate the '#'.
			local.message = EncodeForHTML(local.message);
			local.extendedInfo = EncodeForHTML(local.extendedInfo);
			local.backtickEntity = Chr(38) & Chr(35) & "([xX]0*60|0*96);";
			local.message = ReReplaceNoCase(local.message, local.backtickEntity, "`", "all");
			local.extendedInfo = ReReplaceNoCase(local.extendedInfo, local.backtickEntity, "`", "all");
			local.tagContext = [];
			if (StructKeyExists(local.root, "tagContext") && IsArray(local.root.tagContext)) {
				local.tagContext = local.root.tagContext;
			}
			local.wheelsError = {
				"type" = local.type,
				"message" = local.message,
				"extendedInfo" = local.extendedInfo,
				"tagContext" = local.tagContext
			};
			local.rv = $runOnErrorRenderWheelsError(local.wheelsError, "html");
		}
		return local.rv;
	}

	public string function $runOnErrorRenderTemplate(required exception, required eventName) {
		// Classify the response status through the same $wheelsErrorStatusCode
		// allow-list the development path uses ($runOnErrorRenderWheelsError),
		// instead of returning 500 for every error. Otherwise a production
		// (showErrorInformation off) request that raised a client-triggerable
		// Wheels.*NotFound came back 500 rather than 404, and a
		// Wheels.NotAuthorized came back 500 rather than 403 — the classification
		// only ran when showErrorInformation was on (#2319/#3075/#3156). A
		// non-Wheels exception has no resolved type and stays 500.
		local.wheelsError = $runOnErrorResolveWheelsError(arguments.exception);
		$header(
			statusCode = (!StructIsEmpty(local.wheelsError) && StructKeyExists(local.wheelsError, "type"))
				? $wheelsErrorStatusCode(local.wheelsError.type)
				: 500
		);

		local.format = $getRequestFormat();
		local.formatSpecificTemplate = "#application.wheels.eventPath#/onerror.#local.format#.cfm";

		if (FileExists(ExpandPath(local.formatSpecificTemplate))) {
			local.errorTemplate = local.formatSpecificTemplate;
		} else {
			local.errorTemplate = "#application.wheels.eventPath#/onerror.cfm";
		}

		local.rv = $includeAndReturnOutput(
			$template = local.errorTemplate,
			eventName = arguments.eventName,
			exception = arguments.exception
		);

		if (local.format == "json") {
			$header(name = "Content-Type", value = "application/json");
		} else if (local.format == "xml") {
			$header(name = "Content-Type", value = "application/xml");
		}
		return local.rv;
	}

	public void function $runOnRequestStart(required targetPage) {
		// Perform the redirect-after-reload that onApplicationStart deferred
		// (issue #3054). The redirect must not fire inside onApplicationStart
		// itself: cflocation aborts the event mid-flight and the engine then
		// discards the half-started application, silently reverting URL
		// environment switches into production/maintenance (the two
		// environments that auto-enable redirectAfterReload). By the time this
		// event runs, the new application — including a switched environment —
		// has been persisted, so aborting here is safe. Runs first on purpose:
		// nothing else in this event matters for a request being redirected.
		if (StructKeyExists(request, "wheels") && StructKeyExists(request.wheels, "redirectAfterReloadUrl")) {
			// The URL is built from the app-relative path_info: keep it a path on this site
			// and put the subfolder back (#3948).
			local.redirectAfterReloadUrl = $reloadRedirectPath(path = request.wheels.redirectAfterReloadUrl);
			StructDelete(request.wheels, "redirectAfterReloadUrl");
			$location(url = local.redirectAfterReloadUrl, addToken = false);
		}
		// A test run that died before restoring the datasource settings it switched
		// (its request was killed, so its finally block never ran) leaves markers
		// behind. Once that run's deadline has passed, put the settings back so the
		// app does not keep reading and writing the test datasource.
		if (StructKeyExists(application, "$$$appTestOriginalDataSource")) {
			application.wo.$recoverStrandedTestRun(force = false);
		}

		// If the first debug point has not already been set in a reload request we set it here.
		if ($get("showDebugInformation")) {
			if (StructKeyExists(request.wheels, "execution")) {
				$debugPoint("reload");
			} else {
				$debugPoint("total");
			}
			$debugPoint("requestStart");
		}

		// Copy over the cgi variables we need to the request scope unless it's already been done on application start.
		if (!StructKeyExists(request, "cgi")) {
			request.cgi = $cgiScope();
		}

		// Copy HTTP headers.
		$initializeRequestHeaders();

		// Soft-reload of app/global/*.cfm when bare ?reload=true is hit in dev
		// and any tracked include has a newer mtime. The password-gated
		// applicationStop() path already does a full re-init, so we skip the
		// check when url.password is present (issue 2792).
		//
		// The environment guard is intentional: this soft-reload is a
		// development-only convenience. Use the password-gated reload for
		// non-dev environments — setting reloadOnGlobalChange=true outside
		// development is a deliberate no-op.
		if (
			StructKeyExists(url, "reload")
			&& !StructKeyExists(url, "password")
			&& StructKeyExists(application.wheels, "reloadOnGlobalChange")
			&& application.wheels.reloadOnGlobalChange
			&& application.wheels.environment == "development"
			&& StructKeyExists(application.wheels, "globalIncludesSnapshot")
			&& application.wo.$globalIncludesChanged(snapshot = application.wheels.globalIncludesSnapshot)
		) {
			// Double-checked locking — two concurrent ?reload=true hits would
			// otherwise both pass the outer check and race on $reincludeGlobals
			// against the same application.wo instance. Lock name is
			// per-application so shared Adobe CF servers running multiple
			// apps don't serialize on a single global lock.
			lock type="exclusive" name="wheels_reload_globals_#application.applicationName#" timeout="5" {
				if (application.wo.$globalIncludesChanged(snapshot = application.wheels.globalIncludesSnapshot)) {
					application.wo.$reincludeGlobals();
					application.wheels.globalIncludesSnapshot = application.wo.$snapshotGlobalIncludes();
				}
			}
		}

		// Reload the plugins on each request if cachePlugins is set to false.
		if (!application.wheels.cachePlugins) {
			$loadPlugins();
		}

		// Reload packages on each request if cachePlugins is set to false.
		if (!application.wheels.cachePlugins && StructKeyExists(application.wheels, "enablePackagesComponent") && application.wheels.enablePackagesComponent) {
			$loadPackages();
		}

		// Inject methods from plugins and packages directly to Application.cfc.
		// Uses the shared application-cached Plugins instance ($pluginObj). The
		// previous unconditional `new wheels.Plugins()` at the top of this event
		// paid a full Plugins + wheels.Global pseudo-constructor on every
		// request; #3160 (Stage 3 PR A) moved the construction inside this
		// mixins-nonempty guard so mixin-free apps skip it, and this change
		// (PR B) drops the per-request construction entirely in favor of the
		// cached instance (issue #2897).
		if (!StructIsEmpty(application.wheels.mixins)) {
			$engineAdapter().prepareDIComplete(variables, this);
			$pluginObj().$initializeMixins(variables);
		}

		if (application.wheels.environment == "maintenance") {
			// Exceptions come from config only (set(ipExceptions="...")). The legacy ?except=
			// URL parameter let any anonymous client rewrite the exception list for everyone
			// (issue #2953), so request data is no longer written into the application scope.
			// The client IP is the socket address unless the app opted into X-Forwarded-For
			// (rightmost hop) via set(trustProxyHeaders=true).
			if (
				!$maintenanceModeExempt(
					exceptions = application.wheels.ipExceptions,
					userAgent = cgi.http_user_agent,
					clientIp = $trustedClientIp()
				)
			) {
				$header(statusCode = 503);

				// Set the content to be displayed in maintenance mode to a request variable and exit the function.
				// This variable is then checked in the Wheels $request function (which is what sets what to render).
				request.$wheelsAbortContent = $includeAndReturnOutput(
					$template = "#application.wheels.eventPath#/onmaintenance.cfm"
				);
				return;
			}
		}
		if (Right(arguments.targetPage, 4) == ".cfc") {
			StructDelete(this, "onRequest");
			StructDelete(variables, "onRequest");
		}
		if (!application.wheels.cacheModelConfig) {
			local.lockName = "modelLock" & application.applicationName;
			$simpleLock(name = local.lockName, execute = "$clearModelInitializationCache", type = "exclusive");
		}
		if (!application.wheels.cacheControllerConfig) {
			local.lockName = "controllerLock" & application.applicationName;
			$simpleLock(name = local.lockName, execute = "$clearControllerInitializationCache", type = "exclusive");
		}
		if (!application.wheels.cacheDatabaseSchema) {
			$clearCache("sql");
		}
		if (application.wheels.allowCorsRequests) {
			// When a wheels.middleware.Cors instance is registered it owns CORS
			// headers + preflight; emitting the global headers here too would
			// stack duplicate Access-Control-Allow-* values (a duplicate
			// Access-Control-Allow-Origin makes browsers reject the response).
			// Defer to the middleware pipeline and warn once. (#3114)
			if ($corsMiddlewareActive()) {
				$warnGlobalCorsDeferred();
			} else {
				$setCORSHeaders(
					allowOrigin = application.wheels.accessControlAllowOrigin,
					allowCredentials = application.wheels.accessControlAllowCredentials,
					allowHeaders = application.wheels.accessControlAllowHeaders,
					allowMethods = application.wheels.accessControlAllowMethods,
					allowMethodsByRoute = application.wheels.accessControlAllowMethodsByRoute
				);
			}
		}
		$include(template = "#application.wheels.eventPath#/onrequeststart.cfm");
		if ($get("showDebugInformation")) {
			$debugPoint("requestStart");
		}

		// Also for CORS compliance, an OPTIONS request must return 200 and the above headers. No data is required.
		// This will be remove when OPTIONS is implemented in the mapper (issue #623)
		// Skipped when a wheels.middleware.Cors instance is registered — the
		// dispatch pipeline answers preflight via $hasPreflightCapableMiddleware()
		// so aborting here (with no headers, since $setCORSHeaders was deferred)
		// would break the preflight. (#3114)
		if (
			application.wheels.allowCorsRequests
			&& !$corsMiddlewareActive()
			&& StructKeyExists(request, "CGI")
			&& StructKeyExists(request.CGI, "request_method")
			&& request.CGI.request_method eq "OPTIONS"
		) {
			abort;
		}
	}

	/**
	 * Internal function. Memoizes HTTP request headers in request.$wheelsHeaders.
	 * Reuses the GetHTTPRequestData() result stored by $initializeRequestScope()
	 * so the request body is not materialized a second time per request.
	 */
	public void function $initializeRequestHeaders() {
		if (!StructKeyExists(request, "$wheelsHeaders")) {
			if (StructKeyExists(request, "wheels") && StructKeyExists(request.wheels, "httpRequestData")) {
				request.$wheelsHeaders = request.wheels.httpRequestData.headers;
			} else {
				request.$wheelsHeaders = GetHTTPRequestData().headers;
			}
		}
	}

	public void function $runOnRequestEnd(required targetpage) {
		if ($get("showDebugInformation")) {
			$debugPoint("requestEnd");
		}
		$restoreTestRunnerApplicationScope();
		$include(template = "#application.wheels.eventPath#/onrequestend.cfm");
		if ($get("showDebugInformation")) {
			$debugPoint("requestEnd,total");
		}
	}

	public void function $runOnSessionStart() {
		$initializeRequestScope();
		$include(template = "#application.wheels.eventPath#/onsessionstart.cfm");
	}

	public void function $runOnSessionEnd(required sessionScope, required applicationScope) {
		$include(template = "#arguments.applicationScope.wheels.eventPath#/onsessionend.cfm", argumentCollection = arguments);
	}

	public void function $runOnMissingTemplate(required targetpage) {
		// Missing templates are always 404, regardless of showErrorInformation:
		// the status clients and monitoring see must not depend on how much error
		// detail the environment renders. (#4694)
		$header(statusCode = 404);
		$includeAndOutput(template = "#application.wheels.eventPath#/onmissingtemplate.cfm");
		abort;
	}
	
	/**
	 * Internal function to detect the request format.
	 */
	public string function $getRequestFormat() {
		local.rv = "html";
		if (StructKeyExists(url, "format")) {
			// Security: reject non-alphanumeric url.format to prevent LFI via the error-template include path in $runOnError.
			if (ReFind("^[A-Za-z0-9]+$", url.format)) {
				local.rv = url.format;
			}
		} else if ((StructKeyExists(request, "cgi") && StructKeyExists(request.cgi, "http_accept"))){
			local.httpAccept = request.cgi.http_accept;
			local.formats = $get("formats");
			for (local.item in local.formats) {
				if (FindNoCase(local.formats[local.item], local.httpAccept)) {
					local.rv = local.item;
					break;
				}
			}
		}

		return local.rv;
	}

}
