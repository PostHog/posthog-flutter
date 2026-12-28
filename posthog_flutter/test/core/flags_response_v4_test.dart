import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:posthog_flutter/src/core/feature_flag_utils.dart';
import 'package:posthog_flutter/src/core/feature_flags.dart';

import '../posthog_api_fake.dart';
import 'test_client.dart';

/// Copied unchanged from posthog-sdk-test-harness; SOURCE.json names the
/// release.
Map<String, Object?> _fixture(String name) =>
    jsonDecode(File('test/core/fixtures/feature_flag_rules_v2/$name.json')
        .readAsStringSync()) as Map<String, Object?>;

PostHogFlagsResponse _parse(Map<String, Object?> response,
        {List<String>? malformed, void Function()? onUntyped}) =>
    parseFlagsResponse(
      response,
      onMalformedFlag: (key, _) => malformed?.add(key),
      onUntypedFlags: onUntyped ?? () {},
    );

Object? _payload(PostHogFeatureFlagDetail flag) {
  final payload = flag.metadata?.payload;
  return payload == null ? null : jsonDecode(payload);
}

/// Sets, or removes when [remove] is true, the member at a JSON [pointer].
void _edit(Map<String, Object?> document, String pointer,
    {Object? value, bool remove = false}) {
  final path = pointer.split('/').skip(1).toList();
  var target = document;
  for (final name in path.take(path.length - 1)) {
    target = target[name] as Map<String, Object?>;
  }
  if (remove) {
    target.remove(path.last);
  } else {
    target[path.last] = value;
  }
}

