
import 'dart:async';
import 'dart:collection';
import 'dart:math';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:sqflite_common/sqlite_api.dart';
import 'package:uuid/uuid.dart';

part 'src/local_store.dart';

const int maxSegmentEvents = 100;
const int maxSegmentPlaintextBytes = 512 * 1024;
const int _maxSafeInteger = 9007199254740991;
final BigInt _maxUint64 = (BigInt.one << 64) - BigInt.one;
final Uuid _uuidGenerator = Uuid();
final RegExp _uuidV5 = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-5[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}
  r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);
final RegExp _sequencePattern = RegExp(r'^[1-9][0-9]{0,19}$');
final RegExp _base64UrlPattern = RegExp(r'^[A-Za-z0-9_-]*$');

/// Produces the restricted RFC 8785-compatible JSON profile used by V1.
///
/// V1 deliberately permits only null, booleans, strings, arrays, objects and
/// safe integer numbers. Fractional or unsafe numbers must be represented as
/// decimal strings by the protocol.
String canonicalJson(Object? value) {
  return _canonicalJson(value, HashSet<Object>.identity());
}

String _canonicalJson(Object? value, Set<Object> ancestors) {
  if (value == null) return 'null';
  if (value is bool) return value ? 'true' : 'false';
  if (value is String) {
    _assertWellFormedUnicode(value, 'String');
    return jsonEncode(value);
  }
  if (value is int) {
    if (value.abs() > _maxSafeInteger) {
      throw ArgumentError.value(
        value,
        'value',
        'Integer exceeds the safe JSON range',
      );
    }
    return value == 0 ? '0' : value.toString();
  }
  if (value is double) {
    if (!value.isFinite ||
        value != value.truncateToDouble() ||
        value.abs() > _maxSafeInteger) {
      throw ArgumentError.value(
        value,
        'value',
        'Only safe integer JSON numbers are permitted',
      );
    }
    final integer = value.toInt();
    return integer == 0 ? '0' : integer.toString();
  }
  if (value is List) {
    if (!ancestors.add(value)) {
      throw ArgumentError('Circular JSON structure');
    }
    try {
      return '[${value.map((item) => _canonicalJson(item, ancestors)).join(',')}]';
    } finally {
      ancestors.remove(value);
    }
  }
  if (value is Map) {
    if (!ancestors.add(value)) {
      throw ArgumentError('Circular JSON structure');
    }
    try {
      final keys = <String>[];
      for (final key in value.keys) {
        if (key is! String) {
          throw ArgumentError('JSON object keys must be strings');
        }
        _assertWellFormedUnicode(key, 'Object key');
        keys.add(key);
      }
      keys.sort((a, b) => a.compareTo(b));
      final members = <String>[];
      for (final key in keys) {
        members.add(
          '${jsonEncode(key)}:${_canonicalJson(value[key], ancestors)}',
        );
      }
      return '{${members.join(',')}}';
    } finally {
      ancestors.remove(value);
    }
  }
  throw ArgumentError.value(value, 'value', 'Unsupported JSON value type');
}

void _assertWellFormedUnicode(String value, String label) {
  for (var i = 0; i < value.length; i++) {
    final code = value.codeUnitAt(i);
    if (code >= 0xd800 && code <= 0xdbff) {
      if (i + 1 >= value.length) {
        throw FormatException('$label contains an unpaired high surrogate');
      }
      final next = value.codeUnitAt(i + 1);
      if (next < 0xdc00 || next > 0xdfff) {
        throw FormatException('$label contains an unpaired high surrogate');
      }
      i++;
    } else if (code >= 0xdc00 && code <= 0xdfff) {
      throw FormatException('$label contains an unpaired low surrogate');
    }
  }
}

/// Encodes bytes as canonical, unpadded base64url.
String encodeBase64Url(List<int> bytes) {
  _validateBytes(bytes, 'bytes');
  return base64Url.encode(bytes).replaceAll('=', '');
}

/// Decodes canonical, unpadded base64url and rejects non-zero trailing bits.
Uint8List decodeBase64Url(String value) {
  if (!_base64UrlPattern.hasMatch(value) || value.length % 4 == 1) {
    throw const FormatException('Invalid unpadded base64url value');
  }
  final paddedLength = ((value.length + 3) ~/ 4) * 4;
  final decoded = base64Url.decode(value.padRight(paddedLength, '='));
  if (encodeBase64Url(decoded) != value) {
    throw const FormatException('Non-canonical base64url trailing bits');
  }
  return Uint8List.fromList(decoded);
}

