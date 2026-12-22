import 'dart:collection';
import 'dart:convert';

import '../logger.dart';

/// Removes trailing slashes from a URL.
String removeTrailingSlash(String url) {
  return url.replaceAll(RegExp(r'/+$'), '');
}

/// Returns current time as ISO 8601 string.
String currentISOTime() => DateTime.now().toUtc().toIso8601String();

/// Retries an async function with configurable options.
///
/// Waits [retryDelay] before every retry, or, with [maxRetryDelay], doubles
/// it for each retry after the first up to [maxRetryDelay].
Future<T> retriable<T>(
  Future<T> Function() fn, {
  required int retryCount,
  required Duration retryDelay,
  required bool Function(Object) retryCheck,
  Duration? maxRetryDelay,
}) async {
  Object? lastError;

  for (var i = 0; i < retryCount + 1; i++) {
    if (i > 0) {
      await Future.delayed(maxRetryDelay == null
          ? retryDelay
          : _backoffDelay(retryDelay, i, maxRetryDelay));
    }

    try {
      return await fn();
    } catch (e) {
      lastError = e;
      if (!retryCheck(e)) {
        rethrow;
      }
    }
  }

  throw lastError!;
}

/// Returns [value] as a new structure that `jsonEncode` accepts.
///
/// Non-finite doubles become null. A [DateTime] becomes its ISO 8601 string
/// in UTC and a [Uri] its string. A [Set] and a [Queue] become arrays of
/// their elements, as the capture spec requires.
/// Other values JSON cannot represent are converted like `jsonEncode` does,
/// through their `toJson()`, or else sent as their `toString()` with a
/// warning to [logger]. Map keys become strings. With [dropNullMembers],
/// map entries whose converted value is null are left out at every level,
/// while list elements keep their positions.
Object? toJsonValue(Object? value, CoreLogger logger,
    {bool dropNullMembers = false}) {
  // The maps and lists being converted: one that contains itself goes to
  // the fallback below, which reports it, instead of recursing forever.
  final converting = Set<Object>.identity();

  Object? convert(Object? value) {
    switch (value) {
      case null || bool() || String() || int() || double(isFinite: true):
        return value;
      case double():
        return null;
      case final DateTime date:
        return date.toUtc().toIso8601String();
      case final Uri uri:
        return uri.toString();
      case final Map map:
        if (!converting.add(map)) break;
        try {
          return {
            for (final MapEntry(:key, value: member) in map.entries)
              if (convert(member) case final converted
                  when converted != null || !dropNullMembers)
                '$key': converted,
          };
        } finally {
          converting.remove(map);
        }
      case final List list:
        if (!converting.add(list)) break;
        try {
          return [for (final element in list) convert(element)];
        } finally {
          converting.remove(list);
        }
      // `jsonEncode` rejects both, so without this they would go out as their
      // `toString()`, such as "{a, b}", instead of the array the spec asks for.
      case Set() || Queue():
        final elements = value as Iterable;
        if (!converting.add(elements)) break;
        try {
          return [for (final element in elements) convert(element)];
        } finally {
          converting.remove(elements);
        }
    }
    try {
      return convert(jsonDecode(jsonEncode(value)));
    } on JsonUnsupportedObjectError {
      logger.warn('Sending a property value of type ${value.runtimeType} as '
          'its toString(): it cannot be JSON-encoded.');
      return value.toString();
    }
  }

  return convert(value);
}

/// [value] with each lone UTF-16 surrogate replaced by U+FFFD, or [value]
/// itself when it has none. `jsonEncode` writes a lone surrogate as a
/// `\ud800` escape, which capture v1 rejects in a top-level field.
String toWellFormed(String value) {
  List<int>? units;
  for (var i = 0; i < value.length; i++) {
    final unit = value.codeUnitAt(i);
    if (unit & 0xF800 != 0xD800) continue;
    if (unit < 0xDC00 &&
        i + 1 < value.length &&
        value.codeUnitAt(i + 1) & 0xFC00 == 0xDC00) {
      i++;
      continue;
    }
    (units ??= List.of(value.codeUnits))[i] = 0xFFFD;
  }
  return units == null ? value : String.fromCharCodes(units);
}

final _loneSurrogateEscape = RegExp(r'\\ud[89a-f]');

/// `jsonEncode(value)` with each lone UTF-16 surrogate replaced by U+FFFD.
/// `jsonEncode` escapes only lone surrogates as `\udXXX`, so [value] is
/// copied and re-encoded only when the first encoding has such an escape.
String jsonEncodeWellFormed(Object? value) {
  final json = jsonEncode(value);
  return json.contains(_loneSurrogateEscape)
      ? jsonEncode(_toWellFormedJson(value))
      : json;
}

Object? _toWellFormedJson(Object? value) => switch (value) {
      final String string => toWellFormed(string),
      final Map map => {
          for (final MapEntry(:key, :value) in map.entries)
            toWellFormed('$key'): _toWellFormedJson(value),
        },
      final List list => [
          for (final element in list) _toWellFormedJson(element)
        ],
      _ => value,
    };

/// [toJsonValue] for a map, typed as the JSON object it becomes.
Map<String, Object?> toJsonMap(Map<Object?, Object?> map, CoreLogger logger) =>
    toJsonValue(map, logger) as Map<String, Object?>;

/// Returns a single-entry map if [value] is non-null, empty map otherwise.
Map<String, Object?> maybeAdd(String key, Object? value) {
  if (value != null) {
    return {key: value};
  }
  return {};
}

/// Recursively sorts all keys in a map for deterministic serialization.
/// Uses [SplayTreeMap] which maintains keys in sorted order.
Object? deepSortKeys(Object? value) {
  if (value is Map) {
    // Nested maps often arrive untyped (map literals, jsonDecode output),
    // so entries are copied over instead of casting the whole map.
    final sorted = SplayTreeMap<String, Object?>();
    for (final entry in value.entries) {
      sorted['${entry.key}'] = deepSortKeys(entry.value);
    }
    return sorted;
  }
  if (value is List) {
    return value.map(deepSortKeys).toList();
  }
  return value;
}

/// Creates a deterministic hash string from distinct_id and person properties.
String getPersonPropertiesHash(
  String distinctId,
  Map<String, Object?>? userPropertiesToSet,
  Map<String, Object?>? userPropertiesToSetOnce,
) {
  return jsonEncode({
    'distinct_id': distinctId,
    'userPropertiesToSet':
        userPropertiesToSet != null ? deepSortKeys(userPropertiesToSet) : null,
    'userPropertiesToSetOnce': userPropertiesToSetOnce != null
        ? deepSortKeys(userPropertiesToSetOnce)
        : null,
  });
}

/// [initial] doubled for each retry after the first, capped at [max].
Duration _backoffDelay(Duration initial, int retry, Duration max) {
  var delay = initial;
  for (var i = 1; i < retry && delay < max; i++) {
    delay *= 2;
  }
  return delay < max ? delay : max;
}
