import 'dart:convert' show jsonEncode;

/// Whether [raw] is a flag record from a server that does not serve
/// `/flags/?v=4`: it has `enabled` and `variant` instead of a typed `value`.
/// A null `value` is a typed value.
bool isUntypedFlagRecord(Object? raw) =>
    raw is Map && !raw.containsKey('value');

/// Reads a typed `/flags/?v=4` record into the form it is stored in.
///
/// A typed record carries one `value` (boolean, string, number, object or
/// null). The getters and events read `enabled`, `variant` and the payload,
/// so those are derived from it: a boolean as is, a string as the variant,
/// null as disabled, and a number or object as enabled with the value as its
/// JSON payload. The typed value and rule metadata are kept beside them.
///
/// A record with a known field of the wrong JSON type can't be read. It
/// becomes a disabled flag, and [onMalformed] gets the reason.
Map<String, Object?> readTypedFlagRecord(
  String key,
  Object? raw, {
  required void Function(String key, Object error) onMalformed,
}) {
  try {
    return _readRecord(key, raw);
  } catch (e) {
    // Not only a FormatException: encoding a payload throws an Error for a
    // number beyond the double range or a value nested too deeply.
    onMalformed(key, e);
    return {'key': key, 'enabled': false};
  }
}

Map<String, Object?> _readRecord(String key, Object? record) {
  if (record is! Map<String, Object?>) {
    throw const FormatException('record is not an object');
  }
  // The flag key is the record's map key. A string `key` that differs from it
  // is ignored.
  _field<String>(record, 'key');
  // The only JSON type a value can't have.
  if (record['value'] is List) {
    throw const FormatException('value has the wrong type');
  }
  final failed = _field<bool>(record, 'failed') ?? false;
  final value = failed ? null : record['value'];

  final reason = _field<Map<String, Object?>>(record, 'reason');
  final metadata = _field<Map<String, Object?>>(record, 'metadata');
  if (metadata != null) _integer(metadata, 'experiment_id');

  final metadataFields = _withoutNulls({
    if (metadata != null) ...{
      'id': _integer(metadata, 'id'),
      'version': _integer(metadata, 'version'),
      'description': _field<String>(metadata, 'description'),
      'has_experiment': _field<bool>(metadata, 'has_experiment'),
      'config_version': _integer(metadata, 'config_version'),
      'rule_type': _field<String>(metadata, 'rule_type'),
      'rule_id': _field<String>(metadata, 'rule_id'),
      'variant_key': _field<String>(metadata, 'variant_key'),
      'forced_variant': _field<bool>(metadata, 'forced_variant'),
    },
    // A failed record has no value, so it has no payload.
    if (!failed) 'payload': _payload(value, metadata?['payload']),
  });

  return {
    'key': key,
    'enabled': value != null && value != false,
    if (value is String) 'variant': value,
    'value': value,
    if (reason != null)
      'reason': _withoutNulls({
        'code': _field<String>(reason, 'code'),
        'condition_index': _integer(reason, 'condition_index'),
        'description': _field<String>(reason, 'description'),
      }),
    if (metadata != null || metadataFields.isNotEmpty)
      'metadata': metadataFields,
    if (failed) 'failed': true,
  };
}

/// The serialized payload of a flag. A number or object value is its own
/// payload, and one sent beside it is ignored.
String? _payload(Object? value, Object? sent) {
  if (value is num || value is Map) return jsonEncode(value);
  if (sent is String?) return sent;
  return jsonEncode(sent);
}

Map<String, Object?> _withoutNulls(Map<String, Object?> fields) =>
    fields..removeWhere((_, value) => value == null);

/// The field [name] of [object], or null when it is absent or null.
T? _field<T extends Object>(Map<String, Object?> object, String name) {
  final value = object[name];
  if (value is T?) return value;
  throw FormatException('$name has the wrong type');
}

/// JSON has one number type, so an integral number such as `2.0` is an
/// integer.
int? _integer(Map<String, Object?> object, String name) {
  final value = _field<num>(object, name);
  if (value == null) return null;
  if (value % 1 != 0) throw FormatException('$name is not an integer');
  return value.toInt();
}
