import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:frame_sync/frame_sync.dart';
import 'package:test/test.dart';

late Map<String, dynamic> fixture;
late Map<String, dynamic> associatedFields;
late List<int> rootKey;

List<int> _hexBytes(String value) {
  return List<int>.generate(
    value.length ~/ 2,
    (index) => int.parse(value.substring(index * 2, index * 2 + 2), radix: 16),
  );
}

SegmentMetadata _metadata({
  String? firstSeq,
  String? lastSeq,
  int? eventCount,
}) {
  return SegmentMetadata(
    spaceId: associatedFields['space_id'] as String,
    deviceId: associatedFields['device_id'] as String,
    segmentId: associatedFields['segment_id'] as String,
    firstSeq: firstSeq ?? associatedFields['first_seq'] as String,
    lastSeq: lastSeq ?? associatedFields['last_seq'] as String,
    eventCount: eventCount ?? associatedFields['event_count'] as int,
  );
}

void main() {
  setUpAll(() async {
    fixture =
        jsonDecode(
              await File(
                '../../docs/sync/fixtures/crypto-segment-v1.json',
              ).readAsString(),
            )
            as Map<String, dynamic>;
    associatedFields =
        fixture['associated_data']['fields'] as Map<String, dynamic>;
    rootKey = _hexBytes(fixture['derivation']['ikm_root_key_hex'] as String);
  });

  test(
    'restricted JCS output matches the shared AAD and plaintext fixtures',
    () {
      expect(
        canonicalJson(associatedFields),
        fixture['associated_data']['jcs_utf8'],
      );
      final payload = jsonDecode(fixture['plaintext']['jcs_utf8'] as String);
      expect(canonicalJson(payload), fixture['plaintext']['jcs_utf8']);
      expect(canonicalJson(1.0), '1');
      expect(() => canonicalJson(1.5), throwsArgumentError);
      expect(() => canonicalJson(9007199254740992), throwsArgumentError);
    },
  );

  test('base64url codec uses canonical unpadded encoding', () {
    final nonce = List<int>.generate(12, (index) => index);
    final encoded = fixture['encryption']['nonce_base64url'] as String;
    expect(encodeBase64Url(nonce), encoded);
    expect(decodeBase64Url(encoded), nonce);
    expect(() => decodeBase64Url('AA=='), throwsFormatException);
    expect(() => decodeBase64Url('AB'), throwsFormatException);
  });

  test('HKDF-SHA-256 and key identifier match the shared fixture', () async {
    final result = await deriveSegmentKey(
      rootKey: rootKey,
      spaceId: associatedFields['space_id'] as String,
    );
    expect(
      result.bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join(),
      fixture['derivation']['derived_key_hex'],
    );
    expect(result.keyId, fixture['derivation']['key_id']);
  });

  test(
    'AES-256-GCM encryption matches the deterministic wire vector',
    () async {
      final plaintext = utf8.encode(fixture['plaintext']['jcs_utf8'] as String);
      final nonce = decodeBase64Url(
        fixture['encryption']['nonce_base64url'] as String,
      );
      final envelope = await encryptSegment(
        rootKey: rootKey,
        metadata: _metadata(),
        plaintext: plaintext,
        nonce: nonce,
      );
      expect(envelope.toJson(), fixture['expected_envelope']);
    },
  );

  test('Dart decrypts the shared JavaScript AES-GCM fixture', () async {
    final expected = fixture['expected_envelope'] as Map<String, dynamic>;
    final envelope = SegmentEnvelope.fromJson(
      Map<String, Object?>.from(expected),
    );
    final cleartext = await decryptSegment(
      rootKey: rootKey,
      envelope: envelope,
    );
    expect(utf8.decode(cleartext), fixture['plaintext']['jcs_utf8']);
  });

  test('segment metadata requires a contiguous uint64 sequence range', () {
    expect(
      () => _metadata(firstSeq: '1', lastSeq: '3', eventCount: 2),
      throwsFormatException,
    );
    expect(
      () => _metadata(
        firstSeq: '18446744073709551616',
        lastSeq: '18446744073709551616',
        eventCount: 1,
      ),
      throwsFormatException,
    );
  });

  test('plaintext hard limit is enforced before encryption', () async {
    await expectLater(
      encryptSegment(
        rootKey: rootKey,
        metadata: _metadata(),
        plaintext: Uint8List(maxSegmentPlaintextBytes + 1),
      ),
      throwsFormatException,
    );
  });

  test('AES-GCM authentication rejects altered envelope metadata', () async {
    final expected = fixture['expected_envelope'] as Map<String, dynamic>;
    final json = Map<String, Object?>.from(expected);
    json['device_id'] = '77777777-7777-4777-8777-bbbbbbbbbbbb';
    final altered = SegmentEnvelope.fromJson(json);
    await expectLater(
      decryptSegment(rootKey: rootKey, envelope: altered),
      throwsA(anything),
    );
  });

  test('a different root key is rejected before decrypting', () async {
    final expected = fixture['expected_envelope'] as Map<String, dynamic>;
    final envelope = SegmentEnvelope.fromJson(
      Map<String, Object?>.from(expected),
    );
    await expectLater(
      decryptSegment(rootKey: List<int>.filled(32, 0x42), envelope: envelope),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'message',
          contains('key ID mismatch'),
        ),
      ),
    );
  });
}

