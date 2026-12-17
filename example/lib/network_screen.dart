import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:posthog_dio/posthog_dio.dart';

class NetworkScreen extends StatefulWidget {
  const NetworkScreen({super.key});

  @override
  State<NetworkScreen> createState() => _NetworkScreenState();
}

class _NetworkScreenState extends State<NetworkScreen> {
  final Dio _dio = Dio()..addPostHog();
  String _result = 'No request yet';

  @override
  void dispose() {
    _dio.close();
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
            const SizedBox(height: 16),
            Text(_result),
          ],
        ),
      ),
    );
  }
}
