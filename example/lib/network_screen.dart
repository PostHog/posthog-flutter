import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:posthog_dio/posthog_dio.dart';
import 'package:posthog_http/posthog_http.dart';

/// Records with [PostHogHttpOverrides] instead of the client adapters, because
/// with both each request is recorded twice. The hook does nothing on web.
const kUseHttpOverrides =
    !kIsWeb && bool.fromEnvironment('POSTHOG_HTTP_OVERRIDES');

class NetworkScreen extends StatefulWidget {
  const NetworkScreen({super.key});

  @override
  State<NetworkScreen> createState() => _NetworkScreenState();
}

class _NetworkScreenState extends State<NetworkScreen> {
  final Dio _dio = Dio();
  final http.Client _http = kUseHttpOverrides
      ? http.Client()
      : PostHogHttpClient();
  String _result = 'No request yet';

  @override
  void initState() {
    super.initState();
    if (!kUseHttpOverrides) _dio.addPostHog();
  }

  @override
  void dispose() {
    _dio.close();
    _http.close();
    super.dispose();
  }

  Future<void> _dioGet(String url) async {
    String result;
    try {
      final response = await _dio.get<Object?>(url);
      result = 'Dio: ${response.statusCode}';
    } on DioException catch (e) {
      result = 'Dio error: ${e.response?.statusCode ?? e.type.name}';
    }
    if (!mounted) return;
    setState(() => _result = result);
  }

  Future<void> _httpGet(String url) async {
    String result;
    try {
      final response = await _http.get(Uri.parse(url));
      result = 'http: ${response.statusCode}';
    } on http.ClientException catch (e) {
      result = 'http error: ${e.message}';
    }
    if (!mounted) return;
    setState(() => _result = result);
  }

  Future<void> _ioGet(String url) async {
    String result;
    final client = HttpClient();
    try {
      final request = await client.getUrl(Uri.parse(url));
      final response = await request.close();
      await response.drain<void>();
      result = 'dart:io: ${response.statusCode}';
    } on IOException catch (e) {
      result = 'dart:io error: $e';
    } finally {
      client.close();
    }
    if (!mounted) return;
    setState(() => _result = result);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Network')),
      body: Center(
        child: Column(
          children: [
            ElevatedButton(
              onPressed: () => _dioGet('https://httpbin.org/status/200'),
              child: const Text('Dio 200'),
            ),
            const SizedBox(height: 8),
            ElevatedButton(
              onPressed: () => _dioGet('https://httpbin.org/status/404'),
              child: const Text('Dio 404'),
            ),
            const SizedBox(height: 8),
            ElevatedButton(
              onPressed: () => _dioGet('http://localhost:1'),
              child: const Text('Dio connection error'),
            ),
            const SizedBox(height: 8),
            ElevatedButton(
              onPressed: () => _httpGet('https://httpbin.org/status/200'),
              child: const Text('http 200'),
            ),
            const SizedBox(height: 8),
            ElevatedButton(
              onPressed: () => _httpGet('https://httpbin.org/status/500'),
              child: const Text('http 500'),
            ),
            const SizedBox(height: 8),
            ElevatedButton(
              onPressed: () => _httpGet('http://localhost:1'),
              child: const Text('http connection error'),
            ),
            const SizedBox(height: 8),
            if (kIsWeb)
              const Text('dart:io HttpClient: not on web')
            else
              ElevatedButton(
                onPressed: () => _ioGet('https://httpbin.org/status/200'),
                child: const Text('dart:io HttpClient 200'),
              ),
            const SizedBox(height: 16),
            Text(_result),
          ],
        ),
      ),
    );
  }
}
