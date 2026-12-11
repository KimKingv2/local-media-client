
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:frame_sync/frame_sync.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:test/test.dart';

const String localDeviceId = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const String remoteDeviceId = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
const String anotherDeviceId = 'cccccccc-cccc-4ccc-8ccc-cccccccccccc';
const String spaceId = 'dddddddd-dddd-4ddd-8ddd-dddddddddddd';
const List<int> rootKey = <int>[
  0x00,
  0x01,
  0x02,
  0x03,
  0x04,
  0x05,
  0x06,
  0x07,
  0x08,
  0x09,
  0x0a,
  0x0b,
  0x0c,
  0x0d,
  0x0e,
  0x0f,
  0x10,
  0x11,
  0x12,
  0x13,
  0x14,
  0x15,
  0x16,
  0x17,
  0x18,
  0x19,
  0x1a,
  0x1b,
  0x1c,
  0x1d,
  0x1e,
  0x1f,
];

late Database database;

void main() {
  setUpAll(sqfliteFfiInit);
  setUp(() async {
    database = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await FrameSyncLocalStore.createSchema(database);
    await database.transaction(
      (transaction) => FrameSyncLocalStore.initializeLocalDevice(
        transaction,
        deviceId: localDeviceId,
        now: DateTime.utc(2026, 12, 11),
      ),
    );
  });
  tearDown(() async {
    await database.close();
  });

  test('schema creation is additive and idempotent', () async {
    await FrameSyncLocalStore.createSchema(database);
    final tables = await database.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name LIKE 'frame_sync_%'",
    );
    expect(
      tables.map((row) => row['name']).toSet(),
      containsAll(<String>{
        'frame_sync_local_device',
        'frame_sync_events',
        'frame_sync_outbox',
        'frame_sync_remote_cursors',
        'frame_sync_inbox_segments',
      }),
    );
  });

  test('local device identity cannot silently change', () async {
    await expectLater(
      database.transaction(
        (transaction) => FrameSyncLocalStore.initializeLocalDevice(
          transaction,
          deviceId: anotherDeviceId,
        ),
      ),
      throwsA(isA<StateError>()),
    );
  });

  test(
    'local event append allocates sequences and rolls back with domain write',
    () async {
      await expectLater(
        database.transaction((transaction) async {
          await FrameSyncLocalStore.appendLocalEvents(
            transaction,
            drafts: <LocalEventDraft>[
              LocalEventDraft(
                type: 'books.progress_updated',
                payload: <String, Object?>{'progress': 40},
              ),
            ],
          );
          throw StateError('simulate a domain write failure');
        }),
        throwsA(isA<StateError>()),
      );
      expect(
        await database.rawQuery('SELECT * FROM frame_sync_events'),
        isEmpty,
      );

      await database.transaction((transaction) async {
        await FrameSyncLocalStore.appendLocalEvents(
          transaction,
          drafts: <LocalEventDraft>[
            LocalEventDraft(
              eventId: '10000000-0000-4000-8000-000000000001',
              type: 'books.progress_updated',
              payload: <String, Object?>{'progress': 40},
            ),
            LocalEventDraft(
              eventId: '10000000-0000-4000-8000-000000000002',
              type: 'books.progress_updated',
              payload: <String, Object?>{'progress': 70},
            ),
          ],
          now: DateTime.utc(2026, 12, 11),
        );
      });
      final rows = await database.query(
        'frame_sync_events',
        columns: <String>['seq', 'direction'],
        orderBy: 'LENGTH(seq), seq',
      );
      expect(rows.map((row) => row['seq']).toList(), <String>['1', '2']);
      expect(rows.every((row) => row['direction'] == 'local'), isTrue);
    },
  );

  test(
    'local causal vector contains applied remote devices but omits itself',
    () async {
      final segmentId = '20000000-0000-4000-8000-000000000001';
      final bytes = await _makeRemoteEnvelope(
        deviceId: remoteDeviceId,
        segmentId: segmentId,
        firstSeq: 1,
        events: <Map<String, Object?>>[
          _event(eventId: '30000000-0000-4000-8000-000000000001', seq: '1'),
        ],
        nonceByte: 0x11,
      );
      await database.transaction(
        (transaction) => FrameSyncLocalStore.applyRemoteSegment(
          transaction,
          rootKey: rootKey,
          envelopeBytes: bytes,
          objectKey: FrameSyncLocalStore.objectKeyFor(
            spaceId: spaceId,
            deviceId: remoteDeviceId,
            firstSeq: '1',
            lastSeq: '1',
            segmentId: segmentId,
          ),
          applyEvent: (_, __) {},
        ),
      );

      late List<Map<String, Object?>> appended;
      await database.transaction((transaction) async {
        appended = await FrameSyncLocalStore.appendLocalEvents(
          transaction,
          spaceId: spaceId,
          drafts: <LocalEventDraft>[
            LocalEventDraft(
              type: 'books.favorite_changed',
              payload: <String, Object?>{'favorite': true},
            ),
          ],
        );
      });
      expect(appended.single['causal'], <String, String>{remoteDeviceId: '1'});
      expect(
        (appended.single['causal'] as Map).containsKey(localDeviceId),
        isFalse,
      );
    },
  );

  test(
    'outbox persists exact ciphertext bytes and retries without re-encryption',
    () async {
      await database.transaction((transaction) async {
        await FrameSyncLocalStore.appendLocalEvents(
          transaction,
          spaceId: spaceId,
          drafts: <LocalEventDraft>[
            LocalEventDraft(
              eventId: '40000000-0000-4000-8000-000000000001',
              type: 'books.progress_updated',
              payload: <String, Object?>{'progress': 20},
            ),
            LocalEventDraft(
              eventId: '40000000-0000-4000-8000-000000000002',
              type: 'books.progress_updated',
              payload: <String, Object?>{'progress': 40},
            ),
          ],
        );
      });

      late OutboxSegment created;
      await database.transaction((transaction) async {
        created = (await FrameSyncLocalStore.prepareNextOutboxSegment(
          transaction,
          spaceId: spaceId,
          rootKey: rootKey,
          segmentId: '50000000-0000-4000-8000-000000000001',
          nonce: List<int>.generate(12, (index) => index + 1),
        ))!;
      });
      expect(created.firstSeq, '1');
      expect(created.lastSeq, '2');
      expect(created.eventCount, 2);
      expect(
        created.objectKey,
        'frame-sync/$spaceId/v1/segments/$localDeviceId/'
        '00000000000000000001-00000000000000000002-'
        '50000000-0000-4000-8000-000000000001.json',
      );

      final pendingBefore = await FrameSyncLocalStore.listPendingOutbox(
        database,
        spaceId: spaceId,
      );
      expect(pendingBefore.single.envelopeBytes, created.envelopeBytes);
      await database.transaction(
        (transaction) => FrameSyncLocalStore.recordUploadAttempt(
          transaction,
          segmentId: created.segmentId,
        ),
      );
      final pendingAfter = await FrameSyncLocalStore.listPendingOutbox(
        database,
        spaceId: spaceId,
      );
      expect(pendingAfter.single.attemptCount, 1);
      expect(pendingAfter.single.envelopeBytes, created.envelopeBytes);
      await database.transaction(
        (transaction) => FrameSyncLocalStore.markUploaded(
          transaction,
          segmentId: created.segmentId,
        ),
      );
      expect(
        await FrameSyncLocalStore.listPendingOutbox(database, spaceId: spaceId),
        isEmpty,
      );
      OutboxSegment? next;
      await database.transaction((transaction) async {
        next = await FrameSyncLocalStore.prepareNextOutboxSegment(
          transaction,
          spaceId: spaceId,
          rootKey: rootKey,
          segmentId: '50000000-0000-4000-8000-000000000002',
        );
      });
      expect(next, isNull);
    },
  );

  test(
    'remote cursor applies in order and exact duplicate delivery is idempotent',
    () async {
      final segmentId = '60000000-0000-4000-8000-000000000001';
      final bytes = await _makeRemoteEnvelope(
        deviceId: remoteDeviceId,
        segmentId: segmentId,
        firstSeq: 1,
        events: <Map<String, Object?>>[
          _event(eventId: '70000000-0000-4000-8000-000000000001', seq: '1'),
        ],
        nonceByte: 0x21,
      );
      var applied = 0;
      final key = FrameSyncLocalStore.objectKeyFor(
        spaceId: spaceId,
        deviceId: remoteDeviceId,
        firstSeq: '1',
        lastSeq: '1',
        segmentId: segmentId,
      );
      final first = await database.transaction(
        (transaction) => FrameSyncLocalStore.applyRemoteSegment(
          transaction,
          rootKey: rootKey,
          envelopeBytes: bytes,
          objectKey: key,
          applyEvent: (_, __) {
            applied++;
          },
        ),
      );
      final duplicate = await database.transaction(
        (transaction) => FrameSyncLocalStore.applyRemoteSegment(
          transaction,
          rootKey: rootKey,
          envelopeBytes: bytes,
          objectKey: key,
          applyEvent: (_, __) {
            applied++;
          },
        ),
      );
      expect(first, isTrue);
      expect(duplicate, isFalse);
      expect(applied, 1);
      expect(
        await FrameSyncLocalStore.remoteCursor(
          database,
          spaceId: spaceId,
          deviceId: remoteDeviceId,
        ),
        '1',
      );
    },
  );

  test('missing earlier segment blocks cursor advancement', () async {
    final segmentId = '80000000-0000-4000-8000-000000000002';
    final bytes = await _makeRemoteEnvelope(
      deviceId: remoteDeviceId,
      segmentId: segmentId,
      firstSeq: 2,
      events: <Map<String, Object?>>[
        _event(eventId: '90000000-0000-4000-8000-000000000002', seq: '2'),
      ],
      nonceByte: 0x32,
    );
    await expectLater(
      database.transaction(
        (transaction) => FrameSyncLocalStore.applyRemoteSegment(
          transaction,
          rootKey: rootKey,
          envelopeBytes: bytes,
          objectKey: FrameSyncLocalStore.objectKeyFor(
            spaceId: spaceId,
            deviceId: remoteDeviceId,
            firstSeq: '2',
            lastSeq: '2',
            segmentId: segmentId,
          ),
          applyEvent: (_, __) {},
        ),
      ),
      throwsA(isA<SyncGapException>()),
    );
    expect(
      await FrameSyncLocalStore.remoteCursor(
        database,
        spaceId: spaceId,
        deviceId: remoteDeviceId,
      ),
      '0',
    );
  });

  test('overlapping different segment is rejected as a fork', () async {
    final firstId = 'a0000000-0000-4000-8000-000000000001';
    final firstBytes = await _makeRemoteEnvelope(
      deviceId: remoteDeviceId,
      segmentId: firstId,
      firstSeq: 1,
      events: <Map<String, Object?>>[
        _event(eventId: 'b0000000-0000-4000-8000-000000000001', seq: '1'),
      ],
      nonceByte: 0x41,
    );
    await database.transaction(
      (transaction) => FrameSyncLocalStore.applyRemoteSegment(
        transaction,
        rootKey: rootKey,
        envelopeBytes: firstBytes,
        objectKey: FrameSyncLocalStore.objectKeyFor(
          spaceId: spaceId,
          deviceId: remoteDeviceId,
          firstSeq: '1',
          lastSeq: '1',
          segmentId: firstId,
        ),
        applyEvent: (_, __) {},
      ),
    );

    final forkId = 'a0000000-0000-4000-8000-000000000002';
    final forkBytes = await _makeRemoteEnvelope(
      deviceId: remoteDeviceId,
      segmentId: forkId,
      firstSeq: 1,
      events: <Map<String, Object?>>[
        _event(
          eventId: 'b0000000-0000-4000-8000-000000000002',
          seq: '1',
          progress: 99,
        ),
      ],
      nonceByte: 0x42,
    );
    await expectLater(
      database.transaction(
        (transaction) => FrameSyncLocalStore.applyRemoteSegment(
          transaction,
          rootKey: rootKey,
          envelopeBytes: forkBytes,
          objectKey: FrameSyncLocalStore.objectKeyFor(
            spaceId: spaceId,
            deviceId: remoteDeviceId,
            firstSeq: '1',
            lastSeq: '1',
            segmentId: forkId,
          ),
          applyEvent: (_, __) {},
        ),
      ),
      throwsA(isA<SyncForkException>()),
    );
    expect(
      await FrameSyncLocalStore.remoteCursor(
        database,
        spaceId: spaceId,
        deviceId: remoteDeviceId,
      ),
      '1',
    );
  });

  test(
    'domain apply failure rolls back journal, inbox and cursor together',
    () async {
      final segmentId = 'c0000000-0000-4000-8000-000000000001';
      final bytes = await _makeRemoteEnvelope(
        deviceId: remoteDeviceId,
        segmentId: segmentId,
        firstSeq: 1,
        events: <Map<String, Object?>>[
          _event(eventId: 'd0000000-0000-4000-8000-000000000001', seq: '1'),
        ],
        nonceByte: 0x51,
      );
      await expectLater(
        database.transaction(
          (transaction) => FrameSyncLocalStore.applyRemoteSegment(
            transaction,
            rootKey: rootKey,
            envelopeBytes: bytes,
            objectKey: FrameSyncLocalStore.objectKeyFor(
              spaceId: spaceId,
              deviceId: remoteDeviceId,
              firstSeq: '1',
              lastSeq: '1',
              segmentId: segmentId,
            ),
            applyEvent: (_, __) => throw StateError('domain write failed'),
          ),
        ),
        throwsA(isA<StateError>()),
      );
      expect(await database.query('frame_sync_events'), isEmpty);
      expect(await database.query('frame_sync_inbox_segments'), isEmpty);
      expect(
        await FrameSyncLocalStore.remoteCursor(
          database,
          spaceId: spaceId,
          deviceId: remoteDeviceId,
        ),
        '0',
      );
    },
  );
  test('device sequence, outbox bytes and remote cursor survive database reopen', () async {
    final directory = await Directory.systemTemp.createTemp(
      'frame-sync-persistence-',
    );
    Database? persistentDatabase;
    try {
      final databasePath =
          directory.path + Platform.pathSeparator + 'frame-sync.sqlite3';
      persistentDatabase = await databaseFactoryFfi.openDatabase(databasePath);
      await FrameSyncLocalStore.createSchema(persistentDatabase);
      await persistentDatabase.transaction(
        (transaction) => FrameSyncLocalStore.initializeLocalDevice(
          transaction,
          deviceId: localDeviceId,
          now: DateTime.utc(2026, 12, 11),
        ),
      );

      await persistentDatabase.transaction((transaction) async {
        await FrameSyncLocalStore.appendLocalEvents(
          transaction,
          spaceId: spaceId,
          drafts: <LocalEventDraft>[
            LocalEventDraft(
              eventId: 'e0000000-0000-4000-8000-000000000001',
              type: 'books.progress_updated',
              payload: <String, Object?>{'progress': 63},
            ),
          ],
        );
      });

      late OutboxSegment savedOutbox;
      await persistentDatabase.transaction((transaction) async {
        savedOutbox = (await FrameSyncLocalStore.prepareNextOutboxSegment(
          transaction,
          spaceId: spaceId,
          rootKey: rootKey,
          segmentId: 'f0000000-0000-4000-8000-000000000001',
          nonce: List<int>.generate(12, (index) => index + 0x60),
        ))!;
      });

      const remoteSegmentId = '10000000-0000-4000-8000-000000000010';
      final remoteBytes = await _makeRemoteEnvelope(
        deviceId: remoteDeviceId,
        segmentId: remoteSegmentId,
        firstSeq: 1,
        events: <Map<String, Object?>>[
          _event(
            eventId: '20000000-0000-4000-8000-000000000010',
            seq: '1',
          ),
        ],
        nonceByte: 0x71,
      );
      await persistentDatabase.transaction(
        (transaction) => FrameSyncLocalStore.applyRemoteSegment(
          transaction,
          rootKey: rootKey,
          envelopeBytes: remoteBytes,
          objectKey: FrameSyncLocalStore.objectKeyFor(
            spaceId: spaceId,
            deviceId: remoteDeviceId,
            firstSeq: '1',
            lastSeq: '1',
            segmentId: remoteSegmentId,
          ),
          applyEvent: (_, __) {},
        ),
      );

      await persistentDatabase.close();
      persistentDatabase = null;

      persistentDatabase = await databaseFactoryFfi.openDatabase(databasePath);
      final deviceRows = await persistentDatabase.query(
        'frame_sync_local_device',
        columns: <String>['device_id', 'last_seq'],
        where: 'singleton = 1',
      );
      expect(deviceRows.single['device_id'], localDeviceId);
      expect(deviceRows.single['last_seq'], '1');

      final journalRows = await persistentDatabase.query('frame_sync_events');
      expect(journalRows, hasLength(2));

      final pending = await FrameSyncLocalStore.listPendingOutbox(
        persistentDatabase,
        spaceId: spaceId,
      );
      expect(pending, hasLength(1));
      expect(pending.single.segmentId, savedOutbox.segmentId);
      expect(pending.single.envelopeBytes, savedOutbox.envelopeBytes);

      expect(
        await FrameSyncLocalStore.remoteCursor(
          persistentDatabase,
          spaceId: spaceId,
          deviceId: remoteDeviceId,
        ),
        '1',
      );
    } finally {
      if (persistentDatabase != null) {
        await persistentDatabase.close();
      }
      await directory.delete(recursive: true);
    }
  });


  test('canonical media root produces a stable UUIDv5 and omits credentials', () {
    final key = FrameSyncLocalStore.stableSourceKeyForUri(
      'HTTPS://user:secret@EXAMPLE.TEST:443/dav?token=do-not-sync#fragment',
    );
    expect(key, '3eba219c-84c4-5f59-a3f0-5d2d6e1857e2');
    expect(
      key,
      FrameSyncLocalStore.stableSourceKeyForUri('https://example.test/dav/'),
    );
    expect(
      FrameSyncLocalStore.canonicalSourceUri('https://example.test/dav/../dav'),
      'https://example.test/dav/',
    );
    expect(
      () => FrameSyncLocalStore.stableSourceKeyForUri('file:///local/books'),
      throwsFormatException,
    );
  });

  test('first local event creates and persists a UUIDv4 device identity', () async {
    await database.delete('frame_sync_local_device');
    late String createdDeviceId;
    await database.transaction((transaction) async {
      await FrameSyncLocalStore.appendLocalEvents(
        transaction,
        drafts: <LocalEventDraft>[
          LocalEventDraft(
            type: 'reading.progress.set',
            entityRef: <String, Object?>{
              'module': 'books',
              'kind': 'book',
              'source_key': FrameSyncLocalStore.stableSourceKeyForUri(
                'https://example.test/dav/',
              ),
              'resource_key': 'path:Books/example.epub',
            },
            payload: <String, Object?>{
              'progress_ratio_ppm': 420000,
              'completed': false,
            },
          ),
        ],
      );
      final rows = await transaction.query('frame_sync_local_device');
      createdDeviceId = rows.single['device_id']! as String;
    });
    expect(
      createdDeviceId,
      matches(RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}({
  required String eventId,
  required String seq,
  int progress = 50,
}) {
  return <String, Object?>{
    'event_id': eventId,
    'event_version': 1,
    'seq': seq,
    'occurred_at': '2026-12-11T03:00:00.000Z',
    'causal': <String, String>{},
    'type': 'books.progress_updated',
    'entity_ref': null,
    'payload': <String, Object?>{'progress': progress},
  };
}

Future<Uint8List> _makeRemoteEnvelope({
  required String deviceId,
  required String segmentId,
  required int firstSeq,
  required List<Map<String, Object?>> events,
  required int nonceByte,
}) async {
  final first = BigInt.from(firstSeq);
  final last = first + BigInt.from(events.length - 1);
  final metadata = SegmentMetadata(
    spaceId: spaceId,
    deviceId: deviceId,
    segmentId: segmentId,
    firstSeq: first.toString(),
    lastSeq: last.toString(),
    eventCount: events.length,
  );
  final plaintext = utf8.encode(
    canonicalJson(<String, Object?>{
      'format': 'frame-sync-segment',
      'segment_version': 1,
      'events': events,
    }),
  );
  final envelope = await encryptSegment(
    rootKey: rootKey,
    metadata: metadata,
    plaintext: plaintext,
    nonce: List<int>.generate(12, (index) => (nonceByte + index) & 0xff),
  );
  return Uint8List.fromList(utf8.encode(canonicalJson(envelope.toJson())));

}
)),
    );
    expect(
      await FrameSyncLocalStore.remoteCursor(
        database,
        spaceId: spaceId,
        deviceId: remoteDeviceId,
      ),
      '0',
    );
    final persisted = await database.query('frame_sync_local_device');
    expect(persisted.single['device_id'], createdDeviceId);
    expect(persisted.single['last_seq'], '1');
  });

  test('entity source_key must be UUIDv5 rather than a device-local UUIDv4', () async {
    await expectLater(
      database.transaction((transaction) async {
        await FrameSyncLocalStore.appendLocalEvents(
          transaction,
          drafts: <LocalEventDraft>[
            LocalEventDraft(
              type: 'reading.progress.set',
              entityRef: <String, Object?>{
                'module': 'books',
                'kind': 'book',
                'source_key': localDeviceId,
                'resource_key': 'path:Books/example.epub',
              },
              payload: <String, Object?>{'progress_ratio_ppm': 1},
            ),
          ],
        );
      }),
      throwsA(isA<FormatException>()),
    );
  });
}

