/// Does nothing on web, where `dart:io` is not available.
///
/// On other platforms this class records every `dart:io` `HttpClient`
/// request into PostHog session replay.
abstract final class PostHogHttpOverrides {
  PostHogHttpOverrides._();

  /// Does nothing on web.
  static void install() {}
}
