## Next

## 6.8.0

### Minor Changes

- cc065fb: Add opt-in network request and response header and body capture with `captureNetworkHeaders`, `captureNetworkBodies`, and `maskCapturedNetworkRequest` for mobile session replay. While body capture is on, a response that the app does not read, close or abort is not recorded. Android now waits for remote config before recording network timing, matching iOS. Network recording now skips WebSocket handshakes (see the limits in the `PostHogHttpOverrides` docs), URLs that are not `http` or `https`, and PostHog's own ingestion requests, and it drops requests that started before a replay stop, `reset()`, `optOut()` or `close()`. Calling `setup()` again also drops adapter requests in flight and any record that still waits to be processed or sent, and it can drop requests that start before it completes. On iOS, a network request alone no longer ends an expired session: after 30 idle minutes or 24 hours, requests stay in the previous session until the next touch, event or frame. `posthog_flutter` now requires posthog-ios 4.8.0 and posthog-android 4.7.1 or later, and `posthog_http` now requires `http >=1.5.0`. An app with an older locked `http` has to name it in the upgrade: `flutter pub upgrade posthog_flutter posthog_http http`. That can move `http` to 1.6.0 or later, which no longer adds `; charset=utf-8` to `application/json` bodies. With `http` older than 1.7.0, `PostHogHttpClient` leaves out the response body after a redirect to a relative URL.
- cc065fb: **Breaking:** Add the optional `requestHeaders`, `responseHeaders`, `requestBody`, and `responseBody` parameters to `captureNetworkRequest` on `Posthog` and `PosthogFlutterPlatformInterface`. A class that overrides it, such as a test fake, must add them. Calls to it do not change.

## 6.7.1

### Patch Changes

- c00dfe0: Start the native screen detector at setup whenever `captureNativeScreens` is on, including when `sessionReplay` is off. Calling `startSessionRecording()` later in the same launch now records native screens that cover Flutter. Before, they weren't recorded until a launch that started with `sessionReplay` on.

## 6.7.0

### Minor Changes

- 2990c13: On Windows and Linux, `captureAi` learns the AI event cap of your project from PostHog and applies it, raising or lowering the old fixed 8 MiB limit. An AI event over the limit, or one PostHog refuses for its size, is sent once without its content (`$ai_input`, `$ai_output`, `$ai_output_choices`, `$ai_input_state`, `$ai_output_state`, `$ai_tools`) instead of being dropped. `captureAiMaxEventBytes` is the most serialized properties you want to send, which PostHog may lower. The learned cap is kept per project token between runs. `captureAiMaxEventBytes` now caps the serialized properties and the SDK allows 64 KiB more for the rest of the event, where it used to limit the whole event: a small value lets up to 64 KiB more through.

## 6.6.2

### Patch Changes

- 411b011: Send requests without tracing headers when the user is opted out or the IDs aren't read within 100 ms, and stop sending each ID twice on web when posthog-js's `tracing_headers` option covers the host.

## 6.6.1

### Patch Changes

- 5defd4c: On Android, iOS, and macOS, tracing headers now read the distinct ID and session ID in one native call instead of two.
- 43eeb9f: Fix session replay leaving the overlay of an `OverlayPortal` unmasked when the portal itself sits off screen, such as in a list item just outside the visible part of a list or inside an `Offstage`.

## 6.6.0

### Minor Changes

- 1c9d879: Set up the native SDK from the Android manifest when the app process starts, and let iOS apps call `PosthogFlutterPlugin.initPlugin()` from `didFinishLaunchingWithOptions`, so App Functions and App Intents that run without a Flutter engine are captured. Android apps with manifest auto-init now set up the SDK on every main-process start, including background starts, which can send `Application Installed` or `Application Updated`, start a session, load remote config and feature flags, and register a push token; remove `com.posthog.flutter.PostHogFlutterInitializer` from the manifest with `tools:node="remove"` to opt out. Requires posthog-ios 4.6.0 and posthog-android 4.4.0 or later.
- 20af0de: Add `PostHogConfig.tracingHeaders`, which sends `X-POSTHOG-DISTINCT-ID` and `X-POSTHOG-SESSION-ID` headers on requests to the hosts you list. For HTTP clients the adapters don't cover, use `Posthog().getTracingHeaders()`.

### Patch Changes

- 1c9d879: Apply Android `PosthogFlutterPlugin.addBeforeSend` hooks added after the SDK is set up.

## 6.5.1

### Patch Changes

- 10f0a53: Show a survey's open choice label as written, so existing open choices lose the colon that was always added ("Other:" now shows as "Other"); to keep it, add the colon to the choice text

## 6.5.0

### Minor Changes

- 88b5165: Add session replay network recording support: `captureNetworkTelemetry` and `Posthog().captureNetworkRequest()`.

## 6.4.1

### Patch Changes

- efc098e: Fix session replay leaving an `Ink` image unmasked when its list item sits just outside the visible part of a list, where the image can paint past the list's edge.

## 6.4.0

### Minor Changes

- eac540d: Optional open text, rating, single choice and multiple choice survey questions now show a separate Skip button below Submit, and Submit stays disabled until the question is answered. Skip records no answer for every question type and discards any answer already entered. Optional questions that submit automatically also show Skip. The Skip label comes from the survey's `skipButtonText` appearance setting and defaults to "Skip".

### Patch Changes

- eac540d: Surveys rendered natively on iOS and Android now pass the `skipButtonText` appearance field to Flutter, so a custom or translated Skip label set in PostHog is used. Requires posthog-ios 4.3.0 and posthog-android 4.2.8 or later.

## 6.3.1

### Patch Changes

- 9d8ea9f: Session replay now masks images painted through a decoration (`Container`, `DecoratedBox`, `CircleAvatar`, `Ink.image`, `Table` rows, `DecoratedSliver`) when `maskAllImages` is on. The mask covers the whole decorated widget, so a screen with a background decoration image is masked in full, and a `PostHogUnmaskWidget` inside it does not reveal its region: wrap the decorated widget itself to reveal it.

## 6.3.0

### Minor Changes

- 63f0bbc: Honor the session replay masking that the project settings send for mobile. A server value of `true` turns on masking for text and images in Flutter content. A local value of `true` is never turned off. Requires posthog-ios 4.2.0 and posthog-android 4.2.0.

## 6.2.0

### Minor Changes

- 22e6f33: Surveys on iOS now follow `appearance.position`. PostHog's default position is bottom right, so default surveys on iOS show as a bottom-right card where they used to open a full-width bottom sheet. To keep the bottom sheet, set the survey position to Bottom center. Android keeps showing the bottom sheet until posthog-android passes the position through.

## 6.1.1

### Patch Changes

- be0c3fb: Keep identifying while opted out on Windows and Linux: `identify()` now updates the distinct id, the person properties used for flag evaluation and reloads feature flags, and only leaves out the `$identify`/`$set` event. The dropped event is no longer remembered as sent, so the same properties are still captured after `optIn()`. iOS, macOS and Android already behaved this way.

## 6.1.0

### Minor Changes

- 0d36d48: Support session replay v2 trigger groups through the native SDKs by raising the native floors to posthog-android 4.1.0 and posthog-ios 4.1.0

## 6.0.2

### Patch Changes

- cb84087: Fix session replay capturing screenshots while the app is not in the foreground, which could crash Impeller on Android when the app moves to the background.

## 6.0.1

### Patch Changes

- 05fffe3: Android: fix session replay crashing the app with `IllegalArgumentException: Window doesn't have a backing surface!` when the app goes to the background while it captures revealed platform views. A frame with several revealed views captures each one from the previous one's callback, where the exception thrown by `PixelCopy.request` went uncaught on the main thread. A view whose copy throws now comes back empty, which the Dart side already handles like any view it could not capture.

## 6.0.0

### Major Changes