void _validateBytes(List<int> bytes, String label) {
  for (final byte in bytes) {
    if (byte < 0 || byte > 255) {
      throw FormatException('$label contains a value outside the byte range');
    }
  }
}

BigInt _parseSequence(String value, String label) {
  if (!_sequencePattern.hasMatch(value)) {
    throw FormatException('Invalid $label');
  }
  final parsed = BigInt.parse(value);
  if (parsed > _maxUint64) {
    throw FormatException('$label exceeds uint64');
  }
  return parsed;
}

void _validateUuidV4(String value, String label) {
  if (!_uuidV4.hasMatch(value)) {
    throw FormatException('$label must be a canonical lowercase UUIDv4');
  }
}

/// Metadata authenticated as AES-GCM additional authenticated data.
class SegmentMetadata {
  SegmentMetadata({
    required this.spaceId,
    required this.deviceId,
    required this.segmentId,
    required this.firstSeq,
    required this.lastSeq,
    required this.eventCount,
  }) {
    _validateUuidV4(spaceId, 'space_id');
    _validateUuidV4(deviceId, 'device_id');
    _validateUuidV4(segmentId, 'segment_id');
    if (eventCount < 1 || eventCount > maxSegmentEvents) {
      throw const FormatException('Invalid event_count');
    }
    final first = _parseSequence(firstSeq, 'first_seq');
    final last = _parseSequence(lastSeq, 'last_seq');
    if (last < first) {
      throw const FormatException('last_seq precedes first_seq');
    }
    if (last - first + BigInt.one != BigInt.from(eventCount)) {
      throw const FormatException(
        'Sequence range is not contiguous with event_count',
      );
    }
  }

  final String spaceId;
  final String deviceId;
  final String segmentId;
  final String firstSeq;
  final String lastSeq;
  final int eventCount;

  Map<String, Object?> toAssociatedDataFields({required String keyId}) {
    return <String, Object?>{
      'protocol': 'frame-sync',
      'protocol_version': 1,
      'space_id': spaceId,
      'device_id': deviceId,
      'segment_id': segmentId,
      'first_seq': firstSeq,
      'last_seq': lastSeq,
      'event_count': eventCount,
      'key_id': keyId,
      'algorithm': 'A256GCM',
    };
  }
}

class DerivedSegmentKey {
  const DerivedSegmentKey({required this.bytes, required this.keyId});

  final Uint8List bytes;
  final String keyId;
}

/// Derives the per-space AES-256 key and stable key identifier.
Future<DerivedSegmentKey> deriveSegmentKey({
  required List<int> rootKey,
  required String spaceId,
}) async {
  _validateBytes(rootKey, 'Sync Space root key');
  if (rootKey.length != 32) {
    throw const FormatException('Sync Space root key must be exactly 32 bytes');
  }
  _validateUuidV4(spaceId, 'space_id');

  final hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
  final derived = await hkdf.deriveKey(
    secretKey: SecretKey(rootKey),
    nonce: utf8.encode(spaceId),
    info: utf8.encode('FRAME-Sync-V1/segment-encryption'),
  );
  final keyBytes = Uint8List.fromList(await derived.extractBytes());

  final digest = await Sha256().hash(rootKey);
  final keyId = digest.bytes
      .take(16)
      .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
      .join();

  return DerivedSegmentKey(bytes: keyBytes, keyId: keyId);
}

/// Immutable encrypted journal segment envelope.
class SegmentEnvelope {
  SegmentEnvelope._({
    required this.spaceId,
    required this.deviceId,
    required this.segmentId,
    required this.firstSeq,
    required this.lastSeq,
    required this.eventCount,
    required this.keyId,
    required this.nonce,
    required this.ciphertext,
  });

  final String spaceId;
  final String deviceId;
  final String segmentId;
  final String firstSeq;
  final String lastSeq;
  final int eventCount;
  final String keyId;
  final String nonce;
  final String ciphertext;

