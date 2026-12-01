/**
 * Error-email throttling (#4694 Part 1). The approved defaults are unlimited:
 * with both caps 0 the send path must behave exactly as it did before this
 * feature existed (no state, every configured email sent). The rest of the
 * suite drives the OnErrorEventDouble's recording $mail() — no SMTP.
 */
component extends="wheels.WheelsTest" {

	function run() {

		describe("error email throttling (##4694)", () => {

			beforeEach(() => {
				variables.saved = {};
				for (var key in [
					"sendEmailOnError",
					"errorEmailAddress",
					"errorEmailToAddress",
					"errorEmailFromAddress",
					"errorEmailRateLimit",
					"errorEmailRateWindowMinutes",
					"errorEmailGlobalRateLimit",
					"showErrorInformation"
				]) {
					variables.saved[key] = StructKeyExists(application.wheels, key) ? application.wheels[key] : "";
				}
				StructDelete(application.wheels, "errorEmailThrottle");
				StructDelete(application.wheels, "$errorEmailThrottleSettingsWarned");
				StructDelete(application.wheels, "$errorEmailThrottleLockWarned");
				application.wheels.sendEmailOnError = true;
				application.wheels.errorEmailAddress = "ops@example.com";
				application.wheels.errorEmailToAddress = "";
				application.wheels.errorEmailFromAddress = "";
				application.wheels.errorEmailRateLimit = 0;
				application.wheels.errorEmailRateWindowMinutes = 15;
				application.wheels.errorEmailGlobalRateLimit = 0;
			});

			afterEach(() => {
				for (var key in variables.saved) {
					application.wheels[key] = variables.saved[key];
				}
				StructDelete(application.wheels, "errorEmailThrottle");
				StructDelete(application.wheels, "$errorEmailThrottleSettingsWarned");
				StructDelete(application.wheels, "$errorEmailThrottleLockWarned");
			});

			it("sends every configured email and creates no state when both caps are 0", () => {
				var em = mailer();
				for (var i = 1; i <= 5; i++) {
					em.$runOnErrorSendEmail(sampleException());
				}
				expect(em.mailCalls).toBe(5);
				expect(StructKeyExists(application.wheels, "errorEmailThrottle")).toBeFalse(
					"the default must not create throttle state"
				);
			});

			it("caps one fingerprint and still lets a different fingerprint through", () => {
				application.wheels.errorEmailRateLimit = 2;
				var em = mailer();
				for (var i = 1; i <= 4; i++) {
					em.$runOnErrorSendEmail(sampleException());
				}
				expect(em.mailCalls).toBe(2);
				em.$runOnErrorSendEmail(sampleException(message = "a different failure"));
				expect(em.mailCalls).toBe(3, "a different fingerprint must not be suppressed by this one");
			});

			it("caps globally across distinct fingerprints", () => {
				application.wheels.errorEmailGlobalRateLimit = 2;
				var em = mailer();
				em.$runOnErrorSendEmail(sampleException(message = "first"));
				em.$runOnErrorSendEmail(sampleException(message = "second"));
				em.$runOnErrorSendEmail(sampleException(message = "third"));
				expect(em.mailCalls).toBe(2);
				expireWindows();
				em.$runOnErrorSendEmail(sampleException(message = "fourth"));
				expect(em.mailCalls).toBe(3, "the next window must allow an email");
				expect(em.mailArgs[3].tagContent).toInclude("error email(s) were suppressed");
			});

			it("resets the count when the window rolls and summarises the suppressions", () => {
				application.wheels.errorEmailRateLimit = 1;
				var em = mailer();
				em.$runOnErrorSendEmail(sampleException());
				em.$runOnErrorSendEmail(sampleException());
				em.$runOnErrorSendEmail(sampleException());
				expect(em.mailCalls).toBe(1);
				expect(em.mailArgs[1].tagContent).notToInclude("were suppressed");
				expireWindows();
				em.$runOnErrorSendEmail(sampleException());
				expect(em.mailCalls).toBe(2);
				expect(em.mailArgs[2].tagContent).toInclude("2 occurrence(s) of this error");
				expect(em.mailArgs[2].tagContent).toInclude("15 minute(s)");
				var state = application.wheels.errorEmailThrottle;
				expect(state.global.suppressed).toBe(0, "the summary resets the suppressed counts");
			});

			it("summarises the global count when only the global cap fired", () => {
				application.wheels.errorEmailGlobalRateLimit = 1;
				var em = mailer();
				em.$runOnErrorSendEmail(sampleException(message = "one"));
				em.$runOnErrorSendEmail(sampleException(message = "two"));
				expect(em.mailCalls).toBe(1);
				expireWindows();
				em.$runOnErrorSendEmail(sampleException(message = "three"));
				expect(em.mailCalls).toBe(2);
				expect(em.mailArgs[2].tagContent).toInclude("1 error email(s) were suppressed");
			});

			it("keeps fingerprints isolated by root cause and application frame, with defensive tagContext handling", () => {
				var g = mailer();
				var a = g.$errorEmailFingerprint(sampleException());
				var b = g.$errorEmailFingerprint(sampleException(message = "different message"));
				expect(a).notToBe(b);

				var sameMessageOtherFrame = sampleException(template = "/app/controllers/Other.cfc", line = 12);
				expect(g.$errorEmailFingerprint(sampleException())).notToBe(g.$errorEmailFingerprint(sameMessageOtherFrame));

				var noContext = sampleException();
				StructDelete(noContext.rootCause, "tagContext");
				expect(g.$errorEmailFingerprint(noContext)).toBe(g.$errorEmailFingerprint(noContext));

				var lucreStyle = sampleException();
				lucreStyle.rootCause.tagContext = [{file = "/app/controllers/Posts.cfc", line = 42}];
				var adobeStyle = sampleException();
				adobeStyle.rootCause.tagContext = [{template = "/app/controllers/Posts.cfc", line = 42}];
				expect(g.$errorEmailFingerprint(lucreStyle)).toBe(g.$errorEmailFingerprint(adobeStyle));
			});

			it("skips framework frames and hashes the first application frame", () => {
				var g = mailer();
				var first = sampleException(
					tagContext = [
						{template = "/vendor/wheels/events/onerror/cfmlerror.cfm", line = 10},
						{template = "/app/controllers/Posts.cfc", line = 42}
					]
				);
				var second = sampleException(
					tagContext = [
						{template = "/vendor/wheels/events/onapplicationstart.cfc", line = 1},
						{template = "/app/controllers/Posts.cfc", line = 42}
					]
				);
				expect(g.$errorEmailFingerprint(first)).toBe(g.$errorEmailFingerprint(second));
			});

			it("does not create state, send mail, or warn twice when no recipient is configured", () => {
				application.wheels.errorEmailAddress = "";
				application.wheels.errorEmailRateLimit = 2;
				var em = mailer();
				em.$runOnErrorSendEmail(sampleException());
				em.$runOnErrorSendEmail(sampleException());
				expect(em.mailCalls).toBe(0);
				expect(StructKeyExists(application.wheels, "errorEmailThrottle")).toBeFalse();
			});

			it("falls back to the defaults for invalid settings instead of throwing", () => {
				var g = mailer();
				expect(g.$errorEmailWholeSettingAllowZero("errorEmailRateLimit", 0, 1000)).toBe(0);
				application.wheels.errorEmailRateLimit = -1;
				expect(g.$errorEmailWholeSettingAllowZero("errorEmailRateLimit", 0, 1000)).toBe(0);
				application.wheels.errorEmailRateLimit = 1.5;
				expect(g.$errorEmailWholeSettingAllowZero("errorEmailRateLimit", 0, 1000)).toBe(0);
				application.wheels.errorEmailRateLimit = "1e3";
				expect(g.$errorEmailWholeSettingAllowZero("errorEmailRateLimit", 0, 1000)).toBe(0);
				application.wheels.errorEmailRateLimit = [3];
				expect(g.$errorEmailWholeSettingAllowZero("errorEmailRateLimit", 0, 1000)).toBe(0);
				application.wheels.errorEmailRateLimit = {value = 3};
				expect(g.$errorEmailWholeSettingAllowZero("errorEmailRateLimit", 0, 1000)).toBe(0);
				application.wheels.errorEmailRateLimit = 1001;
				expect(g.$errorEmailWholeSettingAllowZero("errorEmailRateLimit", 0, 1000)).toBe(0);
				application.wheels.errorEmailRateLimit = 0;
				expect(g.$errorEmailWholeSettingAllowZero("errorEmailRateLimit", 0, 1000)).toBe(0);
			});

			it("does not throw out of the send path when mail throws, and keeps the state consistent", () => {
				application.wheels.errorEmailRateLimit = 1;
				var em = mailer();
				em.mailShouldThrow = true;
				em.$runOnErrorSendEmail(sampleException());
				em.$runOnErrorSendEmail(sampleException());
				expect(em.mailCalls).toBe(1);
				var state = application.wheels.errorEmailThrottle;
				expect(state.global.count).toBe(1, "the failed send still consumes the reservation");
			});

			it("leaves the rendered error path intact", () => {
				application.wheels.showErrorInformation = false;
				application.wheels.errorEmailRateLimit = 1;
				var em = mailer();
				em.$runOnError(exception = sampleException(), eventName = "onError");
				expect(em.mailCalls).toBe(1);
			});

			it("rejects a 0-minute window with a warning instead of silently clamping it", () => {
				var em = mailer();
				// Approved range is 1..1440; 0 is out of range, not "unlimited".
				application.wheels.errorEmailRateWindowMinutes = 0;
				expect(
					em.$errorEmailWholeSetting(
						name = "errorEmailRateWindowMinutes",
						fallback = 15,
						maximum = 1440,
						minimum = 1
					)
				).toBe(15);
				expect(StructKeyExists(application.wheels, "$errorEmailThrottleSettingsWarned")).toBeTrue();
				expect(
					StructKeyExists(application.wheels.$errorEmailThrottleSettingsWarned, "errorEmailRateWindowMinutes")
				).toBeTrue("the invalid window must warn once");

				application.wheels.errorEmailRateWindowMinutes = 1;
				expect(
					em.$errorEmailWholeSetting(
						name = "errorEmailRateWindowMinutes",
						fallback = 15,
						maximum = 1440,
						minimum = 1
					)
				).toBe(1);
				application.wheels.errorEmailRateWindowMinutes = 60;
				expect(
					em.$errorEmailWholeSetting(
						name = "errorEmailRateWindowMinutes",
						fallback = 15,
						maximum = 1440,
						minimum = 1
					)
				).toBe(60);

				// Integration: the reserve path must use the 1..1440 parse, not the
				// allow-zero helper followed by a silent clamp.
				StructDelete(application.wheels, "$errorEmailThrottleSettingsWarned");
				application.wheels.errorEmailRateWindowMinutes = 0;
				application.wheels.errorEmailRateLimit = 1;
				em.$errorEmailThrottleReserve(sampleException());
				expect(StructKeyExists(application.wheels, "$errorEmailThrottleSettingsWarned")).toBeTrue(
					"the reserve path must warn for a 0-minute window"
				);
				expect(
					StructKeyExists(application.wheels.$errorEmailThrottleSettingsWarned, "errorEmailRateWindowMinutes")
				).toBeTrue();
			});

			it("still accepts 0 for the caps (0 = unlimited)", () => {
				var em = mailer();
				application.wheels.errorEmailRateLimit = 0;
				expect(em.$errorEmailWholeSettingAllowZero("errorEmailRateLimit", 0, 1000)).toBe(0);
				application.wheels.errorEmailGlobalRateLimit = 0;
				expect(em.$errorEmailWholeSettingAllowZero("errorEmailGlobalRateLimit", 0, 10000)).toBe(0);
			});

			it("warns once, not per failure, when the throttle lock is unavailable", () => {
				var em = mailer();
				// Count the warnings, not just the flag: a regression that keeps the
				// flag set but drops the early return would log per failure and must
				// fail here. The seam is $errorEmailThrottleLogWarning.
				prepareMock(em);
				em.$("$errorEmailThrottleLogWarning");
				expect(StructKeyExists(application.wheels, "$errorEmailThrottleLockWarned")).toBeFalse();
				em.$warnErrorEmailThrottleLockFailure();
				em.$warnErrorEmailThrottleLockFailure();
				em.$warnErrorEmailThrottleLockFailure();
				expect(em.$count("$errorEmailThrottleLogWarning")).toBe(
					1,
					"the lock warning must be written once per application, not once per failure"
				);
				expect(StructKeyExists(application.wheels, "$errorEmailThrottleLockWarned")).toBeTrue();
			});

		});

	}

	private any function mailer() {
		return new wheels.tests._assets.events.OnErrorEventDouble();
	}

	private struct function sampleException(
		string message = "Something went wrong",
		string template = "/app/controllers/Posts.cfc",
		numeric line = 42,
		array tagContext = []
	) {
		var frames = ArrayLen(arguments.tagContext) ? arguments.tagContext : [{template = arguments.template, line = arguments.line}];
		return {
			type = "Application",
			message = arguments.message,
			rootCause = {
				type = "Wheels.TestError",
				message = arguments.message,
				tagContext = frames
			},
			tagContext = frames
		};
	}

	private void function expireWindows() {
		if (!StructKeyExists(application.wheels, "errorEmailThrottle")) {
			return;
		}
		var state = application.wheels.errorEmailThrottle;
		state.global.windowStart = DateAdd("n", -30, Now());
		for (var key in state.fingerprints) {
			state.fingerprints[key].windowStart = DateAdd("n", -30, Now());
		}
	}

}