- d15fd6a: - **Breaking:** bump the minimum iOS deployment target from 13.0 to 15.0 and macOS from 10.15 to 12.0. See the [migration guide](https://github.com/PostHog/posthog-flutter/blob/main/posthog_flutter/MIGRATION.md)
  - **Breaking:** require the Flutter SDK 3.41 or later on every platform, including Android-only apps
  - **Breaking:** remove CocoaPods support on iOS and macOS. Install through Swift Package Manager, which needs the Flutter SDK 3.41 or later, or 3.50 or later for add-to-app modules
  - **Breaking:** adopt `posthog-ios` 4.x.x, which requires Xcode 26
  - **Breaking:** adopt `posthog-android` 4.x.x
  - Fail the Android build instead of crashing at runtime when another dependency would raise `posthog-android` past 4.x.x
  - **Breaking:** remove `PostHogConfig.apiKey` and the `com.posthog.posthog.API_KEY` manifest and Info.plist key. Use `projectToken` and `com.posthog.posthog.PROJECT_TOKEN`
  - **Breaking:** remove `Posthog().enable()` and `Posthog().disable()`, and rename `enable()` and `disable()` to `optIn()` and `optOut()` on `PosthogFlutterPlatformInterface`, `PosthogFlutterIO` and `PosthogFlutterWeb`. Use `optIn()` and `optOut()`
  - **Breaking:** add `options` to `capture`, `screen`, `identify`, `setPersonProperties`, `alias`, `group` and `captureException`, and `defaultValue` to `isFeatureEnabled()`, add `captureAi()`, `setAppLanguage()`, `registerOptions()` and `unregisterOptions()`, and remove `getFeatureFlagPayload()` on `PosthogFlutterPlatformInterface`. Update subclasses and test fakes
  - **Breaking:** remove `PostHogConfig.sendFeatureFlagEvents`. Use `sendFeatureFlagEvent`
  - **Breaking:** remove `Posthog().getFeatureFlagPayload()`. Use `getFeatureFlagResult(key, sendFeatureFlagEvent: false)` and read `payload`
  - **Breaking:** remove the `PostHogSessionReplayConfig.debouncerDelay` setter. Use `throttleDelay`
  - **Breaking:** remove `PostHogDataMode.cellular`. Use `PostHogDataMode.any`
  - **Breaking:** remove `toMap()` from the config classes and `PostHogFeatureFlagResult.fromMap()` from the public API
  - **Breaking:** send events to capture v1 (`/i/v1/analytics/events`) instead of `/batch/` on iOS, macOS, Android, Windows and Linux. Update your reverse proxy first. See the [iOS](https://github.com/PostHog/posthog-ios/blob/4.0.0/MIGRATION.md#prepare-your-proxy) and [Android](https://github.com/PostHog/posthog-android/blob/android-v4.0.0/MIGRATION.md#prepare-your-proxy) migration guides
  - **Breaking:** drop the batch on a redirect on Windows and Linux, following only same-origin 307 and 308 redirects, and cap a `Retry-After` wait at 30 seconds
  - **Breaking:** write events to disk only when the returned future completes on Windows and Linux, so an unawaited call can be lost on a crash or `exit()`. Await the call or `Posthog().close()` before `exit()`
  - **Breaking:** apply SDK properties, then registered properties, then event properties on iOS, macOS, Android, Windows and Linux, so your value wins for that event, and run `beforeSend` after that merge
  - **Breaking:** fill `$lib` and `$lib_version` as a pair after your properties on iOS, macOS, Android, Windows and Linux, so a `$lib` you pass without `$lib_version` is sent without one and a `$lib_version` without `$lib` is replaced
  - **Breaking:** send person processing as the `process_person_profile: false` option on Windows and Linux, only while it's off, instead of a `$process_person_profile` property on every event
  - Ignore a registered `$process_person_profile` or `process_person_profile` option on `$identify`, `$create_alias`, `$merge_dangerously`, `$groupidentify`, `$set` and `$set_once` on Windows and Linux, as the native SDKs do, so a registered `false` doesn't stop identifying users
  - **Breaking:** make `beforeSend` and `logsConfig.beforeSend` callbacks synchronous. Load what they need ahead of time instead of using `await`
  - **Breaking:** pass `beforeSend` callbacks the event the native SDK built on iOS, macOS and Android, with its system and registered properties, and make their changes final
  - **Breaking:** move a `$set` or `$set_once` map passed in `properties` to `PostHogEvent.userProperties` and `userPropertiesSetOnce` before `beforeSend` runs on Windows and Linux, as on iOS, macOS and Android. Read them there instead of from `event.properties`
  - **Breaking:** decide person processing before `beforeSend` runs on iOS, macOS, Android, Windows and Linux. A callback that removes `$set` no longer prevents a person profile, and a callback that adds `$set` to an anonymous event must also set the `process_person_profile: true` option
  - **Breaking:** remove `PostHogConfig.onFeatureFlags`. Call `Posthog().onFeatureFlags((loaded) { ... })` before `setup()` instead, which also covers the first load and returns a `PostHogFeatureFlagsSubscription` you can `unsubscribe()`
  - **Breaking:** return the reloaded flags from `reloadFeatureFlags()` as a `Future<PostHogFeatureFlagsLoaded>`
  - **Breaking:** rename `getFeatureFlagResult(sendEvent:)` to `getFeatureFlagResult(sendFeatureFlagEvent:)`
  - **Breaking:** change `getFeatureFlagResult()` to follow `PostHogConfig.sendFeatureFlagEvent` on iOS, macOS, Android, Windows and Linux when `sendFeatureFlagEvent` is omitted. Pass `sendFeatureFlagEvent: true` to keep capturing `$feature_flag_called`
  - **Breaking:** return `null` instead of the raw string for a malformed (such as a plain-text `hello`), empty or whitespace-only `getFeatureFlagResult()` payload on iOS, macOS and Android, and for a JSON `null` payload on Android
  - **Breaking:** treat a feature flag whose variant is an empty string as disabled in `isFeatureEnabled()`, with or without `defaultValue`, `getFeatureFlagResult().enabled`, `onFeatureFlags` listeners and `$active_feature_flags` on iOS, macOS, Android, Windows and Linux, as on web
  - **Breaking:** keep string payloads passed to `PostHogBootstrapConfig.featureFlagPayloads`, such as `"123"`, as strings on iOS and macOS instead of decoding them to numbers or booleans
  - **Breaking:** change `$locale` to the device's language with its region, such as `de-CH` instead of `de`, on iOS, macOS, Windows and Linux, follow a language picked for the app in Settings on iOS and macOS, and stop it following a per-app language on Android. Update filters that match it
  - **Breaking:** pause sending on iOS and macOS while cellular data is off for the app, and delete events a `posthog-ios` 2.x.x SDK left on disk instead of sending them
  - **Breaking:** leave out `$feature_flag_response` on `$feature_flag_called` for a missing flag on iOS, macOS and Android, instead of `null`, `""` or `false`. Filter on `is not set`
  - **Breaking:** leave out `null` values inside nested maps on iOS and macOS instead of sending `null`, and keep `null` list elements in place on Android instead of removing them
  - **Breaking:** stop sending the legacy `version` and `build` properties on `Application Installed`, `Application Updated` and `Application Opened` on iOS and macOS. Use `$app_version` and `$app_build`
  - Add an `options` parameter to `capture`, `screen`, `identify`, `setPersonProperties`, `alias`, `group` and `captureException`, and `PostHogEvent.options` for `beforeSend` callbacks
  - Add `registerOptions()` and `unregisterOptions()` to send capture options with every event, under each event's own options. On web, known options are registered as their legacy properties
  - Add `PostHogEvent.uuid`, `distinctId` and `timestamp`, set before `beforeSend` runs on every platform except web. A callback can change the distinct ID and timestamp, and the event keeps its uuid
  - Add `PosthogFlutterPlugin.addBeforeSend` in Swift and Kotlin to filter or edit events the native SDK captures itself, such as crashes, app lifecycle and `$feature_flag_called` events
  - Add `captureAi` for AI observability events, a no-op that returns `null` on web
  - Add `PostHogConfig.captureAiCompression`, `captureAiMaxQueueSize`, `captureAiTimeout` and `captureAiMaxEventBytes`
  - Add the `$app_language` property, reported by `PosthogObserver` from the locale `MaterialApp` resolved, and `setAppLanguage()` to set it yourself (not on web yet)
  - Add a `defaultValue` option to `isFeatureEnabled()`, returned when the flag has no value
  - Declare Android `minSdkVersion` 23 to match `posthog-android`
  - Skip `setup()` with one log line when `projectToken` is a personal API key (`phx_`), so the key is never sent
  - Skip SDK calls with a warning instead of throwing when they run before the Flutter binding is initialized on iOS, macOS and Android
  - Keep a `reset()`, `identify()` or `optOut()` made right after an un-awaited `captureFeatureView()` or `captureFeatureInteraction()` from applying to that event first, and on Windows and Linux stop dropping an un-awaited `capture()`, `screen()` or `captureException()` event when one follows
  - Run a `beforeSend` callback that renames a screen or exception event once, and keep its `userProperties`
  - Keep `userProperties` and `userPropertiesSetOnce` that a `beforeSend` callback sets on a screen or exception event on web
  - Send an event as its original user when a `beforeSend` callback calls `reset()` or `identify()` on Windows and Linux, instead of dropping it, and on web, instead of sending it as the new user
  - Attach `$exception_steps` before `beforeSend` runs on Windows and Linux so callbacks can read or remove them. Steps recorded while a callback runs, or an event a callback renames to `$exception`, no longer get them
  - Retry a 404 on Windows and Linux so events stay queued, printing one warning, also without `debug`, until your reverse proxy serves the new path
  - Apply a `$process_person_profile` property or `process_person_profile` option passed with an event to that event on Windows and Linux
  - Replace lone UTF-16 surrogates with U+FFFD on Windows and Linux, in event names, ids, properties and options, and in the person and group properties sent for feature flags, so one such event no longer loses its whole batch
  - Back off failed sends on Windows and Linux from 1 second up to 30 seconds with ±25% jitter, instead of resending within the flush, treating `Retry-After` as a floor
  - Drop a batch whose 2xx response has no readable per-event results on Windows and Linux instead of counting it as delivered, without resending it
  - Log one line per batch that lost events on Windows and Linux, with the endpoint, count and reasons, also for a terminal status, and count a `limited` result as delivered
  - Stop printing capture's response body in flush error logs on Windows and Linux, and log how many repeated-uuid copies capture dropped
  - Run queued event encoding, file work and request compression on a background isolate on Windows and Linux so they no longer drop frames

## 5.61.3

### Patch Changes

- 380f6ff: Remove `$sdk_debug_session_start` and `$sdk_debug_current_session_duration` from Windows and Linux events, which have no session replay.

## 5.61.2

### Patch Changes

- 34144cb: Only attach `$sdk_debug_pending_queue_size` to Windows and Linux events once the event queue reaches `flushAt`, so healthy queues no longer add it to every event

## 5.61.1

### Patch Changes

- ddaf3ab: Fix the false "plugins that apply Kotlin Gradle Plugin (KGP)" warning that Flutter 3.44+ printed for `posthog_flutter` on every AGP 9 build, even though the plugin applies KGP only when built-in Kotlin is off.

## 5.61.0

### Minor Changes

- bef8702: Add the `disableGeoIp` config so an app can opt out of server-side GeoIP enrichment. When enabled, events carry `$geoip_disable: true` and feature flag requests send `geoip_disable: true`, so the server doesn't infer the user's location from their IP address. Android requires posthog-android 3.77.0 or later. Flutter web doesn't apply it; set `$geoip_disable` in your posthog-js `before_send` instead.

## 5.60.3

### Patch Changes

- b7c9e50: Fix failed feature flag values and payloads on Windows and Linux, preserve successful cached values on errored refreshes, and report failed reads as evaluation failures.

## 5.60.2

### Patch Changes

- 7796ebf: Let web `beforeSend` redact `$current_url`, `$host`, and `$pathname`. Those properties are attached before the callback. A removed key is sent as null, because posthog-js fills an omitted one back in from `window.location`.

## 5.60.1

### Patch Changes

- 3239e4e: Keep Android surveys working when `setup()` runs more than once in a process, for example after a Flutter hot restart. The plugin now reuses the survey delegate that the native SDK holds, and points it at the engine that is attached, so a survey that appears captures `survey shown`, `survey sent` and `survey dismissed` again, keeps the answer, and counts as seen. A recurring survey no longer comes back on every launch. Release the delegate's channel when its engine detaches, and discard the delegate when the SDK closes. Preserve unfinished answers across engine detach/reattach and Flutter hot restart without recording a dismissal.

## 5.60.0

### Minor Changes

- 96e5209: Add `PostHogConfig.featureFlagRequestMaxRetries` to set how many times a failed `/flags` request is retried on iOS, Android, macOS, Windows, and Linux

## 5.59.0

### Minor Changes

- 9214ace: **Breaking:** Change `PostHogSessionReplayConfig.screenshotScale` from `double` to `double?` with a `null` default, so native screens recorded with `captureNativeScreens` on Android pick up posthog-android's one-pixel-per-dp default instead of physical resolution. Flutter screens still capture at one pixel per logical pixel. Set `screenshotScale = 1.0` to keep native screens at physical resolution. Code that reads the value into a `double` needs a null check.

## 5.58.4

### Patch Changes

- 2dd8d8d: Raise the Android SDK minimum to 3.75.0 to support Firebase Installation ID (FID) push registration when `firebase_messaging_installation_id_enabled` is enabled. With `firebase_messaging` 17+, forward `onRegistered` to the existing `registerPushNotificationToken` method; explicit Android registrations refresh the subscription even when the FID is unchanged. iOS continues to use APNs by default.

## 5.58.3

### Patch Changes

- 5b85326: Fix session replay after `optIn()` continuing the session that was active while opted out, and raise the minimum PostHog iOS SDK to 3.92.3.

## 5.58.2

### Patch Changes

- ce069ea: Keep events in call order on every platform except Windows and Linux while an async `beforeSend` runs. A `reset()`, `identify()`, `alias()`, `register()`, `group()`, `optIn()` or `optOut()` made after an un-awaited `capture()`, `screen()` or `captureException()` now applies after that event, so the event goes out with the user, super properties, groups and consent it was captured under, as in the native SDKs. While a `beforeSend` callback runs, later PostHog calls (getters included) wait for it; one that runs longer than 10 seconds stops holding them back, and its event is still sent when it finishes, with the user, super properties, groups and consent current by then.

## 5.58.1

### Patch Changes

- 50c2c3e: Mask Android session replay frames while the app window has `FLAG_SECURE` set, instead of recording the secure screen.

## 5.58.0

### Minor Changes

- cabe336: Resolve obfuscated Flutter mobile stack frames with uploaded debug symbols.
- a136696: Add `isolate.addPostHogErrorListener()` and `isolate.removePostHogErrorListener()` to capture uncaught background isolate errors and clean up their listeners, and clarify that `captureIsolateErrors` only monitors the setup isolate.

## 5.57.1

### Patch Changes

- dda207d: Upgrade the Android SDK to 3.72.9, which pulls in OkHttp 4.12.1 to block the compromised eMudhra intermediate certificates.

## 5.57.0

### Minor Changes

- 0db911a: Add `getAllFeatureFlags()` to read every loaded feature flag result without capturing `$feature_flag_called`
- 60bc22b: Add `captureFeatureView()` and `captureFeatureInteraction()` to capture `$feature_view` and `$feature_interaction` events for a feature flag
- 48876f4: Add `PostHogConfig.evaluationContexts` to limit which feature flags are evaluated on iOS, Android, macOS, Windows, and Linux
- cec2fc3: Add an optional `sendFeatureFlagEvent` parameter to `getFeatureFlag()` and `isFeatureEnabled()` to override `PostHogConfig.sendFeatureFlagEvent` per call

## 5.56.2

### Patch Changes

- 94ca664: Omit numeric NaN and infinities from Windows/Linux event object properties and send them as null in arrays instead of strings. Preserve array positions and valid neighboring properties, and budget exception steps using their final wire form.

## 5.56.1

### Patch Changes

- 7fa8179: Stop `PosthogObserver` from registering itself with `WidgetsBinding` and never unregistering, which leaked one observer per navigator, such as each nested auto_route router.

## 5.56.0

### Minor Changes

- 27eada6: Apply the survey appearance `fontFamily` to the built-in survey UI. The font must be bundled with the app; a missing, blank, `inherit`, or unbundled family uses the default font.

## 5.55.0

### Minor Changes

- 3b55de1: Add experimental Windows and Linux support, enabled by default and set up with the same `Posthog().setup(config)` as the other platforms. Existing apps will start tracking on Windows and Linux after upgrading. Set `config.enableWindowsAndLinux = false` before setup to disable the SDK on these platforms without affecting other platforms. Event and screen capture, exception capture (including autocapture of Flutter and Dart errors, and exception steps), identify, alias, groups, super properties, feature flags, bootstrap, opt-out and application lifecycle events work on both. App metadata comes from the executable's `ProductName` and `ProductVersion` on Windows and the bundled `version.json` on Linux. State is stored under `posthog/<project token>` in the application support directory returned by the official Windows/Linux `path_provider` implementations. If the directory is unavailable, state stays in memory and is lost when the SDK closes or the app exits. Events include `$timezone` when the SDK can determine a local IANA time zone; on Windows, this uses the system ICU data on a best-effort basis. Session replay, surveys, logs, push notifications and native crash capture are not supported on Windows and Linux.

## 5.54.0

### Minor Changes

- 53370a9: Wait `surveyPopupDelaySeconds` before showing a survey. A missing, zero, or negative delay still shows it immediately.

## 5.53.0

### Minor Changes

- 0703fbb: Send `$flutter_version` only on the `Application Installed` and `Application Updated` events on iOS, macOS and Android instead of on every event, and stop sending it on web

## 5.52.0

### Minor Changes

- e8398cc: Add `$flutter_version` (for example `3.32.0`) to events captured through `capture`, `screen` and `captureException`, including the event `beforeSend` receives. Requires apps built with Flutter 3.32 or later; it's omitted on older Flutter versions and on events the native iOS/Android SDKs or posthog-js capture on their own, such as lifecycle events.

## 5.51.1

### Patch Changes

- 6ec313e: Stop Flutter session replay when `optOut()` opts the user out, and start a new recording on `optIn()` if a recording was actually stopped.

## 5.51.0

### Minor Changes

- 1d90e6e: - Add `Posthog().optIn()` and `Posthog().optOut()`, and deprecate `enable()` and `disable()`
  - Add `PostHogConfig.sendFeatureFlagEvent`, and deprecate `sendFeatureFlagEvents`

## 5.50.15

### Patch Changes

- 033c2ce: Stop exporting `PostHogWidgetState` and `PostHogMaskWidgetState`, which are internal to `PostHogWidget` and `PostHogMaskWidget` and have no usable public members

## 5.50.14

### Patch Changes

- e0a5f8f: Deprecate `PostHogDataMode.cellular`, which always behaved like `PostHogDataMode.any`; use `any` instead.

## 5.50.13

### Patch Changes

- b064e83: Show a survey that arrives before `PosthogObserver` has a context once the next navigation happens, instead of dropping it and blocking later surveys.

## 5.50.12

### Patch Changes

- cadba6d: Reapply Dart automatic error-capture hooks when setup is called again with changed flags.

## 5.50.11

### Patch Changes

- 890e432: Parse survey question `id` from native payloads instead of using the question type.

## 5.50.10

### Patch Changes

- 56293ae: Preserve chained error handlers after teardown and prevent duplicate exception captures when error tracking restarts.

## 5.50.9

### Patch Changes

- 66c9257: Stop calling the deprecated `getFeatureFlagPayload` of the PostHog iOS SDK on iOS and macOS, which is removed in its next major version.

## 5.50.8

### Patch Changes

- a5ce763: Correct in-app error tracking configuration examples to use bare Dart package names.
- 2bd9632: Fix session replay keeping the original screen size after the app's window is resized, such as when it rotates or a foldable is folded or unfolded.

## 5.50.7

### Patch Changes

- afc14aa: Let optional open-text and rating survey questions be skipped, and use the question's button label.

## 5.50.6

### Patch Changes

- 99075ad: Close a completed survey immediately when its appearance turns the thank-you screen off.

## 5.50.5

### Patch Changes

- 9b6fb05: Record a skipped optional multiple-choice survey question as no answer instead of an empty list.
- 0ebaae9: Use the screen name argument when properties also contain `$screen_name`.

## 5.50.4

### Patch Changes

- 4d5268d: Retry a session replay snapshot on iOS when it fails to encode, instead of dropping it.

## 5.50.3

### Patch Changes

- 2f164dd: Retry a session replay snapshot when the native channel call fails instead of marking it delivered.

## 5.50.2

### Patch Changes

- 06a40c2: Keep legacy `$set` and `$set_once` person properties when the nested map comes from JSON.

## 5.50.1

### Patch Changes

- a71971e: Run `beforeSend` for `capture`, `screen`, and `captureException` on Flutter web.

## 5.50.0

### Minor Changes

- 9803604: Attach `$app_version` and `$app_build` to web events, read from the `FLUTTER_BUILD_NAME` / `FLUTTER_BUILD_NUMBER` compile-time constants (Flutter 3.47+), so web events carry the running app's version like iOS and Android do.

## 5.49.0

### Minor Changes

- fbe5397: Add the `compression` config (`PostHogCompression.gzip` / `none`) so an app can send request bodies uncompressed, e.g. when a managed network or work profile alters the compressed body in transit.

## 5.48.0

### Minor Changes

- b155321: Support survey partial responses and persistent resume on iOS and Android. Submitted answers and the next question are restored after SDK recreation, while completing or dismissing a survey, or calling reset, clears saved progress. Requires PostHog iOS >= 3.80.0 and Android >= 3.70.0.
  
  Fix skipping optional answers on Android, which could previously fail when the response was null.

## 5.47.0

### Minor Changes

- 36fcf5a: Add `$recording_status` and `$sdk_debug_*` session replay debug properties to captured events via the native SDKs, forward `throttleDelay` to the native replay config, and raise the native floors to posthog-ios 3.80.0 and posthog-android 3.69.0

## 5.46.0

### Minor Changes

- 39bd554: Add `sessionReplayConfig.textMaskPolicy` to mask text at glyph precision instead of all-or-nothing. A policy is a `PostHogTextMask Function(String text, Widget widget)` that decides per text node whether to mask all of it, none of it, only some character ranges, or everything except some ranges — using the node's rendered string, the widget that produced it, or both — so an app can hide amounts and card numbers while the labels around them stay readable. Ships with `PostHogTextMaskPolicies.digits()`, `.redact(RegExp)` and `.reveal(RegExp)`. Applies to `Text`, `RichText`, and non-sensitive text inputs; sensitive inputs, `PostHogMaskWidget`, and `PostHogUnmaskWidget` keep precedence, and the policy fails closed by masking the whole node when it throws or returns a range outside the text.

## 5.45.0

### Minor Changes

- 7f660c8: Support automatic submission for survey ratings and single-choice questions without an open choice when skipSubmitButton is enabled. Requires PostHog iOS 3.77.0 and Android 3.66.4 or newer.

## 5.44.4

### Patch Changes

- 3cfa388: Document that on iOS `maskAllPlatformViews = false` and `PostHogPlatformViewPrivacy.capture` only reveal WKWebView-backed `UiKitView`s (maps and other native views stay masked), and log in debug builds when the native side declines a platform view capture and the view is masked instead (#593).

## 5.44.3

### Patch Changes

- 8a27e44: Render multiple-choice option labels in the survey text color so they stay readable on dark backgrounds.

## 5.44.2

### Patch Changes

- 2e343e6: Respect configured open-text survey placeholders and leave unset placeholders empty.

## 5.44.1

### Patch Changes

- 5f92452: Honor shuffleOptions in Flutter surveys while keeping Other last and choice order stable while answering.

## 5.44.0

### Minor Changes

- 0552616: Add experimental Android session replay screenshot controls: `screenshotScale` and `screenshotCompressionQuality` for Flutter and native captures, and `screenshotColorMode` for native captures. Scale Flutter captures, masks, and embedded native views together while preserving logical playback dimensions and JPEG encoding.

## 5.43.1

### Patch Changes

- 77c4fe0: Fix a manual `capturePushNotificationOpened()` call double-counting a PostHog notification tap the SDK already captured, using the dedupe added in `posthog-android` 3.65.0 and `posthog-ios` 3.75.0. Update the native SDKs to `posthog-android` 3.65.2 and `posthog-ios` 3.75.2.

## 5.43.0

### Minor Changes

- aa1dea6: Add `PostHogUnmaskWidget` to reveal known-safe Flutter text and images while keeping global masking enabled. Unmasking overrides explicit masks in either nesting order, but sensitive inputs stay masked. Protection covers obscured fields, sensitive keyboard types, and standard autofill hints for personal, contact, address, authentication, and payment data across Material, Cupertino, and direct `EditableText` inputs. Nested unmask regions are subtracted from enclosing masks only when their transforms and clips allow a safe rectangular exclusion. On Flutter web, mounting either wrapper enables canvas masking; declare `canvasCapture.maskRegionsFn: () => null` in `posthog.init`'s `session_recording` configuration to protect frames before the first mount. Native platform views and captured native screens are unaffected.

## 5.42.1

### Patch Changes

- 660270b: Fix `$push_notification_opened` being lost on Android when a notification tap reaches the app before `Posthog().setup()` runs.

## 5.42.0

### Minor Changes

- 66e738c: Add `sessionReplayConfig.maskCustomPaint`, defaulting to `false`, to opt into masking the full bounds of custom-painted widgets independently of text and image masking.
  
  Flutter's `maskAllTexts` and `maskAllImages` inspect the widget tree, not arbitrary canvas drawing. Even with those flags enabled, custom-painted text and images require `maskCustomPaint` or an explicit `PostHogMaskWidget`. The new option stays opt-in because it can also mask non-sensitive Material UI, including tab bars, checkboxes, switches, and progress indicators.
  
  Framework scrollbar-only painters are excluded so desktop scrollable viewports remain visible, while their children are still checked for masks. With `maskCustomPaint` enabled, frames containing painters with unknown bounds, including zero-sized painters, are skipped rather than sent unmasked.

## 5.41.1

### Patch Changes

- 696ab7f: Warn when PostHogWidget mounts before Posthog().setup() on mobile, explaining that session replay requires setup before mounting or remounting the widget after setup.

## 5.41.0

### Minor Changes

- dddc307: Add `sessionReplayConfig.captureTouches` to disable replay touch coordinates during SDK initialization on Android and iOS while keeping masked screenshots. This protects keypad entry whose values can be reconstructed from tap positions. Requires posthog-android 3.64.0 and posthog-ios 3.74.0. Runtime changes are not supported.

## 5.40.1

### Patch Changes

- 3ce8592: Fix session replay masking only the first line of an auto-growing text field (`maxLines: null` or `expands: true`); the mask now covers the field's full height.

## 5.40.0

### Minor Changes

- 00337ab: Capture `$push_notification_opened` on Android for every notification tap, both on a cold launch and while the app is already running. Remove any manual `capturePushNotificationOpened` call wired to `FirebaseMessaging.onMessageOpenedApp` or `getInitialMessage()` — that tap is now captured automatically and the manual call is not deduplicated against it. Requires posthog-android 3.62.0.

### Patch Changes

- 00337ab: Fix `$push_notification_opened` not being captured on iOS when the app is cold-launched from a notification tap. Requires posthog-ios 3.72.0, and your app must set `UNUserNotificationCenter.current().delegate` — without one iOS reports the tap to nobody.
- 00337ab: Change `com.posthog.posthog.CAPTURE_PUSH_NOTIFICATION_OPENED` to also suppress the new iOS cold-start prewarm in apps that do not use `com.posthog.posthog.AUTO_INIT`.

## 5.39.0

### Minor Changes

- d7c51c2: Surveys can now display an optional intro screen before the first question, configured via the new `displayIntroScreen`, `introScreenHeader`, `introScreenDescription`, `introScreenDescriptionContentType`, and `introScreenButtonText` appearance fields. The intro is rendered by the Dart survey UI as the leading mirror of the confirmation message: advancing past it records no response and sends no survey event, while closing the survey from the intro still sends the normal `survey dismissed` event. Requires posthog-ios >= 3.70.0 and posthog-android >= 3.59.0, which forward the new appearance fields over the bridge.

## 5.38.1

### Patch Changes

- e7445f4: Fix session replay painting a clipped map, WebView, or camera preview past its visible edge and over the widgets around it. A platform view's mask now covers only the part an ancestor clip leaves visible, and a revealed one is clipped to the same region, so widgets a platform view used to bury are visible in replays again

## 5.38.0

### Minor Changes

- 0de477b: Add `PostHogSessionReplayConfig.verifyScreenshotMaskAlignment` for Android native screens captured with `captureNativeScreens`. Enabling it can preserve screenshots and mask alignment during pixel-only redraws, including continuously animated content, but performs additional view hierarchy walks. It remains disabled by default.

## 5.37.1

### Patch Changes

- 577c59e: Fix session replay started with `startSessionRecording()` capturing nothing on Android by requiring posthog-android 3.60.7 or newer.

## 5.37.0

### Minor Changes

- 024d690: Add `errorTrackingConfig.captureNativeCrashes` to capture native C/C++ (NDK) crashes on Android. Requires Android 12 (API 31) and exception autocapture enabled in the project's error tracking settings; crashes are captured on the next app launch and symbolicated against `.so` debug symbols uploaded with the PostHog Gradle plugin.

### Patch Changes

- f21daf7: Fix session replay recording the Flutter UI from underneath a native screen when the session changes — `reset()`, or a `close()`/`setup()` pair — while that screen is up.

## 5.36.6

### Patch Changes

- f3ccdee: Drop events when a before-send callback throws.

## 5.36.5

### Patch Changes

- 3be4ded: Fix mobile session replay producing a blank recording after the session changes or the recording restarts — on idle or maximum-duration expiry, `reset()`, `close()`/`setup()`, or `startSessionRecording(resumeCurrent: false)`. The new session now sends its own meta event and is sampled even on a screen that never repaints

## 5.36.4

### Patch Changes

- e07c8e7: Fix a session replay leak where masks could miss moving content. The mask rects are now computed in the same frame as the captured pixels, and a failed mask walk drops the frame instead of shipping an unmasked screenshot.

## 5.36.3

### Patch Changes

- 26d457f: Draw survey close and check icons without requiring the Material Icons font.
- cbb7b59: Show surveys above nested navigator shell chrome and dismiss them through the root navigator.

## 5.36.2

### Patch Changes

- 57d9db3: Handle posthog-js errors raised while capturing exceptions on web.

## 5.36.1

### Patch Changes

- 910de24: Limit CocoaPods source compilation to Swift files when packaging the Darwin plugin.

## 5.36.0

### Minor Changes

- 15ee01b: Expose iOS and Mac Catalyst rage-click autocapture settings through `PostHogConfig.rageClickConfig`. Apps can disable `$rageclick` capture or configure its distance, timeout, and tap-count thresholds.

## 5.35.1

### Patch Changes

- 220598f: Warn in debug builds when `preloadFeatureFlags` or `bootstrap` are set on Flutter web, where they are not applied, and document that `identify`/`group` reload feature flags

## 5.35.0

### Minor Changes

- 2087837: Add push notification support so PostHog Workflows can target Flutter apps: device tokens register automatically on iOS and Android, notification opens are captured as `$push_notification_opened`, and `registerPushNotificationToken`, `unregisterPushNotificationToken`, and `capturePushNotificationOpened` cover the refresh and warm-start paths auto-detection cannot see.

  Both are **enabled by default**. An app that already has push configured (for example via `firebase_messaging`) starts sending its device token to PostHog after this upgrade with no code change. Set `capturePushNotificationSubscriptions: false` or `capturePushNotificationOpened: false` on `PostHogConfig` to opt out. Apps initialized via `com.posthog.posthog.AUTO_INIT` opt out with the `com.posthog.posthog.CAPTURE_PUSH_NOTIFICATION_SUBSCRIPTIONS` / `com.posthog.posthog.CAPTURE_PUSH_NOTIFICATION_OPENED` keys instead (Info.plist on iOS, AndroidManifest `<meta-data>` on Android), since the Dart-side config does not apply once the native SDK is already set up.

  `pushIdentityProvider` is a Dart callback, so it has no Info.plist or manifest equivalent: apps using `com.posthog.posthog.AUTO_INIT` must set it to `false` and call `Posthog().setup()`, otherwise the provider is never installed.

## 5.34.2

### Patch Changes

- 1cb3a7c: Fix session replay masking on iOS and Android ignoring changed `maskAllTexts`/`maskAllImages` flags when `setup()` is called again

## 5.34.1

### Patch Changes

- 3baf48d: Fix web canvas masking discarding an app-provided `maskRegionsFn` — canvases outside the Flutter view now get the app's original callback instead of recording unmasked

## 5.34.0

### Minor Changes

- 0d8b279: Add session replay canvas masking on Flutter web: `maskAllTexts`, `maskAllImages`, `PostHogMaskWidget`, and obscured text fields now apply to the CanvasKit canvas — enable by declaring `session_recording.canvasCapture.maskRegionsFn` in `posthog.init`, or just by mounting a `PostHogMaskWidget` (requires posthog-js 1.408.0+)

### Patch Changes

- 0d8b279: Fix `maskAllTexts: false` still masking `Text` widgets when `maskAllImages` is enabled

## 5.33.4

### Patch Changes

- 69c8859: Clean up Android build warnings.

## 5.33.3

### Patch Changes

- e835d19: Flutter web (WebAssembly): enabling `captureIsolateErrors` no longer crashes the app at startup. The isolate error handler was selected with a `dart.library.html` conditional import, which is false under dart2wasm, so wasm builds compiled the `dart:isolate` implementation and threw `Unsupported operation: RawReceivePort` before `runApp` — a white screen. The import now keys on `dart.library.js_interop` (true for both JS and wasm web builds), and the setup guard also skips isolate wiring on web explicitly. JS web builds and mobile/desktop are unaffected.

## 5.33.2

### Patch Changes

- 771e558: Flutter web: `PostHogWidget` no longer runs the mobile session replay screenshot pipeline. On web, session replay is recorded by posthog-js, and every snapshot this pipeline produced was discarded — but it still walked the whole render tree twice per second (once for `PostHogMaskWidget` wrappers, once more when `maskAllTexts` or `maskAllImages` is on) for as long as the app was open. Web apps that enable `sessionReplay` and mount `PostHogWidget` no longer pay for that. Replay on web is unaffected, and `PostHogWidget` still mounts as before, so it remains safe to keep in a shared widget tree across web and mobile.

## 5.33.1

### Patch Changes

- b9471d4: Session replay: masks every element that matched a masking rule, at any depth. The rect collector only walked two levels of the matched-element tree and dropped any node that had more than one matched child, so with `maskAllTexts`/`maskAllImages` enabled a `PostHogMaskWidget` wrapping several masked children lost its own mask rect, and whatever it wrapped that matched no rule on its own (a decorated container, a chart, a custom-painted avatar) stayed visible in the recording. More of the screen is masked as a result: a `PostHogMaskWidget` now covers its whole subtree, as documented, instead of only the children that matched.

## 5.33.0

### Minor Changes

- 34dde19: Emit Dart error-tracking stack frames in PostHog's canonical bottom-up wire order: `$exception_list[].stacktrace.frames[0]` is now the outermost/entry-point frame and the last frame is the crash site (previously innermost-first). Applies to the primary exception and every cause in the chain. Raise the Android SDK floor to 3.56.0 so native Android exceptions use the same canonical order; Apple-native exceptions already do.

## 5.32.1

### Patch Changes

- bbf20fa: Android: session replay screenshots are decoded, re-encoded, and queued off the main thread. Previously each frame cost the main thread 25-75ms on midrange hardware (up to once per second while recording), a visible per-second hitch during scrolling — iOS already did this work on a background queue.

## 5.32.0

### Minor Changes

- 22dbde4: Session replay can now capture native screens that cover the Flutter app (full-screen paywalls, presented view controllers, native activities). Opt in with `captureNativeScreens = true`: while a native screen is up, capture is handed to the native PostHog SDK so it becomes visible in replay (requires native SDK support). When enabled but the capture cannot be produced, a black placeholder frame is shown for that screen instead. Off by default — with the flag off nothing is captured or blanked, and replay keeps showing the covered Flutter UI as before. Captured native screens honor your app-wide `maskAllTexts`/`maskAllImages` settings; setting them false reveals native text/images too, including native input fields.

  Not captured:

  - Partial-height sheets (Apple Pay, share sheet, `.pageSheet`/`.formSheet` modals)
  - Content rendered by another process (Apple Pay, photo picker) — blank if the surrounding screen is captured
  - Android: anything that is not a full activity in your app's process (Chrome Custom Tabs, Google Pay, dialogs, bottom sheets, permission prompts)
  - iOS: covers without an opaque background (camera previews, image/blur backdrops)

  Screens that are not captured keep the previous behavior: replay keeps showing the covered Flutter UI.

  The flag can also be toggled at runtime. Turning it off takes effect immediately: toggling off right before presenting a sensitive native screen guarantees that screen is not captured. Enable it before presenting a screen you want captured — enabling while a native screen is already up may not capture that screen.

  Requires posthog-ios >= 3.66.0 and posthog-android >= 3.55.0 (resolved automatically by the bundled dependency ranges).

### Patch Changes

- 22dbde4: Android: session replay screenshots are now timestamped with the native SDK's clock instead of the system clock. The two can diverge (the SDK prefers the network-time clock on API 33+), which scrambled the replay timeline — frames appeared at a different time than touch events and native-captured screens.

## 5.31.0

### Minor Changes

- db486b0: Add a `bootstrap` option to `PostHogConfig` for pre-seeding identity and feature flags before the first `/flags` response. Set `config.bootstrap = PostHogBootstrapConfig(...)` before `setup()` so early events carry a caller-controlled distinct ID and flag reads return your values during cold start. The values are forwarded to the native iOS and Android SDKs and mirror the `bootstrap` option in posthog-js. On Flutter web, configure `bootstrap` in your `posthog.init` call instead.

## 5.30.1

### Patch Changes

- d4c7fb8: Require posthog-android 3.54.1 or newer. Earlier 3.x versions performed replay work on every touch (a network-time Binder call, a `MotionEvent` copy, and a replay-executor submission) even when session replay was disabled or sampled out, which could cause ANRs on Android. Projects with a Gradle lockfile or cached dependency resolution could stay pinned to an affected version; the raised floor guarantees the fixed SDK.

## 5.30.0

### Minor Changes

- b851632: Improve error-tracking cause handling: `captureException` now walks an error's cause chain (`AsyncError`, all enumerable `ParallelWaitError` failures, and exceptions exposing a `cause` getter) into multiple `$exception_list` items, outermost-first (wrapper first, root cause last), with a cycle guard and a depth cap of 10.

## 5.29.0

### Minor Changes

- de7b5e8: Platform views are now masked by default in session replay (they now appear as a black box). Use `maskAllPlatformViews = false` to disable masking globally, or wrap individual views in `PostHogPlatformView(privacy: PostHogPlatformViewPrivacy.capture)` to reveal them selectively.

## 5.28.0

### Minor Changes

- 3fe9ab2: Add `addExceptionStep`, recording breadcrumb-style context records that attach to every captured `$exception` as `$exception_steps`, giving the error-tracking UI a timeline of recent activity leading up to each error.

  Steps accumulate in a rolling, byte-bounded buffer owned by the embedded native SDK, so they also survive native fatal crashes and attach to the crash `$exception` reported on the next launch. The buffer rotates only by byte-budget eviction and is not cleared by a capture or an identity change. Configure it on `config.errorTrackingConfig.exceptionSteps` (`enabled`, `maxBytes`).

  ```dart
  Posthog().addExceptionStep('User tapped Checkout', properties: {'screen': 'cart'});
  ```

  Requires `posthog-android` and `posthog-ios` versions that support exception steps. On web, steps are forwarded to posthog-js, and exceptions captured via `captureException` now route through posthog-js's `captureException` (instead of a generic `$exception` capture) so steps and other required metadata attach.

## 5.27.0

### Minor Changes

- 647d48b: Add structured logging. Send logs to PostHog from your Flutter app and see them next to your events and session replays.

  ```dart
  Posthog().logger.info('checkout completed', {'order_id': 'ord_789'});
  Posthog().logger.error('payment failed', {'error_code': 'E001'});

  // Or pick the level at runtime:
  await Posthog().captureLog(body: 'request finished', level: PostHogLogSeverity.warn);
  ```

  Levels: `trace`, `debug`, `info`, `warn`, `error`, `fatal`. Configure service identity, redaction (`beforeSend`), and batching/rate-cap tuning on `config.logsConfig` — all optional, with sensible native defaults. Works on iOS, Android, and web.

  Requires `posthog-android` `3.48.0` or newer.

  See https://posthog.com/docs/logs for details.

## 5.26.0

### Minor Changes

- 4749dd4: Add `setPersonPropertiesForFlags`, `resetPersonPropertiesForFlags`, `setGroupPropertiesForFlags`, and `resetGroupPropertiesForFlags`, bringing the Flutter SDK to parity with the native iOS/Android and JS SDKs.

  These set person/group properties that are sent inline with the next feature flag evaluation request, so flags targeting those properties can be evaluated immediately — without enqueuing a `$set` event or waiting for it to be ingested into the person store. By default they reload feature flags and the returned `Future` completes only after the reload finishes, so the next `getFeatureFlag`/`getFeatureFlagResult` reflects the updated properties. Pass `reloadFeatureFlags: false` to skip the reload.

  ```dart
  await Posthog().setPersonPropertiesForFlags({
    "storefront_country": "US",
    "superwall_demand_score": 88,
  });
  final result = await Posthog().getFeatureFlagResult("my_flag");
  ```

## 5.25.3

### Patch Changes

- 7077816: `reloadFeatureFlags()` now resolves its `Future` only after feature flags have finished loading, instead of returning immediately. `await Posthog().reloadFeatureFlags()` is now reliable, so reading a flag (or starting session recording) right after a reload sees the up-to-date result.

## 5.25.2

### Patch Changes

- 2c0925e: Fix link-type survey questions with no URL silently failing to render on Android. The deserializer now treats a missing link as an empty string instead of throwing on `null`.

## 5.25.1

### Patch Changes

- 06b1569: Skip Flutter SDK setup for blank project tokens before storing config or installing Dart integrations.

## 5.25.0

### Minor Changes

- cfcab97: Support Android builds with AGP 9 built-in Kotlin while preserving compatibility with AGP 8. This release requires Android Gradle Plugin 8.0 or newer.

### Patch Changes

- f9490ed: Raise the minimum `posthog-android` version to 3.44.0 to guarantee session replay minimum recording duration support.

## 5.24.2

### Patch Changes

- 5c60fb5: Reinstall Flutter error autocapture handlers when re-enabling data collection.

## 5.24.1

### Patch Changes

- 0d4ab6e: Prefer projectToken when configuring PostHog on Darwin platforms.

## 5.24.0

### Minor Changes

- 4e3fa7b: Rename apiKey to projectToken with backward-compatible aliases

## 5.23.3

### Patch Changes

- 04535db: Trim surrounding whitespace from API keys and host config before passing them to the native SDKs.

## 5.23.2

### Patch Changes

- e9e94d1: Accept Map args in the web session recording start handler
- b55480e: Avoid retaining raw RGBA bytes for session replay diffing
- 4bbfb38: Reduce session replay frame callback overhead
- 3bc8c50: Cancel in-flight session replay screenshot capture when stopping
- 0bdb58c: Prevent overlapping session replay snapshot captures
- d4dcbbe: Dispose native session replay resources on screenshot errors

## 5.23.1

### Patch Changes

- b4532f5: fix: suppress ghost screen events when app is in background
- ac2b568: chore: bump posthog-ios dependency to 3.50.0 for error tracking GA

## 5.23.0

### Minor Changes

- 5e31246: Enable captureApplicationLifecycleEvents by default and align Android config key name.

  Application lifecycle events (`Application Opened`, `Application Backgrounded`, etc.) are now captured by default. If you don't want these events, you can disable them:

  - **Dart (recommended):** Set `config.captureApplicationLifecycleEvents = false` in your PostHog configuration.
  - **Android (manifest):** Add `<meta-data android:name="com.posthog.posthog.CAPTURE_APPLICATION_LIFECYCLE_EVENTS" android:value="false" />` to your `AndroidManifest.xml`. The legacy key `com.posthog.posthog.TRACK_APPLICATION_LIFECYCLE_EVENTS` is still supported.
  - **iOS/macOS (Info.plist):** Set `com.posthog.posthog.CAPTURE_APPLICATION_LIFECYCLE_EVENTS` to `NO` in your `Info.plist`.

## 5.22.0

### Minor Changes

- ca19677: Add native exception capture support for Apple platforms (iOS, macOS, tvOS)

## 5.21.1

### Patch Changes

- 85d0d6a: fix: PostHogMaskWidget mask appearing at screen origin

## 5.21.0

### Minor Changes

- 81a5883: Web: Override SDK info via \_overrideSDKInfo and set location properties on capture events

### Patch Changes

- 259ef67: Web: Fix dartify cast error in chunk_ids_web.dart for error tracking

## 5.20.0

### Minor Changes

- bba1d83: bump native sdk versions to support survey event property filters

## 5.19.0

### Minor Changes

- 8f6b291: Add Swift Package Manager support for iOS and macOS

## 5.18.0

### Minor Changes

- 12a378f: feat(surveys): support survey schedule 'always' to show every time and survey wait period filtering (seenSurveyWaitPeriodInDays)

## 5.17.1

### Patch Changes

- e4b9224: fix: bump iOS SDK minimum to 3.43.0 to fix feature flags race condition between preload and identify

## 5.17.0

### Minor Changes

- 6d13370: Breaking: Minimum Dart SDK version is now 3.6.0 and minimum Flutter version is now 3.27.0. Migrate to pub workspace structure.

## 5.16.0

### Minor Changes

- e703672: feat: add sampleRate support

## 5.15.3

### Patch Changes

- 541b280: fix: textfield masking and element transform positioning in session replay

## 5.15.2

### Patch Changes

- c7dcd9c: test new release process, again

## 5.15.1

### Patch Changes

- f7801dc: test new release process

## 5.15.0

- fix: add explicit `package:meta/meta.dart` import for `@internal` annotation ([#286](https://github.com/PostHog/posthog-flutter/issues/286))
- feat: add `setPersonProperties` method to set person properties without requiring `identify` ([#284](https://github.com/PostHog/posthog-flutter/pull/284))
- fix: add `filled: false` to survey open-text questions to prevent app theme from overriding survey customization values ([#285](https://github.com/PostHog/posthog-flutter/pull/285))

## 5.14.0

- feat: add manual session recording control APIs ([#256](https://github.com/PostHog/posthog-flutter/pull/256))
  - `startSessionRecording({bool resumeCurrent = true})` Start session recording, optionally starting a new session
  - `stopSessionRecording()` Stop the current session recording
  - `isSessionReplayActive()` Check if session replay is currently active
- feat: add `getFeatureFlagResult` API ([#279](https://github.com/PostHog/posthog-flutter/pull/279))

## 5.13.0

- chore: add support for thumbs up/down surveys ([#257](https://github.com/PostHog/posthog-flutter/pull/257))

- perf: Optimize Screenshot diff check ([#271](https://github.com/PostHog/posthog-flutter/pull/271))

- chore: improve survey color handling ([#233](https://github.com/PostHog/posthog-flutter/pull/233))

- feat: add `beforeSend` callback to `PostHogConfig` for dropping or modifying events before they are sent to PostHog ([#255](https://github.com/PostHog/posthog-flutter/pull/255))
  - **Limitation**:
    - Does NOT intercept native-initiated events such as:
      - Session replay events (`$snapshot`) when `config.sessionReplay` is enabled
      - Application lifecycle events (`Application Opened`, etc.) when `config.captureApplicationLifecycleEvents` is enabled
      - Feature flag events (`$feature_flag_called`) when `config.sendFeatureFlagEvents` is enabled
      - Identity events (`$set`) when `identify` is called
      - Survey events (`survey shown`, etc.) when `config.surveys` is enabled
    - Only user-provided properties are available; system properties (like `$device_type`, `$session_id`) are added by the native SDK at a later stage.
- perf: Optimize mask widget rect collection to O(N) ([#269](https://github.com/PostHog/posthog-flutter/pull/269))

## 5.12.0

- feat: flutter error tracking support for web ([#243](https://github.com/PostHog/posthog-flutter/pull/243))
- feat: add `userProperties` and `userPropertiesSetOnce` parameters to `capture()` method ([#254](https://github.com/PostHog/posthog-flutter/pull/254))

## 5.11.1

- fix: RichText, SelectableText, TextField labels and hints not being masked in session replay ([#251](https://github.com/PostHog/posthog-flutter/pull/251))

## 5.11.0

- chore: update languageVersion and apiVersion from 1.8 to 2.0 on Android to be compatible with Kotlin 2.3 ([#245](https://github.com/PostHog/posthog-flutter/pull/245))

## 5.10.0

- feat: Add `onFeatureFlags` callback to `PostHogConfig` to get notified when feature flags are loaded. Use `Posthog().getFeatureFlag()` or `Posthog().isFeatureEnabled()` within the callback to access fresh flag values. ([#224](https://github.com/PostHog/posthog-flutter/pull/224))

## 5.9.1

- fix: TextFormField widgets were not being masked ([#227](https://github.com/PostHog/posthog-flutter/pull/227))

## 5.9.0

- feat: add autocapture exceptions ([#214](https://github.com/PostHog/posthog-flutter/pull/214))
  - **Limitations**:
    - No Flutter web support
    - No native iOS exception capture
    - No native C/C++ exception capture on Android (Java/Kotlin only)
    - No stacktrace demangling for obfuscated builds ([--obfuscate](https://docs.flutter.dev/deployment/obfuscate) and [--split-debug-info](https://docs.flutter.dev/deployment/obfuscate)) for Dart code and [isMinifyEnabled](https://developer.android.com/topic/performance/app-optimization/enable-app-optimization) for Java/Kotlin code
    - No [source code context](/docs/error-tracking/stack-traces)
    - No background isolate error capture

## 5.8.0

- feat: surveys GA ([#215](https://github.com/PostHog/posthog-flutter/pull/215))
  > Note: Surveys are now enabled by default.

## 5.7.0

- feat: add manual error capture ([#212](https://github.com/PostHog/posthog-flutter/pull/212))
  - **Note**: The following features are not yet supported:
    - Automatic exception capture
    - De-obfuscating stacktraces from obfuscated builds ([--obfuscate](https://docs.flutter.dev/deployment/obfuscate) and [--split-debug-info](https://docs.flutter.dev/deployment/obfuscate))
    - [Source code context](/docs/error-tracking/stack-traces) associated with an exception
    - Flutter web support
  - **BREAKING**: Minimum Dart SDK version bumped to 3.4.0 and Flutter to 3.22.0 (required for `stack_trace` dependency compatibility)

## 5.6.0

- feat: surveys use the new response question id format ([#210](https://github.com/PostHog/posthog-flutter/pull/210))

## 5.5.0

- chore: Android plugin sets compileSdkVersion to flutter.compileSdkVersion instead of hardcoded ([#207](https://github.com/PostHog/posthog-flutter/pull/207))

## 5.4.3

- fix: Android back button wasn't cleaning up the Survey resources ([#205](https://github.com/PostHog/posthog-flutter/pull/205))

## 5.4.2

- fix: mask TextField widgets automatically if obscureText is enabled ([#204](https://github.com/PostHog/posthog-flutter/pull/204))

## 5.4.1

- chore: update posthog-ios dependency to min. 3.31.0 ([#202](https://github.com/PostHog/posthog-flutter/pull/202))

## 5.4.0

- feat: surveys for Android ([#198](https://github.com/PostHog/posthog-flutter/pull/198))
  - See how to setup in [Surveys docs](https://posthog.com/docs/surveys/installation?tab=Flutter)

## 5.3.1

- fix: don't render HTML content ([#196](https://github.com/PostHog/posthog-flutter/pull/196))

## 5.3.0

- chore: update languageVersion and apiVersion from 1.6 to 1.8 on Android to be compatible with Kotlin 2.2 ([#193](https://github.com/PostHog/posthog-flutter/pull/193))

## 5.2.0

- feat: add `isOptOut` method to check if the current user is opted out of data capture. ([#190](https://github.com/PostHog/posthog-flutter/pull/190))

## 5.1.0

- feat: surveys for iOS ([#188](https://github.com/PostHog/posthog-flutter/pull/188))
  - See how to setup in [Surveys docs](https://posthog.com/docs/surveys/installation?tab=Flutter)

## 5.0.0

- chore: support flutter web wasm builds ([#112](https://github.com/PostHog/posthog-flutter/pull/112))

### Breaking changes

- Dart min version 3.3.0
- Flutter min version 3.19.0

## 4.11.0

- chore: Session Replay - GA ([#178](https://github.com/PostHog/posthog-flutter/pull/178))

## 4.10.8

- chore: pin the iOS SDK to 3.22.x ([#177](https://github.com/PostHog/posthog-flutter/pull/177))

## 4.10.7

- fix: import dart io only on non-web platforms ([#176](https://github.com/PostHog/posthog-flutter/pull/176))

## 4.10.6

- fix: check if image size is valid before sending snapshot ([#174](https://github.com/PostHog/posthog-flutter/pull/174))

## 4.10.5

- chore: linux and windows NoOp support ([#173](https://github.com/PostHog/posthog-flutter/pull/173))

## 4.10.4

- fix: dispose recorder if masking is disabled ([#166](https://github.com/PostHog/posthog-flutter/pull/166))

## 4.10.3

- chore: pin the iOS SDK to 3.x.x ([#162](https://github.com/PostHog/posthog-flutter/pull/162))

## 4.10.2

- chore: pin the iOS SDK to 3.19.x ([#157](https://github.com/PostHog/posthog-flutter/pull/157))

## 4.10.1

- fix: isSessionReplayActive returns false by default for flutter web ([#158](https://github.com/PostHog/posthog-flutter/pull/158))

## 4.10.0

- chore: add support for session replay manual masking with the PostHogMaskWidget widget ([#153](https://github.com/PostHog/posthog-flutter/pull/153))

## 4.9.4

- fix: solve masks out of sync when moving too fast ([#147](https://github.com/PostHog/posthog-flutter/pull/147))

## 4.9.3

- chore: pin the iOS SDK to 3.18.0 ([#149](https://github.com/PostHog/posthog-flutter/pull/149))

## 4.9.2

- chore: improve error logging when capturing snapshots ([#146](https://github.com/PostHog/posthog-flutter/pull/146))

## 4.9.1

- fix: blank screen when viewing session replay recordings ([#139](https://github.com/PostHog/posthog-flutter/pull/139))

## 4.9.0

- feat: add getter for current session identifier ([#134](https://github.com/PostHog/posthog-flutter/pull/134))

## 4.8.0

- chore: change screenshots debouncing approach to throttling ([#131](https://github.com/PostHog/posthog-flutter/pull/131))
  - Added `throttleDelay` config and deprecated `debouncerDelay` config.

## 4.7.1

- chore: do not send repeated snapshots ([#126](https://github.com/PostHog/posthog-flutter/pull/126))

## 4.7.0

- chore: flutter session replay (Android and iOS) ([#123](https://github.com/PostHog/posthog-flutter/pull/123))
  - [Session replay docs](https://posthog.com/docs/session-replay/mobile), [PR pending review](https://github.com/PostHog/posthog.com/pull/10042)
  - Thanks @thisames for the [PR](https://github.com/PostHog/posthog-flutter/pull/116)!

## 4.6.0

- chore: change host to new address ([#106](https://github.com/PostHog/posthog-flutter/pull/106))
- chore: allow manual initialization of the SDK ([#117](https://github.com/PostHog/posthog-flutter/pull/117))

## 4.5.0

- add PrivacyInfo for macOS ([#105](https://github.com/PostHog/posthog-flutter/pull/105))

## 4.4.1

- fix: const `defaultHost` was renamed to `DEFAULT_HOST` and broke the Android build ([#98](https://github.com/PostHog/posthog-flutter/issues/98))

## 4.4.0

- chore: Allow overriding the route filtering using a ctor param `routeFilter` ([#95](https://github.com/PostHog/posthog-flutter/pull/95))

```dart
bool myRouteFilter(Route<dynamic>? route) =>
        route is PageRoute || route is OverlayRoute;
final observer = PosthogObserver(routeFilter: myRouteFilter);
```

## 4.3.0

- add PrivacyInfo ([#94](https://github.com/PostHog/posthog-flutter/pull/94))

## 4.2.0

- add flush method ([#92](https://github.com/PostHog/posthog-flutter/pull/92))

## 4.1.0

- add unregister method ([#86](https://github.com/PostHog/posthog-flutter/pull/86))

## 4.0.1

- Fix passing optional values to the JS SDK ([#84](https://github.com/PostHog/posthog-flutter/pull/84))

## 4.0.0

- Android minSdkVersion 21
- iOS min version 13.0
- Flutter min version 3.3.0
- Upgraded PostHog Android SDK to [v3](https://posthog.com/docs/libraries/android)
- Upgraded PostHog iOS SDK to [v3](https://posthog.com/docs/libraries/ios/usage)
- Upgraded PostHog JS SDK to the latest version
- PostHog Flutter Plugins are written in Kotlin and Swift
- Added missing features such as feature flags payloads, debug, and more

## 4.0.0-RC.2

- Upgrade iOS SDK to [3.1.0](https://github.com/PostHog/posthog-ios/releases/tag/3.1.0) [#79](https://github.com/PostHog/posthog-flutter/pull/79)

## 4.0.0-RC.1

- Upgrade iOS SDK to [3.0.0](https://github.com/PostHog/posthog-ios/releases/tag/3.0.0) [#78](https://github.com/PostHog/posthog-flutter/pull/78)

## 4.0.0-beta.2

- Flutter macOS support [#76](https://github.com/PostHog/posthog-flutter/pull/76)

## 4.0.0-beta.1

- Record the root view as `root ('/')` instead of not recording at all [#74](https://github.com/PostHog/posthog-flutter/pull/74)
- Do not mutate the given properties when calling capture [#74](https://github.com/PostHog/posthog-flutter/pull/74)
  - Thanks @lukepighetti for the [PR](https://github.com/PostHog/posthog-flutter/pull/66)!
- Fix `CAPTURE_APPLICATION_LIFECYCLE_EVENTS` typo for iOS [#74](https://github.com/PostHog/posthog-flutter/pull/74)
- Added iOS support for the `DEBUG` config [#74](https://github.com/PostHog/posthog-flutter/pull/74)
- Upgrade iOS SDK that fixes missing `Application Opened` events [#74](https://github.com/PostHog/posthog-flutter/pull/74)

## 4.0.0-alpha.2

- Internal changes only

## 4.0.0-alpha.1

- Migrate to the new SDKs and latest tooling [#70](https://github.com/PostHog/posthog-flutter/pull/70)
  - Added missing features such as feature flags payloads, debug, and more

### Breaking changes

- Android minSdkVersion 21
- iOS min version 13.0
- Flutter min version 3.3.0
- Upgraded PostHog Android SDK to [v3](https://posthog.com/docs/libraries/android)
- Upgraded PostHog iOS SDK to [v3 preview](https://posthog.com/docs/libraries/ios/usage)
- Upgraded PostHog JS SDK to the latest version
- PostHog Flutter Plugins are written in Kotlin and Swift

### Acknowledgements

Thanks @nehemiekoffi for the initial PR!

## 3.3.0

- Migrate to Java 8 and minSdkVersion 19 [#54](https://github.com/PostHog/posthog-flutter/pull/54)

## 3.2.0

- Add support to Dart v3.0.0 [#52](https://github.com/PostHog/posthog-flutter/pull/52)

## 3.1.0

- Adds support for `groups`
- Fixes a type issue with identify so that the userId is now always a String

## 3.0.5

- Fixes a bug with the iOS implementation for feature flags that stopped the SDK from building

## 3.0.4

- Adds CI/CD for deploying to pub.dev

## 3.0.0

- Adds basic feature flags support with `isFeatureEnabled` and `reloadFeatureFlags`

## 2.0.3

- Bugfixes with flutter web and identify call https://github.com/PostHog/posthog-flutter/pull/16

## 2.0.2

- Update to androidX for example android project
- Fix ios example app and params
- Fix web library, example, and docs

## 2.0.1

- Remove `generated_plugin_registrant.dart` from library

## 2.0.0

- Migrate to flutter 2

## 1.11.2

- Bump and pin version for Android lib to 1.1.1 because of bug

## 1.11.1

- Bump and pin version for Android lib to 1.1.0

## 1.11.0

- Bump the version for Android lib for screen \$screen_name consistency

## 1.10.0

- We will include the last screen that you set in the capture events now.
  This will require users to user `Posthog().capture()` instead of `Posthog.capture()`

## 1.9.3

- Bug fix for android identify method

## 1.9.2

- Rename entire repo from flutter-posthog to posthog-flutter

## 1.9.1

- Some renaming for consistency

## 1.9.0

- PostHog client library for Flutter is released!