  factory SegmentEnvelope.fromJson(Map<String, Object?> json) {
    if (json['protocol'] != 'frame-sync' ||
        json['protocol_version'] != 1 ||
        json['algorithm'] != 'A256GCM') {
      throw const FormatException('Unsupported segment envelope');
    }
    final eventCount = json['event_count'];
    if (eventCount is! int) {
      throw const FormatException('Invalid event_count');
    }
    final values = <String, Object?>{
      'space_id': json['space_id'],
      'device_id': json['device_id'],
      'segment_id': json['segment_id'],
      'first_seq': json['first_seq'],
      'last_seq': json['last_seq'],
      'key_id': json['key_id'],
      'nonce': json['nonce'],
      'ciphertext': json['ciphertext'],
    };
    for (final entry in values.entries) {
      if (entry.value is! String) {
        throw FormatException('Invalid ${entry.key}');
      }
    }
    final envelope = SegmentEnvelope._(
      spaceId: values['space_id']! as String,
      deviceId: values['device_id']! as String,
      segmentId: values['segment_id']! as String,
      firstSeq: values['first_seq']! as String,
      lastSeq: values['last_seq']! as String,
      eventCount: eventCount,
      keyId: values['key_id']! as String,
      nonce: values['nonce']! as String,
      ciphertext: values['ciphertext']! as String,
    );
    envelope.validate();
    return envelope;
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'protocol': 'frame-sync',
    'protocol_version': 1,
    'space_id': spaceId,
    'device_id': deviceId,
    'segment_id': segmentId,
    'first_seq': firstSeq,
    'last_seq': lastSeq,
    'event_count': eventCount,
    'key_id': keyId,
    'algorithm': 'A256GCM',
    'nonce': nonce,
    'ciphertext': ciphertext,
  };

  Map<String, Object?> associatedDataFields() => <String, Object?>{
    'protocol': 'frame-sync',
    'protocol_version': 1,
    'space_id': spaceId,
    'device_id': deviceId,
    'segment_id': segmentId,
    'first_seq': firstSeq,
    'last_seq': lastSeq,
    'event_count': eventCount,
    'key_id': keyId,
    'algorithm': 'A256GCM',
  };

  void validate() {
    SegmentMetadata(
      spaceId: spaceId,
      deviceId: deviceId,
      segmentId: segmentId,
      firstSeq: firstSeq,
      lastSeq: lastSeq,
      eventCount: eventCount,
    );
    if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(keyId)) {
      throw const FormatException('Invalid key_id');
    }
    final nonceBytes = decodeBase64Url(nonce);
    if (nonce.length != 16 || nonceBytes.length != 12) {
      throw const FormatException('AES-GCM nonce must be 12 bytes');
    }
    if (ciphertext.isEmpty ||
        ciphertext.length > 699072 ||
        !_base64UrlPattern.hasMatch(ciphertext)) {
      throw const FormatException('Invalid ciphertext encoding or length');
    }
    final encryptedBytes = decodeBase64Url(ciphertext);
    if (encryptedBytes.length < 16) {
      throw const FormatException('AES-GCM ciphertext is shorter than its tag');
    }
    if (encryptedBytes.length > maxSegmentPlaintextBytes + 16) {
      throw const FormatException(
        'Segment ciphertext exceeds the 512 KiB plaintext limit',
      );
    }
  }
}

