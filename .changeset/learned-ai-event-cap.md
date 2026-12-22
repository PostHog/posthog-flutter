---
"posthog_flutter": minor
---

On Windows and Linux, `captureAi` learns the AI event cap of your project from PostHog and applies it, raising or lowering the old fixed 8 MiB limit. An AI event over the limit, or one PostHog refuses for its size, is sent once without its content (`$ai_input`, `$ai_output`, `$ai_output_choices`, `$ai_input_state`, `$ai_output_state`, `$ai_tools`) instead of being dropped. `captureAiMaxEventBytes` is the most serialized properties you want to send, which PostHog may lower. The learned cap is kept per project token between runs. `captureAiMaxEventBytes` now caps the serialized properties and the SDK allows 64 KiB more for the rest of the event, where it used to limit the whole event: a small value lets up to 64 KiB more through.
