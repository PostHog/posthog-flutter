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
/// becomes a disabled flag, and [onUnreadable] gets the reason.
Map<String, Object?> readTypedFlagRecord(
  String key,
  Object? raw, {
  required void Function(Object error) onUnreadable,
}) {
  try {
    return _readRecord(key, raw);
  } catch (e) {
    // Not only a FormatException: encoding a payload throws an Error for a
    // number beyond the double range or a value nested too deeply.
    onUnreadable(e);
    return {'key': key, 'enabled': false};
  }
}

Map<String, Object?> _readRecord(String key, Object? raw) {
  final record = _object(raw, 'record');
  if (record == null) throw const FormatException('record is null');

  // The flag key is the record's map key. A string `key` that differs from it
  // is ignored.
  _field<String>(record, 'key');
  final value = record['value'];
  if (value != null &&
      value is! bool &&
      value is! String &&
      value is! num &&
      value is! Map) {
    throw const FormatException('value has the wrong type');
  }
  final failed = _field<bool>(record, 'failed') ?? false;

  final reason = _object(record['reason'], 'reason');
  final metadata = _object(record['metadata'], 'metadata');
  if (metadata != null) _integer(metadata, 'experiment_id');

  final reasonFields = reason == null
      ? null
      : {
          ..._present('code', _field<String>(reason, 'code')),
          ..._present('condition_index', _integer(reason, 'condition_index')),
          ..._present('description', _field<String>(reason, 'description')),
        };
  final metadataFields = {
    if (metadata != null) ...{
      ..._present('id', _integer(metadata, 'id')),
      ..._present('version', _integer(metadata, 'version')),
      ..._present('description', _field<String>(metadata, 'description')),
      ..._present('has_experiment', _field<bool>(metadata, 'has_experiment')),
      ..._present('config_version', _integer(metadata, 'config_version')),
      ..._present('rule_type', _field<String>(metadata, 'rule_type')),
      ..._present('rule_id', _field<String>(metadata, 'rule_id')),
      ..._present('variant_key', _field<String>(metadata, 'variant_key')),
      ..._present('forced_variant', _field<bool>(metadata, 'forced_variant')),
    },
    // A failed record has no value, so it has no payload.
    if (!failed) ..._present('payload', _payload(value, metadata?['payload'])),
  };

  return {
    'key': key,
    'enabled': !failed && value != null && value != false,
    if (!failed && value is String) 'variant': value,
    'value': failed ? null : value,
    ..._present('reason', reasonFields),
    if (metadata != null || metadataFields.isNotEmpty)
      'metadata': metadataFields,
    if (failed) 'failed': true,
  };
}

/// The serialized payload of a flag. A number or object value is its own
/// payload, and one sent beside it is ignored.
String? _payload(Object? value, Object? sent) {
  if (value is num || value is Map) return jsonEncode(value);
  return sent == null || sent is String ? sent as String? : jsonEncode(sent);
}

Map<String, Object?> _present(String name, Object? value) =>
    {if (value != null) name: value};

Map<String, Object?>? _object(Object? raw, String name) {
  if (raw is Map<String, Object?>?) return raw;
  throw FormatException('$name has the wrong type');
}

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