/// Encrypts an already-canonicalized segment payload.
///
/// The caller must persist the returned envelope bytes before attempting an
/// upload. Retries must reuse those exact bytes and must not encrypt again.
Future<SegmentEnvelope> encryptSegment({
  required List<int> rootKey,
  required SegmentMetadata metadata,
  required List<int> plaintext,
  List<int>? nonce,
}) async {
  _validateBytes(plaintext, 'Segment plaintext');
  if (plaintext.length > maxSegmentPlaintextBytes) {
    throw const FormatException('Segment plaintext exceeds 512 KiB');
  }

  final derived = await deriveSegmentKey(
    rootKey: rootKey,
    spaceId: metadata.spaceId,
  );
  final cipher = AesGcm.with256bits(nonceLength: 12);
  final nonceBytes = nonce == null
      ? cipher.newNonce()
      : Uint8List.fromList(nonce);
  if (nonceBytes.length != 12) {
    throw const FormatException('AES-GCM nonce must be exactly 12 bytes');
  }
  _validateBytes(nonceBytes, 'AES-GCM nonce');

  final aad = utf8.encode(
    canonicalJson(metadata.toAssociatedDataFields(keyId: derived.keyId)),
  );
  final secretBox = await cipher.encrypt(
    plaintext,
    secretKey: SecretKey(derived.bytes),
    nonce: nonceBytes,
    aad: aad,
  );
  final ciphertextAndTag = <int>[
    ...secretBox.cipherText,
    ...secretBox.mac.bytes,
  ];

  final envelope = SegmentEnvelope._(
    spaceId: metadata.spaceId,
    deviceId: metadata.deviceId,
    segmentId: metadata.segmentId,
    firstSeq: metadata.firstSeq,
    lastSeq: metadata.lastSeq,
    eventCount: metadata.eventCount,
    keyId: derived.keyId,
    nonce: encodeBase64Url(nonceBytes),
    ciphertext: encodeBase64Url(ciphertextAndTag),
  );
  envelope.validate();
  return envelope;
}

/// Authenticates and decrypts a V1 segment envelope.
Future<Uint8List> decryptSegment({
  required List<int> rootKey,
  required SegmentEnvelope envelope,
}) async {
  envelope.validate();
  final derived = await deriveSegmentKey(
    rootKey: rootKey,
    spaceId: envelope.spaceId,
  );
  if (derived.keyId != envelope.keyId) {
    throw const FormatException('Sync Space key ID mismatch');
  }

  final nonceBytes = decodeBase64Url(envelope.nonce);
  final ciphertextAndTag = decodeBase64Url(envelope.ciphertext);
  final tagOffset = ciphertextAndTag.length - 16;
  final secretBox = SecretBox(
    ciphertextAndTag.sublist(0, tagOffset),
    nonce: nonceBytes,
    mac: Mac(ciphertextAndTag.sublist(tagOffset)),
  );
  final aad = utf8.encode(canonicalJson(envelope.associatedDataFields()));
  final cleartext = await AesGcm.with256bits(
    nonceLength: 12,
  ).decrypt(secretBox, secretKey: SecretKey(derived.bytes), aad: aad);
  if (cleartext.length > maxSegmentPlaintextBytes) {
    throw const FormatException('Segment plaintext exceeds 512 KiB');
  }
  return Uint8List.fromList(cleartext);
}
,
);
final RegExp _uuidV4 = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);
final RegExp _sequencePattern = RegExp(r'^[1-9][0-9]{0,19}$');
final RegExp _base64UrlPattern = RegExp(r'^[A-Za-z0-9_-]*$');

/// Produces the restricted RFC 8785-compatible JSON profile used by V1.
///
/// V1 deliberately permits only null, booleans, strings, arrays, objects and
/// safe integer numbers. Fractional or unsafe numbers must be represented as
/// decimal strings by the protocol.
String canonicalJson(Object? value) {
  return _canonicalJson(value, HashSet<Object>.identity());
}

String _canonicalJson(Object? value, Set<Object> ancestors) {
  if (value == null) return 'null';
  if (value is bool) return value ? 'true' : 'false';
  if (value is String) {
    _assertWellFormedUnicode(value, 'String');
    return jsonEncode(value);
  }
  if (value is int) {
    if (value.abs() > _maxSafeInteger) {
      throw ArgumentError.value(
        value,
        'value',
        'Integer exceeds the safe JSON range',
      );
    }
    return value == 0 ? '0' : value.toString();
  }
  if (value is double) {
    if (!value.isFinite ||
        value != value.truncateToDouble() ||
        value.abs() > _maxSafeInteger) {
      throw ArgumentError.value(
        value,
        'value',
        'Only safe integer JSON numbers are permitted',
      );
    }
    final integer = value.toInt();
    return integer == 0 ? '0' : integer.toString();
  }
  if (value is List) {
    if (!ancestors.add(value)) {
      throw ArgumentError('Circular JSON structure');
    }
    try {
      return '[${value.map((item) => _canonicalJson(item, ancestors)).join(',')}]';
    } finally {
      ancestors.remove(value);
    }
  }
  if (value is Map) {
    if (!ancestors.add(value)) {
      throw ArgumentError('Circular JSON structure');
    }
    try {
      final keys = <String>[];
      for (final key in value.keys) {
        if (key is! String) {
          throw ArgumentError('JSON object keys must be strings');
        }
        _assertWellFormedUnicode(key, 'Object key');
        keys.add(key);
      }
      keys.sort((a, b) => a.compareTo(b));
      final members = <String>[];
      for (final key in keys) {
        members.add(
          '${jsonEncode(key)}:${_canonicalJson(value[key], ancestors)}',
        );
      }
      return '{${members.join(',')}}';
    } finally {
      ancestors.remove(value);
    }
  }
  throw ArgumentError.value(value, 'value', 'Unsupported JSON value type');
}

