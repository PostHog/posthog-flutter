---
"posthog_flutter": patch
---

Send requests without tracing headers when the user is opted out or the IDs aren't read within 100 ms, and stop sending each ID twice on web when posthog-js's `tracing_headers` option covers the host.
