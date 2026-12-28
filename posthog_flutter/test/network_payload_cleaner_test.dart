import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:posthog_flutter/src/replay/network_payload_cleaner.dart';

void main() {
  group('stripUrlCredentialsAndFragment', () {
    test('strips user:password@, user@, and #fragment while preserving query',
        () {
      expect(
        stripUrlCredentialsAndFragment(
          Uri.parse('https://user:password@example.com:8443/a/b?k=1&v=2#frag'),
        ).toString(),
        'https://example.com:8443/a/b?k=1&v=2',
      );
      expect(
        stripUrlCredentialsAndFragment(
          Uri.parse('https://user@example.com/path?q=hello#section'),
        ).toString(),
        'https://example.com/path?q=hello',
      );
      expect(
        stripUrlCredentialsAndFragment(
          Uri.parse('https://example.com/path?q=1'),
        ).toString(),
        'https://example.com/path?q=1',
      );
    });
  });

  group('isOwnIngestionUrl', () {
    test('matches host case-insensitively and default ports 80/443', () {
      expect(
        isOwnIngestionUrl(
          Uri.parse('https://US.I.POSTHOG.COM:443/batch'),
          'https://us.i.posthog.com',
        ),
        isTrue,
      );
      expect(
        isOwnIngestionUrl(
          Uri.parse('http://ingest.example.com:80/e/'),
          'http://INGEST.EXAMPLE.COM',
        ),
        isTrue,
      );
      expect(
        isOwnIngestionUrl(
          Uri.parse('https://ingest.example.com/s/'),
          'https://ingest.example.com:443',
        ),
        isTrue,
      );
    });

    test('matches configured path prefix and rejects paths outside prefix', () {
      expect(
        isOwnIngestionUrl(
          Uri.parse('https://proxy.example.com/ph/batch'),
          'https://proxy.example.com/ph',
        ),
        isTrue,
      );
      expect(
        isOwnIngestionUrl(
          Uri.parse('https://proxy.example.com/ph/i/v1/analytics/events'),
          'https://proxy.example.com/ph/',
        ),
        isTrue,
      );
      expect(
        isOwnIngestionUrl(
          Uri.parse('https://proxy.example.com/batch'),
          'https://proxy.example.com/ph',
        ),
        isFalse,
      );
    });

    test('matches exact ingestion path boundaries', () {
      const host = 'https://us.i.posthog.com';
      expect(
        isOwnIngestionUrl(Uri.parse('$host/s/'), host),
        isTrue,
      );
      expect(
        isOwnIngestionUrl(Uri.parse('$host/s'), host),
        isTrue,
      );
      expect(
        isOwnIngestionUrl(Uri.parse('$host/i/v1/analytics/events'), host),
        isTrue,
      );
      expect(
        isOwnIngestionUrl(Uri.parse('$host/batch'), host),
        isTrue,
      );
      expect(
        isOwnIngestionUrl(Uri.parse('$host/batches'), host),
        isFalse,
      );
      expect(
        isOwnIngestionUrl(Uri.parse('$host/e'), host),
        isTrue,
      );
      expect(
        isOwnIngestionUrl(Uri.parse('$host/e/'), host),
        isTrue,
      );
      expect(
        isOwnIngestionUrl(
            Uri.parse('$host/api/conversations/v1/widget/abc'), host),
        isFalse,
      );
      expect(
        isOwnIngestionUrl(Uri.parse('$host/flags'), host),
        isFalse,
      );
    });

    test('does not match different scheme, port, or host', () {
      const host = 'https://us.i.posthog.com';
      expect(
        isOwnIngestionUrl(Uri.parse('http://us.i.posthog.com/batch'), host),
        isFalse,
      );
      expect(
        isOwnIngestionUrl(
            Uri.parse('https://us.i.posthog.com:8443/batch'), host),
        isFalse,
      );
      expect(
        isOwnIngestionUrl(Uri.parse('https://other.example.com/batch'), host),
        isFalse,
      );
    });
  });

  group('trailing dot in host names', () {
    test('is ignored by the host deny list', () {
      for (final url in [
        'https://api.segment.io./v1/batch',
        'https://API.Segment.IO../v1/batch',
      ]) {
        expect(
          hostDenyListMarker(Uri.parse(url)),
          'api.segment.io is in deny list',
          reason: url,
        );
      }
      expect(hostDenyListMarker(Uri.parse('https://../v1')), isNull);
    });

    test('is ignored on both sides of the ingestion host comparison', () {
      const dotted = 'https://us.i.posthog.com.';
      const plain = 'https://us.i.posthog.com';
      for (final (url, host) in [(dotted, plain), (plain, dotted)]) {
        expect(
          isOwnIngestionUrl(Uri.parse('$url/batch'), host),
          isTrue,
          reason: '$url vs $host',
        );
      }
      expect(
        isOwnIngestionUrl(Uri.parse('https://./batch'), 'https://..'),
        isFalse,
      );
    });
  });

  group('cleanMultiValueHeaders / sensitive header redaction', () {
    const exactSensitiveNames = [
      'authorization',
      'x-forwarded-for',
      'cookie',
      'set-cookie',
      'x-api-key',
      'x-real-ip',
      'remote-addr',
      'forwarded',
      'proxy-authorization',
      'x-csrf-token',
      'x-csrftoken',
      'x-xsrf-token',
      'location',
    ];

    const sensitiveSubstrings = [
      'auth',
      'token',
      'secret',
      'session',
      'api-key',
      'apikey',
      'api_key',
      'credential',
      'password',
      'passwd',
      'cookie',
      'csrf',
      'xsrf',
      'appcheck',
      'jwt',
    ];

    test('redacts all 13 exact sensitive header names case-insensitively', () {
      for (final name in exactSensitiveNames) {
        final upper = name.toUpperCase();
        final cleaned = cleanMultiValueHeaders({
          upper: ['value-1', 'value-2'],
        });
        expect(cleaned, {name: 'redacted'}, reason: 'header=$name');
      }
    });

    test('redacts all 15 sensitive substrings case-insensitively', () {
      for (final substring in sensitiveSubstrings) {
        final key = 'X-Custom-${substring.toUpperCase()}-Header';
        final cleaned = cleanMultiValueHeaders({
          key: ['first', 'second'],
        });
        expect(
          cleaned,
          {key.toLowerCase(): 'redacted'},
          reason: 'substring=$substring',
        );
        expect(
          cleanSingleValueHeaders({key: 'value'}),
          {key.toLowerCase(): 'redacted'},
          reason: 'single value, substring=$substring',
        );
      }
    });

    test('collapses empty, whitespace, and multi-value sensitive headers', () {
      final cleaned = cleanMultiValueHeaders({
        'Authorization': [''],
        'Cookie': ['   '],
        'X-API-Key': ['a', 'b', 'c'],
        'x-api-key': ['d'],
      });
      expect(cleaned, {
        'authorization': 'redacted',
        'cookie': 'redacted',
        'x-api-key': 'redacted',
      });
    });

    test(
        'preserves non-sensitive location headers and redacts X-Session-Location',
        () {
      final cleaned = cleanMultiValueHeaders({
        'Content-Location': ['/items/42'],
        'X-User-Location': ['London'],
        'X-Geo-Location': ['51.5,-0.1'],
        'X-Session-Location': ['secret-place'],
      });
      expect(cleaned, {
        'content-location': '/items/42',
        'x-user-location': 'London',
        'x-geo-location': '51.5,-0.1',
        'x-session-location': 'redacted',
      });
    });

    test('joins multi-value non-sensitive headers with ", "', () {
      final cleaned = cleanMultiValueHeaders({
        'Accept': ['application/json', 'text/plain'],
        'accept': ['*/*'],
      });
      expect(cleaned, {'accept': 'application/json, text/plain, */*'});
    });
  });

  group('evaluateBodyEligibility Steps 1-4 precedence', () {
    final normalUrl = Uri.parse('https://api.example.com/v1/items');

    test('Step 1 omits binary content types', () {
      const binaryTypes = [
        'image/gif',
        'image/png',
        'video/mp4',
        'audio/mpeg',
        'font/woff2',
        'application/octet-stream',
        'application/pdf',
        'application/zip',
        'application/wasm',
      ];
      for (final type in binaryTypes) {
        final decision = evaluateBodyEligibility(
          url: normalUrl,
          method: 'POST',
          isResponse: true,
          statusCode: 200,
          contentType: type,
        );
        expect(decision.kind, BodyEligibilityKind.omit, reason: type);
      }
    });

    test('Step 1 omits all protobuf, ConnectRPC, and gRPC content types', () {
      const protoTypes = [
        'application/proto',
        'application/vnd.example+proto',
        'application/connect+proto',
        'application/x-protobuf',
        'application/protobuf',
        'application/x-google-protobuf',
        'application/vnd.google.protobuf',
        'application/grpc',
        'application/grpc+proto',
        'application/grpc-web',
      ];
      for (final type in protoTypes) {
        final decision = evaluateBodyEligibility(
          url: normalUrl,
          method: 'POST',
          isResponse: true,
          statusCode: 200,
          contentType: type,
        );
        expect(decision.kind, BodyEligibilityKind.omit, reason: type);
      }
    });

    test('Step 1 omits text/event-stream for responses only', () {
      expect(
        evaluateBodyEligibility(
          url: normalUrl,
          method: 'GET',
          isResponse: true,
          statusCode: 200,
          contentType: 'text/event-stream',
        ).kind,
        BodyEligibilityKind.omit,
      );
      expect(
        evaluateBodyEligibility(
          url: normalUrl,
          method: 'POST',
          isResponse: false,
          contentType: 'text/event-stream',
        ).kind,
        BodyEligibilityKind.capture,
      );
    });

    test('Step 1 omits bodyless responses and Content-Length: 0', () {
      expect(
        evaluateBodyEligibility(
          url: normalUrl,
          method: 'HEAD',
          isResponse: true,
          statusCode: 200,
        ).kind,
        BodyEligibilityKind.omit,
      );
      for (final status in [100, 204, 304]) {
        expect(
          evaluateBodyEligibility(
            url: normalUrl,
            method: 'GET',
            isResponse: true,
            statusCode: status,
          ).kind,
          BodyEligibilityKind.omit,
          reason: 'status=$status',
        );
      }
      expect(
        evaluateBodyEligibility(
          url: normalUrl,
          method: 'POST',
          isResponse: true,
          statusCode: 200,
          declaredContentLength: 0,
        ).kind,
        BodyEligibilityKind.omit,
      );
    });

    test(
        'Step 1 omits undecoded Content-Encoding but allows identity and transparentlyDecompressed',
        () {
      for (final encoding in ['gzip', 'br', 'zstd', 'deflate']) {
        expect(
          evaluateBodyEligibility(
            url: normalUrl,
            method: 'GET',
            isResponse: true,
            statusCode: 200,
            contentEncoding: encoding,
          ).kind,
          BodyEligibilityKind.omit,
          reason: encoding,
        );
        expect(
          evaluateBodyEligibility(
            url: normalUrl,
            method: 'GET',
            isResponse: true,
            statusCode: 200,
            contentEncoding: encoding,
            transparentlyDecompressed: true,
          ).kind,
          BodyEligibilityKind.capture,
          reason: '$encoding decompressed',
        );
      }
      expect(
        evaluateBodyEligibility(
          url: normalUrl,
          method: 'GET',
          isResponse: true,
          statusCode: 200,
          contentEncoding: 'identity',
        ).kind,
        BodyEligibilityKind.capture,
      );
    });

    test('Step 2 emits "<lowerHost> is in deny list" for all 16 denied hosts',
        () {
      const deniedHosts = [
        'r.lr-ingest.io',
        'o123.ingest.sentry.io',
        'www.clarity.ms',
        'google-analytics.com',
        'analytics.google.com',
        'bam.nr-data.net',
        'http-intake.logs.datadoghq.com',
        'http-intake.logs.datadoghq.eu',
        'logs.ddog-gov.com',
        'api.segment.io',
        'hosted.rudderstack.com',
        'api2.amplitude.com',
        'api.mixpanel.com',
        'in.hotjar.com',
        'vc.hotjar.io',
        'rs.fullstory.com',
      ];
      for (final host in deniedHosts) {
        final decision = evaluateBodyEligibility(
          url: Uri.parse('https://${host.toUpperCase()}/collect'),
          method: 'POST',
          isResponse: true,
          statusCode: 200,
          contentType: 'application/json',
        );
        expect(decision.kind, BodyEligibilityKind.placeholder, reason: host);
        expect(decision.placeholder, '$host is in deny list', reason: host);
      }
    });

    test('Step 1 beats Step 2 and Step 2 beats Step 3', () {
      final step1OverStep2 = evaluateBodyEligibility(
        url: Uri.parse('https://www.google-analytics.com/collect'),
        method: 'GET',
        isResponse: true,
        statusCode: 200,
        contentType: 'image/gif',
      );
      expect(step1OverStep2.kind, BodyEligibilityKind.omit);

      final step2OverStep3 = evaluateBodyEligibility(
        url: Uri.parse('https://API.SEGMENT.IO/v1/track'),
        method: 'POST',
        isResponse: false,
        contentType: 'application/json',
        declaredContentLength: 5000000,
      );
      expect(step2OverStep3.kind, BodyEligibilityKind.placeholder);
      expect(step2OverStep3.placeholder, 'api.segment.io is in deny list');
    });

    test(
        'Step 3 emits size marker over 1,000,000 bytes and captures <= 1,000,000',
        () {
      final tooLarge = evaluateBodyEligibility(
        url: normalUrl,
        method: 'GET',
        isResponse: true,
        statusCode: 200,
        contentType: 'application/json',
        declaredContentLength: 1000001,
      );
      expect(tooLarge.kind, BodyEligibilityKind.placeholder);
      expect(
        tooLarge.placeholder,
        '[SessionReplay] Body too large to record (> 1000000 bytes)',
      );

      final exactLimit = evaluateBodyEligibility(
        url: normalUrl,
        method: 'GET',
        isResponse: true,
        statusCode: 200,
        contentType: 'application/json; charset=utf-8',
        declaredContentLength: 1000000,
      );
      expect(exactLimit.kind, BodyEligibilityKind.capture);
      expect(exactLimit.charset, 'utf-8');
    });
  });

  group('deny list with a redirected response', () {
    final allowed = Uri.parse('https://api.example.com/r');
    final denied = Uri.parse('https://api.segment.io/x');

    BodyEligibility evaluate(Uri url, Uri? finalUrl) => evaluateBodyEligibility(
          url: url,
          finalUrl: finalUrl,
          method: 'GET',
          isResponse: true,
          statusCode: 200,
          contentType: 'application/json',
        );

    test('denies on the final host or the original host', () {
      for (final (url, finalUrl) in [(allowed, denied), (denied, allowed)]) {
        expect(
          evaluate(url, finalUrl).placeholder,
          'api.segment.io is in deny list',
          reason: '$url -> $finalUrl',
        );
      }
    });

    test('names the final host when both are denied', () {
      expect(
        evaluate(Uri.parse('https://mixpanel.com/a'), denied).placeholder,
        'api.segment.io is in deny list',
      );
    });

    test('captures when neither host is denied', () {
      for (final finalUrl in [null, allowed, Uri.parse('/relative')]) {
        expect(evaluate(allowed, finalUrl).kind, BodyEligibilityKind.capture,
            reason: '$finalUrl');
      }
    });
  });

  group('decodeBodyBytesStrictly', () {
    test('keeps valid UTF-8 with tab, LF, CR, and non-ASCII text', () {
      const sample = 'café\tline1\r\nline2\n';
      expect(
        decodeBodyBytesStrictly(Uint8List.fromList(utf8.encode(sample))),
        sample,
      );
    });

    test('omits invalid UTF-8 bytes without emitting U+FFFD', () {
      final invalidUtf8 = Uint8List.fromList([0x63, 0x61, 0xFF, 0xFE, 0x66]);
      final decoded = decodeBodyBytesStrictly(invalidUtf8);
      expect(decoded, isNull);
    });

    test('omits valid-UTF-8 protobuf bytes and disallowed ASCII control chars',
        () {
      final protobufBytes = Uint8List.fromList([
        0x0A,
        0x0F,
        ...utf8.encode('ada@example.com'),
        0x12,
        0x15,
        ...utf8.encode('hunter2-correct-horse'),
      ]);
      expect(decodeBodyBytesStrictly(protobufBytes), isNull);

      for (final ctrl in [0x00, 0x08, 0x0B, 0x0C, 0x0E, 0x1F, 0x7F]) {
        final bytes = Uint8List.fromList([0x61, ctrl, 0x62]);
        expect(
          decodeBodyBytesStrictly(bytes),
          isNull,
          reason: 'ctrl=0x${ctrl.toRadixString(16)}',
        );
      }
    });

    test('supports declared iso-8859-1 and us-ascii charsets', () {
      final latin1Bytes = Uint8List.fromList([0x63, 0x61, 0x66, 0xE9]);
      expect(
        decodeBodyBytesStrictly(latin1Bytes, charset: 'iso-8859-1'),
        'café',
      );
      expect(
        decodeBodyBytesStrictly(latin1Bytes, charset: 'us-ascii'),
        isNull,
      );
      expect(
        decodeBodyBytesStrictly(
          Uint8List.fromList(ascii.encode('plain ascii')),
          charset: 'us-ascii',
        ),
        'plain ascii',
      );
    });
  });

  group('scrubBodyContent', () {
    test(
        'redacts Visa, Mastercard 51-55 & 2-series, Discover, Amex, Diners, and JCB',
        () {
      const cards = [
        ('Visa', '4242 4242 4242 4242'),
        ('Visa 13-digit', '4222222222222'),
        ('Visa 19-digit compact', '4479667352342682672'),
        ('Visa 19-digit spaced', '4479 6673 5234 2682 672'),
        ('Visa 19-digit hyphenated', '4479-6673-5234-2682-672'),
        ('Mastercard 51-55', '5555 5555 5555 4444'),
        ('Mastercard 2-series compact', '2223003122003222'),
        ('Mastercard 2-series spaced', '2223 0031 2200 3222'),
        ('Mastercard 51', '5100000000000008'),
        ('Mastercard 2221', '2221000000000009'),
        ('Mastercard 2720', '2720000000000005'),
        ('Discover', '6011 1111 1111 1117'),
        ('Discover 65', '6500000000000002'),
        ('Amex', '3782 822463 10005'),
        ('Amex 34', '340000000000009'),
        ('Diners 300', '30000000000004'),
        ('Diners 305', '3056 9309 0259 04'),
        ('Diners 36', '36000000000008'),
        ('Diners 38', '38000000000006'),
        ('JCB', '3530 1113 3330 0000'),
        ('JCB 2131', '213100000000001'),
        ('JCB 1800', '180000000000002'),
      ];
      for (final (label, number) in cards) {
        expect(
          scrubBodyContent('{"card":"$number"}', isRequest: true),
          '[SessionRecording] Request body redacted',
          reason: label,
        );
        expect(
          scrubBodyContent('{"card":"$number"}', isRequest: false),
          '[SessionRecording] Response body redacted',
          reason: label,
        );
      }
    });

    test('does not redact Luhn-failing card numbers', () {
      const invalidCard = '{"card":"4242 4242 4242 4241"}';
      expect(scrubBodyContent(invalidCard, isRequest: true), invalidCard);
      const invalidVisa19 = '{"pan":"4479667352342682673"}';
      expect(scrubBodyContent(invalidVisa19, isRequest: true), invalidVisa19);
      expect(scrubBodyContent(invalidVisa19, isRequest: false), invalidVisa19);
    });

    test('does not redact Luhn-valid numbers next to the 2-series range', () {
      for (final number in ['2220000000000000', '2721000000000004']) {
        final body = '{"card":"$number"}';
        expect(scrubBodyContent(body, isRequest: true), body);
        expect(scrubBodyContent(body, isRequest: false), body);
      }
    });

    test('does not redact Diners 14-digit 39 prefix even when Luhn valid', () {
      const diners39 = '{"card":"39000000000005"}';
      expect(scrubBodyContent(diners39, isRequest: true), diners39);
      expect(scrubBodyContent(diners39, isRequest: false), diners39);
    });

    test('redacts "card1 4242 4242 4242 4242 3rd floor"', () {
      expect(
        scrubBodyContent('card1 4242 4242 4242 4242 3rd floor',
            isRequest: true),
        '[SessionRecording] Request body redacted',
      );
    });

    test('redacts a card inside a longer digit run', () {
      for (final body in [
        'order 12 4242 4242 4242 4242',
        '4242 4242 4242 4242 123',
      ]) {
        expect(
          scrubBodyContent(body, isRequest: true),
          '[SessionRecording] Request body redacted',
          reason: body,
        );
      }
    });

    test('redacts valid US SSNs and ignores invalid prefixes/segments', () {
      expect(
        scrubBodyContent('ssn=123-45-6789', isRequest: true),
        '[SessionRecording] Request body redacted',
      );
      expect(
        scrubBodyContent('ssn=123456789', isRequest: false),
        '[SessionRecording] Response body redacted',
      );
      expect(
        scrubBodyContent('ref-123-45-6789-end', isRequest: true),
        '[SessionRecording] Request body redacted',
      );
      expect(
        scrubBodyContent('abc123-45-6789def', isRequest: true),
        'abc123-45-6789def',
      );

      for (final invalid in [
        '000-45-6789',
        '666-45-6789',
        '123-00-6789',
        '123-45-0000',
      ]) {
        expect(
          scrubBodyContent('value=$invalid', isRequest: true),
          'value=$invalid',
          reason: invalid,
        );
      }
    });

    test('redacts form and percent encoded card numbers and SSNs', () {
      final bodies = [
        Uri(queryParameters: {'number': '4242 4242 4242 4242'}).query,
        'number=4242%204242%204242%204242',
        'note=card%3A4242424242424242',
        'number=3782+822463+10005',
        'note=ssn%3A123456789x',
        // A malformed escape must not stop the rest of the body being decoded.
        'a=100%&b=%zz&number=4242%204242%204242%204242&c=%4',
        'name=%C3%A9&number=4242%2D4242%2d4242%2D4242',
        'next=%2Fpay%3Fnumber%3D4242%25204242%25204242%25204242',
        'payload=number%3D4242%2B4242%2B4242%2B4242',
        'payload=number%3D4242%252B4242%252B4242%252B4242',
        'x=%253D4242424242424242',
        'note=ssn%25253A123456789x&progress=100%',
      ];
      for (final body in bodies) {
        expect(
          scrubBodyContent(body, isRequest: true),
          '[SessionRecording] Request body redacted',
          reason: body,
        );
        expect(
          scrubBodyContent(body, isRequest: false),
          '[SessionRecording] Response body redacted',
          reason: body,
        );
      }
    });

    test('keeps encoded bodies without card numbers or SSNs unchanged', () {
      for (final body in [
        'phones=%2B1+415+555+2671',
        'q=iphone+15+pro+256+gb',
        '{"expr":"4000+0000+1234+5"}',
        'at=2024-12-24T10%3A00%3A00.000%2B00%3A00',
        'data=aGVsbG8+d29ybGQ%3D',
        'number=4242+4242+4242+4241&progress=100%',
        'next=%2Fpay%3Fphone%3D%252B1%2520415%2520555%2520267%26at%3D%25252F',
      ]) {
        expect(scrubBodyContent(body, isRequest: true), same(body),
            reason: body);
      }
    });

    test('redacts card numbers and SSNs behind JSON escapes', () {
      final newlineCard = jsonEncode({'note': 'Card:\n4242424242424242'});
      final bodies = [
        newlineCard,
        jsonEncode({'payload': newlineCard}),
        jsonEncode({
          'payload': jsonEncode({'payload': newlineCard})
        }),
        for (final escape in ['r', 't', 'b', 'f', '/', '"', r'\'])
          '{"note":"Card:\\${escape}4242424242424242"}',
        r'{"next":"/pay?number\u003d4242424242424242"}',
        r'{"card":"4242\u00204242\u00204242\u00204242"}',
        r'{"ssn":"\n123456789x"}',
        r'note=%5Cn4242424242424242',
        r'{"next":"a%3D1\u00264242424242424242"}',
        r'{"bad":"\u12 \x \","note":"\n4242424242424242"}',
        // Decoding \u0041 puts a letter against the number.
        r'number=4242%204242%204242%204242\u0041',
      ];
      for (final body in bodies) {
        expect(
          scrubBodyContent(body, isRequest: true),
          '[SessionRecording] Request body redacted',
          reason: body,
        );
      }
    });

    test('keeps JSON escaped bodies without card numbers or SSNs unchanged',
        () {
      for (final body in [
        jsonEncode({'note': 'Card:\n4242424242424241'}),
        jsonEncode({'path': r'C:\new\temp\4242424242424241'}),
        jsonEncode({'pattern': r'^\d{3}-\d{2}-\d{4}$\n'}),
        r'{"bad":"\u12 \uZZZZ \x trailing\',
      ]) {
        expect(scrubBodyContent(body, isRequest: true), same(body),
            reason: body);
      }
    });

    test('redacts keywords behind form, percent and JSON escapes', () {
      final escapedKey = r'{"\u0070assword":"hunter2"}';
      for (final (body, keyword) in [
        (escapedKey, 'password'),
        (r'{"p\u0041SSWORD":"hunter2"}', 'password'),
        (jsonEncode({'payload': escapedKey}), 'password'),
        (
          jsonEncode({
            'payload': jsonEncode({'payload': escapedKey})
          }),
          'password'
        ),
        ('p%61ssword=hunter2', 'password'),
        ('next=%2Fa%3Ft%256Fken%3Dabc', 'token'),
        (r'{"api\u005fkey":"abc"}', 'api_key'),
        (r'{"token":"abc","\u0070assword":"hunter2"}', 'token'),
      ]) {
        expect(
          scrubBodyContent(body, isRequest: true),
          '[SessionRecording] Request body redacted as might contain: $keyword',
          reason: body,
        );
      }
      expect(
        scrubBodyContent(
          r'{"\u0070assword":"x","note":"\n4242424242424242"}',
          isRequest: false,
        ),
        '[SessionRecording] Response body redacted',
      );
    });

    test('does not redact timestamps or UUIDs', () {
      const timestamp = '{"ts":1760000000008}';
      const uuid = '{"id":"a2086e30-2564-40d2-b260-074641cd3b89"}';
      expect(scrubBodyContent(timestamp, isRequest: false), timestamp);
      expect(scrubBodyContent(uuid, isRequest: false), uuid);
    });

    test('scrubs a 1,000,000-byte benign JSON body without backtracking', () {
      const chunk =
          '{"id":"a2086e30-2564-40d2-b260-074641cd3b89","ts":1760000000008,'
          '"ref":"12-34-5678","zip":"999-00-1234","note":"floor 3rd"},';
      const maxPrefixLen = maxNetworkBodyBytes - 9;
      final repeats = (maxPrefixLen - 1) ~/ chunk.length;
      final prefix = '[${chunk * repeats}';
      final padLength = maxNetworkBodyBytes - prefix.length - 9;
      final largeBody = '$prefix{"p":"${'x' * padLength}"}]';
      expect(largeBody.length, maxNetworkBodyBytes);

      // Warm up JIT before measuring the 1 MB scan.
      scrubBodyContent(chunk, isRequest: false);

      final stopwatch = Stopwatch()..start();
      final result = scrubBodyContent(largeBody, isRequest: false);
      stopwatch.stop();

      expect(result, same(largeBody));
      expect(stopwatch.elapsedMilliseconds, lessThan(1000));
    });

    test('matches all 11 keywords case-insensitively in exact precedence order',
        () {
      const keywords = [
        'password',
        'secret',
        'passwd',
        'api_key',
        'apikey',
        'auth',
        'credentials',
        'mysql_pwd',
        'privatekey',
        'private_key',
        'token',
      ];

      for (var i = 0; i < keywords.length; i++) {
        final keyword = keywords[i];
        final body = '{"field":"${keyword.toUpperCase()}"}';
        expect(
          scrubBodyContent(body, isRequest: true),
          '[SessionRecording] Request body redacted as might contain: $keyword',
          reason: 'request keyword=$keyword',
        );
        expect(
          scrubBodyContent(body, isRequest: false),
          '[SessionRecording] Response body redacted as might contain: $keyword',
          reason: 'response keyword=$keyword',
        );

        // Verify this keyword takes precedence over every later keyword.
        final remaining = keywords.sublist(i).reversed.join(' ');
        expect(
          scrubBodyContent(remaining, isRequest: true),
          '[SessionRecording] Request body redacted as might contain: $keyword',
          reason: 'precedence at $keyword',
        );
      }
    });

    test(
        'evaluateBodyEligibility enforces Step 3 size cap on transparently decompressed responses',
        () {
      final overLimit = evaluateBodyEligibility(
        url: Uri.parse('https://example.com/big.json'),
        method: 'GET',
        isResponse: true,
        statusCode: 200,
        contentType: 'application/json',
        contentEncoding: 'gzip',
        transparentlyDecompressed: true,
        declaredContentLength: maxNetworkBodyBytes + 1,
      );
      expect(overLimit.kind, BodyEligibilityKind.placeholder);
      expect(overLimit.placeholder, bodyTooLargeMarker);

      for (final (declaredLength, kind) in [
        (0, BodyEligibilityKind.omit),
        (null, BodyEligibilityKind.capture),
        (-1, BodyEligibilityKind.capture),
        (1, BodyEligibilityKind.capture),
      ]) {
        final decompressed = evaluateBodyEligibility(
          url: Uri.parse('https://example.com/small.json'),
          method: 'GET',
          isResponse: true,
          statusCode: 200,
          contentType: 'application/json',
          contentEncoding: 'gzip',
          transparentlyDecompressed: true,
          declaredContentLength: declaredLength,
        );
        expect(decompressed.kind, kind, reason: 'length=$declaredLength');
      }
    });

    test('CapturedBodyPayload.estimatedBytes counts UTF-8 bytes for text', () {
      // 'é' is 2 UTF-8 bytes (1 UTF-16 code unit); '😀' is 4 UTF-8 bytes (2 UTF-16 code units).
      const payload = CapturedBodyPayload.text('é😀');
      expect(payload.estimatedBytes, 6);
      const placeholder = CapturedBodyPayload.placeholder(bodyTooLargeMarker);
      expect(placeholder.estimatedBytes, 0);
    });
  });
}
