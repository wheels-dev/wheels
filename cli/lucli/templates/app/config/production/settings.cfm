<cfscript>
// Settings for the "production" environment only. They run after
// config/settings.cfm, so a value set here overrides the shared one.
// Only name the keys this environment changes.
//
// Error emails (sendEmailOnError is on in production) go only to an address
// you configure; with none set, no error email is sent. Example:
// set(errorEmailAddress = "ops@example.com");
// Optional error-email throttling (caps default to 0 = unlimited):
// set(errorEmailRateLimit = 3);           // per error fingerprint, per window
// set(errorEmailGlobalRateLimit = 30);    // all error emails, per window
// set(errorEmailRateWindowMinutes = 15);  // fixed window, 1..1440
</cfscript>
