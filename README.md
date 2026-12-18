[![Package on pub.dev][pubdev_badge]][pubdev_link]

# PostHog Flutter

Please see the main [PostHog docs](https://posthog.com/docs).

Specifically, the [Flutter docs](https://posthog.com/docs/libraries/flutter) details.

Upgrading from posthog_flutter 5.x.x? See the [migration guide](https://github.com/PostHog/posthog-flutter/blob/main/posthog_flutter/MIGRATION.md).

## Desktop support

Windows and Linux support is experimental and enabled by default. They support
the core analytics SDK. Session replay, surveys, logs, push notifications, and
native crash capture are not supported.

Apps that call `Posthog().setup(config)` will start tracking on Windows
and Linux. To disable the SDK on these platforms without
changing behavior on other platforms, set `config.enableWindowsAndLinux = false`
before setup. Close the SDK before changing this setting and setting up again.

Desktop state is stored under `posthog/<project token>` in the application
support directory returned by Flutter's Windows/Linux `path_provider`
implementations. Keep the application's storage identity stable across releases:
Windows uses the company/product metadata, and Linux uses the application ID,
with executable-name fallbacks when that metadata is unavailable. On Linux,
`path_provider` also reuses an existing executable-name directory if the
application-ID directory does not exist.

Await `Posthog().setup(config)` to finish initialization. If the application
support directory is unavailable, desktop state stays in memory and is lost
when the SDK closes or the app exits. If an I/O error prevents reading an
existing state file, that client keeps state changes in memory and leaves the
file untouched. A new client can try reading the file again. Corrupt file
contents reset the state to defaults. The next state write replaces the file.

`Posthog().close()` makes one attempt to send the queued events and waits for it
for up to two seconds, and for the queue's files for up to two more. Events it
could not send stay on disk and go out with the next client, or are lost when
state is kept in memory. Events are written in the background, so await
`close()` before calling `exit()`. Awaiting a capture or `identify` call also
keeps that call's event. Closing the app window does not call `close()`, but the
SDK also sends the queue whenever the app becomes inactive.

## App Intents and App Functions

iOS App Intents (posthog-ios `captureAppIntent`, 4.6.0 or later) and Android App
Functions (posthog-android `PostHog.captureAppFunction`, 4.4.0 or later) run natively, often
before or without a Flutter engine. They report through the native SDK, so the
native SDK must be set up from `Info.plist` or `AndroidManifest.xml`
(`com.posthog.posthog.AUTO_INIT` on, the default, with
`com.posthog.posthog.PROJECT_TOKEN` set). Apps that set up only from Dart don't
capture these events when no Flutter engine runs.

- **Android:** the plugin sets up the SDK from the manifest when the app process
  starts, after `Application.onCreate`. Add `PosthogFlutterPlugin.addBeforeSend`
  hooks in `Application.onCreate` so they also see events sent at process start.
  Add `com.posthog:posthog-android` to your
  app's dependencies to call `PostHog.captureAppFunction` (import
  `com.posthog.android.appfunctions.captureAppFunction`). As in a native app that
  sets up in `Application.onCreate`, this runs on background starts too, so one
  can send `Application Installed` or `Application Updated`, start a session,
  load remote config and feature flags, and register a push token. To keep setup
  at Flutter engine start instead, remove the initializer in your app's manifest:

  ```xml
  <manifest xmlns:android="http://schemas.android.com/apk/res/android"
      xmlns:tools="http://schemas.android.com/tools">
      <application>
          <provider
              android:name="androidx.startup.InitializationProvider"
              android:authorities="${applicationId}.androidx-startup"
              tools:node="merge">
              <meta-data
                  android:name="com.posthog.flutter.PostHogFlutterInitializer"
                  tools:node="remove" />
          </provider>
      </application>
  </manifest>
  ```
- **iOS:** call `PosthogFlutterPlugin.initPlugin()` (`import posthog_flutter`) in
  `application(_:didFinishLaunchingWithOptions:)`. Apps on the UIScene lifecycle
  register plugins only once a scene connects, which a background App Intent
  launch may not do. Add `PosthogFlutterPlugin.addBeforeSend` blocks before
  calling `initPlugin()`.
- **iOS app extensions** that run App Intents don't load Flutter plugins. Set up
  posthog-ios in the extension with `PostHogSDK.shared.setup(config)`. To share
  identity with the app, set the same `appGroupIdentifier` in both. posthog_flutter
  doesn't forward `appGroupIdentifier`, so in the app set
  `com.posthog.posthog.AUTO_INIT` to `false` and call `PostHogSDK.shared.setup(config)`
  yourself in `application(_:didFinishLaunchingWithOptions:)`.

Dart `Posthog().setup(config)` options don't apply once the native SDK is set up
this way.

## Questions?

### [Check out our community page.](https://posthog.com/posts)

[pubdev_badge]: https://img.shields.io/pub/v/posthog_flutter
[pubdev_link]: https://pub.dev/packages/posthog_flutter