void _assertWellFormedUnicode(String value, String label) {
  for (var i = 0; i < value.length; i++) {
    final code = value.codeUnitAt(i);
    if (code >= 0xd800 && code <= 0xdbff) {
      if (i + 1 >= value.length) {
        throw FormatException('$label contains an unpaired high surrogate');
      }
      final next = value.codeUnitAt(i + 1);
      if (next < 0xdc00 || next > 0xdfff) {
        throw FormatException('$label contains an unpaired high surrogate');
      }
      i++;
    } else if (code >= 0xdc00 && code <= 0xdfff) {
      throw FormatException('$label contains an unpaired low surrogate');
    }
  }
}

/// Encodes bytes as canonical, unpadded base64url.
String encodeBase64Url(List<int> bytes) {
  _validateBytes(bytes, 'bytes');
  return base64Url.encode(bytes).replaceAll('=', '');
}

/// Decodes canonical, unpadded base64url and rejects non-zero trailing bits.
Uint8List decodeBase64Url(String value) {
  if (!_base64UrlPattern.hasMatch(value) || value.length % 4 == 1) {
    throw const FormatException('Invalid unpadded base64url value');
  }
  final paddedLength = ((value.length + 3) ~/ 4) * 4;
  final decoded = base64Url.decode(value.padRight(paddedLength, '='));
  if (encodeBase64Url(decoded) != value) {
    throw const FormatException('Non-canonical base64url trailing bits');
  }
  return Uint8List.fromList(decoded);
}

void _validateBytes(List<int> bytes, String label) {
  for (final byte in bytes) {
    if (byte < 0 || byte > 255) {
      throw FormatException('$label contains a value outside the byte range');
    }
  }
}

BigInt _parseSequence(String value, String label) {
  if (!_sequencePattern.hasMatch(value)) {
    throw FormatException('Invalid $label');
  }
  final parsed = BigInt.parse(value);
  if (parsed > _maxUint64) {
    throw FormatException('$label exceeds uint64');
  }
  return parsed;
}

void _validateUuidV4(String value, String label) {
  if (!_uuidV4.hasMatch(value)) {
    throw FormatException('$label must be a canonical lowercase UUIDv4');
  }
}

/// Metadata authenticated as AES-GCM additional authenticated data.
class SegmentMetadata {
  SegmentMetadata({
    required this.spaceId,
    required this.deviceId,
    required this.segmentId,
    required this.firstSeq,
    required this.lastSeq,
    required this.eventCount,
  }) {
    _validateUuidV4(spaceId, 'space_id');
    _validateUuidV4(deviceId, 'device_id');
    _validateUuidV4(segmentId, 'segment_id');
    if (eventCount < 1 || eventCount > maxSegmentEvents) {
      throw const FormatException('Invalid event_count');
    }
    final first = _parseSequence(firstSeq, 'first_seq');
    final last = _parseSequence(lastSeq, 'last_seq');
    if (last < first) {
      throw const FormatException('last_seq precedes first_seq');
    }
    if (last - first + BigInt.one != BigInt.from(eventCount)) {
      throw const FormatException(
        'Sequence range is not contiguous with event_count',
      );
    }
  }

  final String spaceId;
  final String deviceId;
  final String segmentId;
  final String firstSeq;
  final String lastSeq;
  final int eventCount;

  Map<String, Object?> toAssociatedDataFields({required String keyId}) {
    return <String, Object?>{
      'protocol': 'frame-sync',
      'protocol_version': 1,
      'space_id': spaceId,
      'device_id': deviceId,
      'segment_id': segmentId,
      'first_seq': firstSeq,
      'last_seq': lastSeq,
      'event_count': eventCount,
      'key_id': keyId,
      'algorithm': 'A256GCM',
    };
  }
}

