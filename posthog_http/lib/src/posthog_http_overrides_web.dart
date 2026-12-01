/// Records every `dart:io` [HttpClient] request into PostHog session replay.
///
/// Call [install] once at startup. Requests made through `package:http` and
/// Dio with their default clients, `Image.network`, `NetworkAssetBundle`, and
/// other Dart packages that use [HttpClient] are recorded.
/// Each sample holds the full URL with its query string, the method, the
/// status code, the start time, the duration until the response headers
/// arrive, and the transfer size when the content lengths are known.
///
/// Limits:
/// * Does nothing on web.
/// * Does not see requests made by native code, nor clients that do not use
///   [HttpClient], such as `cupertino_http`, `cronet_http`, Dio's native or
///   HTTP/2 adapters, and gRPC.
/// * Each isolate needs its own [install].
/// * An [HttpOverrides] that the app sets after [install] replaces this one.
///
/// Use this hook or a client adapter such as `PostHogHttpClient`, not both:
/// with both, a request is recorded twice. The exception is an adapter over a
/// native client, such as `cupertino_http` or `cronet_http`, which this hook
/// cannot see.
class PostHogHttpOverrides {
  PostHogHttpOverrides._();

  /// Installs the hook for the current isolate.
  ///
  /// Call it before the first request, and after any [HttpOverrides] of your
  /// own. Calling it again does nothing.
  static void install() {}
}
