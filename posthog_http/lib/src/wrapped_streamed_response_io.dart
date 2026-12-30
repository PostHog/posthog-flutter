import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

/// Wraps [response] with [stream] while preserving [IOStreamedResponse] and
/// [http.BaseResponseWithUrl] when present.
http.StreamedResponse wrapStreamedResponse(
  http.StreamedResponse response,
  Stream<List<int>> stream, {
  required void Function() onDetach,
}) {
  if (response is IOStreamedResponse) {
    if (response case http.BaseResponseWithUrl(:final url)) {
      return _WrappedIOStreamedResponseWithUrl(
        response,
        stream,
        url: url,
        onDetach: onDetach,
      );
    }
    return _WrappedIOStreamedResponse(
      response,
      stream,
      onDetach: onDetach,
    );
  }
  if (response case http.BaseResponseWithUrl(:final url)) {
    return _WrappedStreamedResponseWithUrl(
      stream,
      response.statusCode,
      url: url,
      contentLength: response.contentLength,
      request: response.request,
      headers: response.headers,
      isRedirect: response.isRedirect,
      persistentConnection: response.persistentConnection,
      reasonPhrase: response.reasonPhrase,
    );
  }
  return http.StreamedResponse(
    http.ByteStream(stream),
    response.statusCode,
    contentLength: response.contentLength,
    request: response.request,
    headers: response.headers,
    isRedirect: response.isRedirect,
    persistentConnection: response.persistentConnection,
    reasonPhrase: response.reasonPhrase,
  );
}

class _WrappedIOStreamedResponse extends IOStreamedResponse {
  _WrappedIOStreamedResponse(
    this._inner,
    Stream<List<int>> stream, {
    required void Function() onDetach,
  })  : _onDetach = onDetach,
        super(
          http.ByteStream(stream),
          _inner.statusCode,
          contentLength: _inner.contentLength,
          request: _inner.request,
          headers: _inner.headers,
          isRedirect: _inner.isRedirect,
          persistentConnection: _inner.persistentConnection,
          reasonPhrase: _inner.reasonPhrase,
        );

  final IOStreamedResponse _inner;
  final void Function() _onDetach;

  @override
  Future<Socket> detachSocket() {
    _onDetach();
    return _inner.detachSocket();
  }
}

class _WrappedIOStreamedResponseWithUrl extends _WrappedIOStreamedResponse
    implements http.BaseResponseWithUrl {
  _WrappedIOStreamedResponseWithUrl(
    super.inner,
    super.stream, {
    required this.url,
    required super.onDetach,
  });

  @override
  final Uri url;
}

class _WrappedStreamedResponseWithUrl extends http.StreamedResponse
    implements http.BaseResponseWithUrl {
  _WrappedStreamedResponseWithUrl(
    Stream<List<int>> stream,
    int statusCode, {
    required this.url,
    super.contentLength,
    super.request,
    super.headers,
    super.isRedirect,
    super.persistentConnection,
    super.reasonPhrase,
  }) : super(http.ByteStream(stream), statusCode);

  @override
  final Uri url;
}