class DerivedSegmentKey {
  const DerivedSegmentKey({required this.bytes, required this.keyId});

  final Uint8List bytes;
  final String keyId;
}

/// Derives the per-space AES-256 key and stable key identifier.
Future<DerivedSegmentKey> deriveSegmentKey({
  required List<int> rootKey,
  required String spaceId,
}) async {
  _validateBytes(rootKey, 'Sync Space root key');
  if (rootKey.length != 32) {
    throw const FormatException('Sync Space root key must be exactly 32 bytes');
  }
  _validateUuidV4(spaceId, 'space_id');

  final hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
  final derived = await hkdf.deriveKey(
    secretKey: SecretKey(rootKey),
    nonce: utf8.encode(spaceId),
    info: utf8.encode('FRAME-Sync-V1/segment-encryption'),
  );
  final keyBytes = Uint8List.fromList(await derived.extractBytes());

  final digest = await Sha256().hash(rootKey);
  final keyId = digest.bytes
      .take(16)
      .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
      .join();

  return DerivedSegmentKey(bytes: keyBytes, keyId: keyId);
}

/// Immutable encrypted journal segment envelope.
class SegmentEnvelope {
  SegmentEnvelope._({
    required this.spaceId,
    required this.deviceId,
    required this.segmentId,
    required this.firstSeq,
    required this.lastSeq,
    required this.eventCount,
    required this.keyId,
    required this.nonce,
    required this.ciphertext,
  });

  final String spaceId;
  final String deviceId;
  final String segmentId;
  final String firstSeq;
  final String lastSeq;
  final int eventCount;
  final String keyId;
  final String nonce;
  final String ciphertext;

  factory SegmentEnvelope.fromJson(Map<String, Object?> json) {
    if (json['protocol'] != 'frame-sync' ||
        json['protocol_version'] != 1 ||
        json['algorithm'] != 'A256GCM') {
      throw const FormatException('Unsupported segment envelope');
    }
    final eventCount = json['event_count'];
    if (eventCount is! int) {
      throw const FormatException('Invalid event_count');
    }
    final values = <String, Object?>{
      'space_id': json['space_id'],
      'device_id': json['device_id'],
      'segment_id': json['segment_id'],
      'first_seq': json['first_seq'],
      'last_seq': json['last_seq'],
      'key_id': json['key_id'],
      'nonce': json['nonce'],
      'ciphertext': json['ciphertext'],
    };
    for (final entry in values.entries) {
      if (entry.value is! String) {
        throw FormatException('Invalid ${entry.key}');
      }
    }
    final envelope = SegmentEnvelope._(
      spaceId: values['space_id']! as String,
      deviceId: values['device_id']! as String,
      segmentId: values['segment_id']! as String,
      firstSeq: values['first_seq']! as String,
      lastSeq: values['last_seq']! as String,
      eventCount: eventCount,
      keyId: values['key_id']! as String,
      nonce: values['nonce']! as String,
      ciphertext: values['ciphertext']! as String,
    );
    envelope.validate();
    return envelope;
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'protocol': 'frame-sync',
    'protocol_version': 1,
    'space_id': spaceId,
    'device_id': deviceId,
    'segment_id': segmentId,
    'first_seq': firstSeq,
    'last_seq': lastSeq,
    'event_count': eventCount,
    'key_id': keyId,
    'algorithm': 'A256GCM',
    'nonce': nonce,
    'ciphertext': ciphertext,
  };

  Map<String, Object?> associatedDataFields() => <String, Object?>{
    'protocol': 'frame-sync',
    'protocol_version': 1,
    'space_id': spaceId,
    'device_id': deviceId,
    'segment_id': segmentId,
    'first_seq': firstSeq,
    'last_seq': lastSeq,
    'event_count': eventCount,
    'key_id': keyId,
    'algorithm': 'A256GCM',
  };