Map<String, Object?> _event({
  required String eventId,
  required String seq,
  int progress = 50,
}) {
  return <String, Object?>{
    'event_id': eventId,
    'event_version': 1,
    'seq': seq,
    'occurred_at': '2026-12-11T03:00:00.000Z',
    'causal': <String, String>{},
    'type': 'books.progress_updated',
    'entity_ref': null,
    'payload': <String, Object?>{'progress': progress},
  };
}

Future<Uint8List> _makeRemoteEnvelope({
  required String deviceId,
  required String segmentId,
  required int firstSeq,
  required List<Map<String, Object?>> events,
  required int nonceByte,
}) async {
  final first = BigInt.from(firstSeq);
  final last = first + BigInt.from(events.length - 1);
  final metadata = SegmentMetadata(
    spaceId: spaceId,
    deviceId: deviceId,
    segmentId: segmentId,
    firstSeq: first.toString(),
    lastSeq: last.toString(),
    eventCount: events.length,
  );
  final plaintext = utf8.encode(
    canonicalJson(<String, Object?>{
      'format': 'frame-sync-segment',
      'segment_version': 1,
      'events': events,
    }),
  );
  final envelope = await encryptSegment(
    rootKey: rootKey,
    metadata: metadata,
    plaintext: plaintext,
    nonce: List<int>.generate(12, (index) => (nonceByte + index) & 0xff),
  );
  return Uint8List.fromList(utf8.encode(canonicalJson(envelope.toJson())));

}