void main() {
  group('contract fixtures', () {
    final readers = _fixture('readers');
    for (final scenario
        in (readers['cases'] as List).cast<Map<String, Object?>>()) {
      test(scenario['id']!, () {
        final templates = readers['templates'] as Map<String, Object?>;
        final body = jsonDecode(jsonEncode(templates[scenario['template']]))
            as Map<String, Object?>;
        for (final pointer in scenario['remove'] as List? ?? const []) {
          _edit(body, pointer as String, remove: true);
        }
        (scenario['set'] as Map<String, Object?>? ?? const {})
            .forEach((pointer, value) => _edit(body, pointer, value: value));
        final expected = scenario['reader'] as Map<String, Object?>;
        final key = expected['requested_key'] as String;

        final malformed = <String>[];
        final flag = _parse(body, malformed: malformed).flags[key];

        switch (expected['error_code']) {
          case 'FLAG_NOT_FOUND':
            expect(flag, isNull);
          case 'PARSE_ERROR':
            expect(flag!.toJson(), {'key': key, 'enabled': false});
            expect(malformed, contains(key));
          case 'GENERAL':
            expect(getFeatureFlagValue(flag), isNull);
            expect(flag!.failed, isTrue);
            expect(flag.metadata?.payload, isNull);
            expect(flag.typedRecord!['value'], isNull);
          default:
            expect(getFeatureFlagValue(flag), expected['value']);
            expect(_payload(flag!), expected['legacy_payload']);
            if (flag.typedRecord case final record?) {
              expect((record['metadata'] as Map?)?['config_version'],
                  expected['config_version']);
            }
        }
      });
    }

    for (final scenario in (_fixture('v2_value_evaluation')['cases'] as List)
        .cast<Map<String, Object?>>()) {
      final expected = scenario['expected'] as Map<String, Object?>;
      if (expected['status'] != 'success') continue;
      test(scenario['id']!, () {
        final legacy = scenario['legacy'] as Map<String, Object?>;
        final flag = _parse({
          'flags': {
            'garden': {
              'value': expected['value'],
              'metadata': {'id': 401, 'config_version': 2, 'payload': null},
            },
          },
        }).flags['garden']!;
        expect(getFeatureFlagValue(flag), legacy['value']);
        expect(_payload(flag), legacy['payload']);
        expect(flag.typedRecord!['value'], expected['value']);
      });
    }
  });

  group('typed records', () {
    test('keep the value, reason and rule metadata', () {
      final flag = _parse({
        'flags': {
          'garden': {
            'key': 'another-key',
            'value': 'arm-value',
            'unknown': 1,
            'reason': {
              'code': 'experiment_split',
              'condition_index': 1.0,
              'description': 'Assigned',
            },
            'metadata': {
              'id': 12.0,
              'version': 8,
              'config_version': 2,
              'description': null,
              'payload': '{"a":1}',
              'has_experiment': true,
              'rule_type': 'experiment',
              'rule_id': 'rule-1',
              'variant_key': 'test',
              'forced_variant': true,
              'experiment_id': 9,
              'unknown': <Object?>[],
            },
          },
        },
      }).flags['garden']!;

      final stored = {
        'key': 'garden',
        'enabled': true,
        'variant': 'arm-value',
        'value': 'arm-value',
        'reason': {
          'code': 'experiment_split',
          'condition_index': 1,
          'description': 'Assigned',
        },
        'metadata': {
          'id': 12,
          'version': 8,
          'config_version': 2,
          'payload': '{"a":1}',
          'has_experiment': true,
          'rule_type': 'experiment',
          'rule_id': 'rule-1',
          'variant_key': 'test',
          'forced_variant': true,
        },
      };
      expect(flag.toJson(), stored);
      expect(PostHogFeatureFlagDetail.fromJson(stored).toJson(), stored);
      expect(flag.metadata!.id, 12);
      expect(flag.metadata!.hasExperiment, isTrue);
      expect(flag.reason!.description, 'Assigned');
    });

    for (final record in <Object?>[
      'on',
      null,
      <Object?>[],
      {
        'value': [1]
      },
      // What jsonDecode returns for a number such as 1e400.
      {'value': double.infinity},
      {
        'value': {'a': double.infinity}
      },
      {'value': true, 'key': 1},
      {'value': true, 'failed': 'no'},
      {'value': true, 'reason': 'text'},
      for (final reason in [
        {'code': 1},
        {'condition_index': 0.5},
        {'condition_index': true},
        {'description': false},
      ])
        {'value': true, 'reason': reason},
      {'value': true, 'metadata': <Object?>[]},
      for (final metadata in [
        {'id': '1'},
        {'version': 1.5},
        {'description': 1},
        {'has_experiment': 1},
        {'config_version': '2'},
        {'rule_type': 1},
        {'rule_id': 1},
        {'variant_key': 1},
        {'forced_variant': 'yes'},
        {'experiment_id': '1'},
      ])
        {'value': true, 'metadata': metadata},
    ]) {
      test('$record is unreadable and does not affect its sibling', () {
        final malformed = <String>[];
        final flags = _parse({
          'flags': {
            'garden': record,
            'sibling': {'value': 'blue'},
          },
        }, malformed: malformed)
            .flags;
        expect(malformed, ['garden']);
        expect(getFeatureFlagValue(flags['garden']), isFalse);
        expect(getFeatureFlagValue(flags['sibling']), 'blue');
      });
    }

    test('are told apart from older records', () {
      var untyped = 0;
      void onUntyped() => untyped++;
      const older = {'key': 'a', 'enabled': true, 'variant': 'blue'};

      _parse({
        'flags': {
          'a': {'value': null}
        }
      }, onUntyped: onUntyped);
      _parse({'flags': <String, Object?>{}}, onUntyped: onUntyped);
      expect(untyped, 0);

      final flag = _parse({
        'flags': {
          'a': {
            ...older,
            // An older record has no rule context, so this is not read.
            'metadata': {'id': 1, 'rule_type': 7},
          }
        }
      }, onUntyped: onUntyped)
          .flags['a']!;
      expect(flag.variant, 'blue');
      expect(flag.typedRecord, isNull);
      _parse({
        'featureFlags': {'a': true}
      }, onUntyped: onUntyped);
      expect(untyped, 2);
    });
  });

  group('client', () {
    late LocalPostHogServer server;

    setUp(() async => server = await LocalPostHogServer.start());

    void respond(Map<String, Object?> flags, {bool errors = false}) {
      server.respond = (_) => PostHogResponse.json(
          {'flags': flags, 'errorsWhileComputingFlags': errors});
    }

    test('requests v=4 and reads typed values, also after a restart', () async {
      final storage = tempStorage();
      final client = testClient(server, storage: storage);
      respond({
        'on': {
          'value': true,
          'metadata': {'payload': '"sent"'}
        },
        'off': {'value': false},
        'none': {'value': null},
        'text': {'value': 'blue'},
        'number': {
          'value': 1.5,
          'metadata': {'payload': '"ignored"'}
        },
        'object': {
          'value': {'columns': 2}
        },
        'failed': {
          'value': 'blue',
          'failed': true,
          'metadata': {'payload': '1'}
        },
      });
      await client.reloadFeatureFlagsAsync();
      expect(server.flagsRequests.single.query['v'], '4');

      for (final reader in [client, testClient(server, storage: storage)]) {
        expect({
          for (final result in reader.getAllFeatureFlagResults()!)
            result.key: [result.enabled, result.variant, result.payload],
        }, {
          'on': [true, null, 'sent'],
          'off': [false, null, null],
          'none': [false, null, null],
          'text': [true, 'blue', null],
          'number': [true, null, 1.5],
          'object': [
            true,
            null,
            {'columns': 2}
          ],
        });
        expect(reader.getFeatureFlag('failed', sendEvent: false), isNull);
      }
    });

    test('a typed and an older record send the same event', () async {
      const metadata = {
        'id': 5,
        'version': 3,
        'has_experiment': true,
        'payload': null
      };
      const reason = {'code': 'condition_match', 'description': 'Matched'};
      final events = <Map<String, Object?>>[];
      for (final record in [
        {
          'key': 'garden',
          'enabled': true,
          'variant': 'blue',
          'reason': reason,
          'metadata': metadata
        },
        {
          'key': 'garden',
          'value': 'blue',
          'reason': reason,
          'metadata': {...metadata, 'config_version': 2, 'rule_id': 'rule-1'}
        },
      ]) {
        final storage = tempStorage();
        final client = testClient(server, storage: storage);
        respond({'garden': record});
        await client.reloadFeatureFlagsAsync();
        expect(client.getFeatureFlag('garden'), 'blue');
        events.add({
          for (final MapEntry(:key, :value)
              in queuedPropsOf(storage, r'$feature_flag_called').entries)
            if (key.contains('feature')) key: value,
        });
      }
      expect(events.first[r'$feature_flag_reason'], 'Matched');
      expect(events.last, events.first);
    });

    test('on a partial response only a failed record keeps the cached value',
        () async {
      final client = testClient(server);
      respond({
        for (final key in ['failed', 'unreadable', 'absent'])
          key: {'value': 'blue'},
      });
      await client.reloadFeatureFlagsAsync();
      respond({
        'failed': {'value': null, 'failed': true},
        'unreadable': {
          'value': ['red']
        },
      }, errors: true);
      await client.reloadFeatureFlagsAsync();

      expect(client.getFeatureFlag('failed'), 'blue');
      expect(client.getFeatureFlag('unreadable'), isFalse);
      expect(client.getFeatureFlag('absent'), 'blue');
    });
  });
}