  void validate() {
    SegmentMetadata(
      spaceId: spaceId,
      deviceId: deviceId,
      segmentId: segmentId,
      firstSeq: firstSeq,
      lastSeq: lastSeq,
      eventCount: eventCount,
    );
    if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(keyId)) {
      throw const FormatException('Invalid key_id');
    }
    final nonceBytes = decodeBase64Url(nonce);
    if (nonce.length != 16 || nonceBytes.length != 12) {
      throw const FormatException('AES-GCM nonce must be 12 bytes');
    }
    if (ciphertext.isEmpty ||
        ciphertext.length > 699072 ||
        !_base64UrlPattern.hasMatch(ciphertext)) {
      throw const FormatException('Invalid ciphertext encoding or length');
    }
    final encryptedBytes = decodeBase64Url(ciphertext);
    if (encryptedBytes.length < 16) {
      throw const FormatException('AES-GCM ciphertext is shorter than its tag');
    }
    if (encryptedBytes.length > maxSegmentPlaintextBytes + 16) {
      throw const FormatException(
        'Segment ciphertext exceeds the 512 KiB plaintext limit',
      );
    }
  }
}

/// Encrypts an already-canonicalized segment payload.
///
/// The caller must persist the returned envelope bytes before attempting an
/// upload. Retries must reuse those exact bytes and must not encrypt again.
Future<SegmentEnvelope> encryptSegment({
  required List<int> rootKey,
  required SegmentMetadata metadata,
  required List<int> plaintext,
  List<int>? nonce,
}) async {
  _validateBytes(plaintext, 'Segment plaintext');
  if (plaintext.length > maxSegmentPlaintextBytes) {
    throw const FormatException('Segment plaintext exceeds 512 KiB');
  }

  final derived = await deriveSegmentKey(
    rootKey: rootKey,
    spaceId: metadata.spaceId,
  );
  final cipher = AesGcm.with256bits(nonceLength: 12);
  final nonceBytes = nonce == null
      ? cipher.newNonce()
      : Uint8List.fromList(nonce);
  if (nonceBytes.length != 12) {
    throw const FormatException('AES-GCM nonce must be exactly 12 bytes');
  }
  _validateBytes(nonceBytes, 'AES-GCM nonce');

  final aad = utf8.encode(
    canonicalJson(metadata.toAssociatedDataFields(keyId: derived.keyId)),
  );
  final secretBox = await cipher.encrypt(
    plaintext,
    secretKey: SecretKey(derived.bytes),
    nonce: nonceBytes,
    aad: aad,
  );
  final ciphertextAndTag = <int>[
    ...secretBox.cipherText,
    ...secretBox.mac.bytes,
  ];

  final envelope = SegmentEnvelope._(
    spaceId: metadata.spaceId,
    deviceId: metadata.deviceId,
    segmentId: metadata.segmentId,
    firstSeq: metadata.firstSeq,
    lastSeq: metadata.lastSeq,
    eventCount: metadata.eventCount,
    keyId: derived.keyId,
    nonce: encodeBase64Url(nonceBytes),
    ciphertext: encodeBase64Url(ciphertextAndTag),
  );
  envelope.validate();
  return envelope;
}

/// Authenticates and decrypts a V1 segment envelope.
Future<Uint8List> decryptSegment({
  required List<int> rootKey,
  required SegmentEnvelope envelope,
}) async {
  envelope.validate();
  final derived = await deriveSegmentKey(
    rootKey: rootKey,
    spaceId: envelope.spaceId,
  );
  if (derived.keyId != envelope.keyId) {
    throw const FormatException('Sync Space key ID mismatch');
  }

  final nonceBytes = decodeBase64Url(envelope.nonce);
  final ciphertextAndTag = decodeBase64Url(envelope.ciphertext);
  final tagOffset = ciphertextAndTag.length - 16;
  final secretBox = SecretBox(
    ciphertextAndTag.sublist(0, tagOffset),
    nonce: nonceBytes,
    mac: Mac(ciphertextAndTag.sublist(tagOffset)),
  );
  final aad = utf8.encode(canonicalJson(envelope.associatedDataFields()));
  final cleartext = await AesGcm.with256bits(
    nonceLength: 12,
  ).decrypt(secretBox, secretKey: SecretKey(derived.bytes), aad: aad);
  if (cleartext.length > maxSegmentPlaintextBytes) {
    throw const FormatException('Segment plaintext exceeds 512 KiB');
  }
  return Uint8List.fromList(cleartext);
}
