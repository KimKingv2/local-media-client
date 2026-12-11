
part of '../frame_sync.dart';

const int maxEventPlaintextBytes = 64 * 1024;
const int targetSegmentPlaintextBytes = 256 * 1024;
const int maxSegmentEnvelopeBytes = 704 * 1024;

final RegExp _syncEventType = RegExp(r'^[a-z][a-z0-9_-]*(?:\.[a-z][a-z0-9_-]*)+
final RegExp _syncPositiveSequence = RegExp(r'^[1-9][0-9]{0,19}$');
final RegExp _syncWatermark = RegExp(r'^(0|[1-9][0-9]{0,19})$');

class LocalEventDraft {
  LocalEventDraft({
    required this.type,
    required this.payload,
    this.entityRef,
    this.eventVersion = 1,
    this.eventId,
    this.occurredAt,
  });

  final String type;
  final Map<String, Object?> payload;
  final Map<String, Object?>? entityRef;
  final int eventVersion;
  final String? eventId;
  final DateTime? occurredAt;
}

class OutboxSegment {
  const OutboxSegment({
    required this.spaceId,
    required this.deviceId,
    required this.segmentId,
    required this.firstSeq,
    required this.lastSeq,
    required this.eventCount,
    required this.objectKey,
    required this.envelopeBytes,
    required this.status,
    required this.attemptCount,
    this.lastAttemptAt,
  });

  final String spaceId;
  final String deviceId;
  final String segmentId;
  final String firstSeq;
  final String lastSeq;
  final int eventCount;
  final String objectKey;
  final Uint8List envelopeBytes;
  final String status;
  final int attemptCount;
  final int? lastAttemptAt;
}

class SyncGapException implements Exception {
  const SyncGapException({
    required this.deviceId,
    required this.expectedFirstSeq,
    required this.actualFirstSeq,
  });

  final String deviceId;
  final String expectedFirstSeq;
  final String actualFirstSeq;

  @override
  String toString() =>
      'FRAME Sync gap for $deviceId: expected $expectedFirstSeq, got $actualFirstSeq';
}

class SyncForkException implements Exception {
  const SyncForkException(this.message);

  final String message;

  @override
  String toString() => 'FRAME Sync fork/collision: $message';
}

/// Mutations require a Transaction so domain writes, journal/outbox writes,
/// remote materialization and cursor advancement can share one SQLite commit.
class FrameSyncLocalStore {
  FrameSyncLocalStore._();

  static const String _localDeviceTable = 'frame_sync_local_device';
  static const String _eventsTable = 'frame_sync_events';
  static const String _outboxTable = 'frame_sync_outbox';
  static const String _cursorsTable = 'frame_sync_remote_cursors';
  static const String _inboxTable = 'frame_sync_inbox_segments';

  static Future<void> createSchema(DatabaseExecutor executor) async {
    await executor.execute('''
      CREATE TABLE IF NOT EXISTS $_localDeviceTable (
        singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
        device_id TEXT NOT NULL UNIQUE,
        last_seq TEXT NOT NULL DEFAULT '0',
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      )
    ''');
    await executor.execute('''
      CREATE TABLE IF NOT EXISTS $_eventsTable (
        event_id TEXT PRIMARY KEY,
        device_id TEXT NOT NULL,
        seq TEXT NOT NULL,
        direction TEXT NOT NULL CHECK (direction IN ('local', 'remote')),
        event_json TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        UNIQUE(device_id, seq)
      )
    ''');
    await executor.execute(
      'CREATE INDEX IF NOT EXISTS idx_frame_sync_events_direction_seq '
      'ON $_eventsTable(direction, device_id, LENGTH(seq), seq)',
    );
    await executor.execute('''
      CREATE TABLE IF NOT EXISTS $_outboxTable (
        segment_id TEXT PRIMARY KEY,
        space_id TEXT NOT NULL,
        device_id TEXT NOT NULL,
        first_seq TEXT NOT NULL,
        last_seq TEXT NOT NULL,
        event_count INTEGER NOT NULL CHECK (event_count BETWEEN 1 AND 100),
        object_key TEXT NOT NULL UNIQUE,
        envelope_bytes BLOB NOT NULL,
        status TEXT NOT NULL DEFAULT 'pending'
          CHECK (status IN ('pending', 'uploaded')),
        attempt_count INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL,
        last_attempt_at INTEGER,
        uploaded_at INTEGER,
        UNIQUE(space_id, device_id, first_seq)
      )
    ''');
    await executor.execute(
      'CREATE INDEX IF NOT EXISTS idx_frame_sync_outbox_pending '
      'ON $_outboxTable(space_id, status, LENGTH(first_seq), first_seq)',
    );
    await executor.execute('''
      CREATE TABLE IF NOT EXISTS $_cursorsTable (
        space_id TEXT NOT NULL,
        device_id TEXT NOT NULL,
        last_applied_seq TEXT NOT NULL DEFAULT '0',
        updated_at INTEGER NOT NULL,
        PRIMARY KEY(space_id, device_id)
      )
    ''');
    await executor.execute('''
      CREATE TABLE IF NOT EXISTS $_inboxTable (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        space_id TEXT NOT NULL,
        segment_id TEXT NOT NULL,
        device_id TEXT NOT NULL,
        first_seq TEXT NOT NULL,
        last_seq TEXT NOT NULL,
        event_count INTEGER NOT NULL,
        object_key TEXT NOT NULL,
        envelope_sha256 TEXT NOT NULL,
        applied_at INTEGER NOT NULL,
        UNIQUE(space_id, segment_id),
        UNIQUE(space_id, device_id, first_seq),
        UNIQUE(object_key)
      )
    ''');
  }

  /// Returns the stable per-installation device ID, creating it once when absent.
  ///
  /// The ID is stored in the same SQLite database as its sequence journal so
  /// database backups preserve the complete writer stream. A restored copy on
  /// a second physical device must be paired as a new device before syncing.
  static Future<String> ensureLocalDevice(
    Transaction transaction, {
    DateTime? now,
  }) async {
    final rows = await transaction.query(
      _localDeviceTable,
      columns: <String>['device_id'],
      where: 'singleton = 1',
      limit: 1,
    );
    if (rows.isNotEmpty) {
      final existingId = rows.single['device_id']! as String;
      _validateUuidV4(existingId, 'device_id');
      return existingId;
    }
    final generatedId = _newSyncUuidV4();
    await initializeLocalDevice(
      transaction,
      deviceId: generatedId,
      now: now,
    );
    return generatedId;
  }

  /// Device ID is non-secret, but must remain unique to one installation.
  /// A cloned/restored database cannot silently continue under a new identity.
  static Future<void> initializeLocalDevice(
    Transaction transaction, {
    required String deviceId,
    DateTime? now,
  }) async {
    _validateUuidV4(deviceId, 'device_id');
    final timestamp = (now ?? DateTime.now()).toUtc().millisecondsSinceEpoch;
    final existing = await transaction.query(
      _localDeviceTable,
      columns: <String>['device_id'],
      where: 'singleton = 1',
      limit: 1,
    );
    if (existing.isEmpty) {
      await transaction.insert(_localDeviceTable, <String, Object?>{
        'singleton': 1,
        'device_id': deviceId,
        'last_seq': '0',
        'created_at': timestamp,
        'updated_at': timestamp,
      });
      return;
    }
    if (existing.single['device_id'] != deviceId) {
      throw StateError(
        'This database belongs to device ${existing.single['device_id']}; '
        'it cannot continue as $deviceId.',
      );
    }
  }

  /// Append within the same transaction as the corresponding domain mutation.
  /// Causal vectors include applied remote streams only; same-device ordering
  /// is represented by seq, so the creating device is deliberately omitted.
  static Future<List<Map<String, Object?>>> appendLocalEvents(
    Transaction transaction, {
    required List<LocalEventDraft> drafts,
    String? spaceId,
    DateTime? now,
  }) async {
    if (drafts.isEmpty) return const <Map<String, Object?>>[];
    if (drafts.length > maxSegmentEvents) {
      throw const FormatException(
        'A local append batch may contain at most 100 events',
      );
    }
    if (spaceId != null) _validateUuidV4(spaceId, 'space_id');

    final localDeviceId = await ensureLocalDevice(transaction, now: now);
    final localRows = await transaction.query(
      _localDeviceTable,
      where: 'singleton = 1',
      limit: 1,
    );
    if (localRows.isEmpty) {
      throw StateError('Local FRAME Sync device initialization failed.');
    }
    var lastSequence = _parseSyncWatermark(
      localRows.single['last_seq']! as String,
      'local last_seq',
    );

    final causal = <String, String>{};
    if (spaceId != null) {
      final cursorRows = await transaction.query(
        _cursorsTable,
        columns: <String>['device_id', 'last_applied_seq'],
        where: 'space_id = ?',
        whereArgs: <Object?>[spaceId],
      );
      for (final row in cursorRows) {
        final remoteDeviceId = row['device_id']! as String;
        final watermark = row['last_applied_seq']! as String;
        _parseSyncWatermark(watermark, 'remote cursor');
        if (remoteDeviceId != localDeviceId && watermark != '0') {
          causal[remoteDeviceId] = watermark;
        }
      }
    }

    final baseTime = (now ?? DateTime.now()).toUtc();
    final createdEvents = <Map<String, Object?>>[];
    for (var index = 0; index < drafts.length; index++) {
      final draft = drafts[index];
      _validateEventDraft(draft);
      lastSequence += BigInt.one;
      if (lastSequence > _maxUint64) {
        throw const FormatException('Local device sequence exhausted uint64');
      }
      final eventId = draft.eventId ?? _newSyncUuidV4();
      final occurredAt = (draft.occurredAt ?? baseTime)
          .toUtc()
          .toIso8601String();
      final event = <String, Object?>{
        'event_id': eventId,
        'event_version': draft.eventVersion,
        'seq': lastSequence.toString(),
        'occurred_at': occurredAt,
        'causal': Map<String, String>.from(causal),
        'type': draft.type,
        'entity_ref': draft.entityRef,
        'payload': draft.payload,
      };
      final eventJson = canonicalJson(event);
      if (utf8.encode(eventJson).length > maxEventPlaintextBytes) {
        throw const FormatException('A single event exceeds the 64 KiB limit');
      }
      await transaction.insert(_eventsTable, <String, Object?>{
        'event_id': eventId,
        'device_id': localDeviceId,
        'seq': lastSequence.toString(),
        'direction': 'local',
        'event_json': eventJson,
        'created_at': baseTime.millisecondsSinceEpoch + index,
      });
      createdEvents.add(event);
    }

    await transaction.update(_localDeviceTable, <String, Object?>{
      'last_seq': lastSequence.toString(),
      'updated_at': baseTime.millisecondsSinceEpoch,
    }, where: 'singleton = 1');
    return createdEvents;
  }

  /// Builds the next contiguous segment and stores its encrypted bytes before
  /// returning. Repeated uploads must read these bytes, never encrypt again.
  static Future<OutboxSegment?> prepareNextOutboxSegment(
    Transaction transaction, {
    required String spaceId,
    required List<int> rootKey,
    String? segmentId,
    List<int>? nonce,
    DateTime? now,
  }) async {
    _validateUuidV4(spaceId, 'space_id');
    final deviceRows = await transaction.query(
      _localDeviceTable,
      where: 'singleton = 1',
      limit: 1,
    );
    if (deviceRows.isEmpty) {
      throw StateError('Initialize the local FRAME Sync device first.');
    }
    final deviceId = deviceRows.single['device_id']! as String;
    final lastSequence = _parseSyncWatermark(
      deviceRows.single['last_seq']! as String,
      'local last_seq',
    );
    final eventRows = await transaction.query(
      _eventsTable,
      where: "device_id = ? AND direction = 'local'",
      whereArgs: <Object?>[deviceId],
      orderBy: 'LENGTH(seq), seq',
    );

    var journalExpected = BigInt.one;
    for (final row in eventRows) {
      final sequence = _parseSyncPositiveSequence(row['seq']! as String);
      if (sequence != journalExpected) {
        throw StateError(
          'Local event journal gap: expected $journalExpected, got $sequence.',
        );
      }
      journalExpected += BigInt.one;
    }
    if (journalExpected - BigInt.one != lastSequence) {
      throw StateError(
        'Local device sequence does not match the durable journal.',
      );
    }

    final outboxRows = await transaction.query(
      _outboxTable,
      columns: <String>['first_seq', 'last_seq'],
      where: 'space_id = ? AND device_id = ?',
      whereArgs: <Object?>[spaceId, deviceId],
    );
    final coveredRanges = outboxRows
        .map(
          (row) => (
            _parseSyncPositiveSequence(row['first_seq']! as String),
            _parseSyncPositiveSequence(row['last_seq']! as String),
          ),
        )
        .toList(growable: false);
    bool isCovered(BigInt sequence) => coveredRanges.any(
      (range) => sequence >= range.$1 && sequence <= range.$2,
    );

    final selected = <Map<String, Object?>>[];
    final selectedEvents = <Map<String, Object?>>[];
    BigInt? expectedNext;
    Uint8List? selectedPayload;
    for (final row in eventRows) {
      final sequence = _parseSyncPositiveSequence(row['seq']! as String);
      if (isCovered(sequence)) {
        if (selected.isNotEmpty) break;
        continue;
      }
      if (selected.isNotEmpty && sequence != expectedNext) {
        throw StateError('Local outbox candidate contains a sequence gap.');
      }
      final eventDecoded = jsonDecode(row['event_json']! as String);
      if (eventDecoded is! Map) {
        throw const FormatException('Stored local event is not a JSON object');
      }
      final event = Map<String, Object?>.from(eventDecoded);
      if (event['seq'] != sequence.toString()) {
        throw StateError('Stored local event sequence does not match its row.');
      }
      final candidateEvents = <Map<String, Object?>>[...selectedEvents, event];
      final candidatePayload = utf8.encode(
        canonicalJson(<String, Object?>{
          'format': 'frame-sync-segment',
          'segment_version': 1,
          'events': candidateEvents,
        }),
      );
      if (selected.isNotEmpty &&
          candidatePayload.length > targetSegmentPlaintextBytes) {
        break;
      }
      if (candidatePayload.length > maxSegmentPlaintextBytes) {
        throw const FormatException('Segment plaintext exceeds 512 KiB');
      }
      if (utf8.encode(canonicalJson(event)).length > maxEventPlaintextBytes) {
        throw const FormatException('A stored event exceeds 64 KiB');
      }
      selected.add(row);
      selectedEvents.add(event);
      selectedPayload = Uint8List.fromList(candidatePayload);
      expectedNext = sequence + BigInt.one;
      if (selected.length >= maxSegmentEvents) break;
    }
    if (selected.isEmpty || selectedPayload == null) return null;

    final firstSequence = selected.first['seq']! as String;
    final lastSequenceText = _parseSyncPositiveSequence(
      selected.last['seq']! as String,
    ).toString();
    final chosenSegmentId = segmentId ?? _newSyncUuidV4();
    _validateUuidV4(chosenSegmentId, 'segment_id');
    final metadata = SegmentMetadata(
      spaceId: spaceId,
      deviceId: deviceId,
      segmentId: chosenSegmentId,
      firstSeq: firstSequence,
      lastSeq: lastSequenceText,
      eventCount: selected.length,
    );
    final encrypted = await encryptSegment(
      rootKey: rootKey,
      metadata: metadata,
      plaintext: selectedPayload,
      nonce: nonce,
    );
    final envelopeBytes = Uint8List.fromList(
      utf8.encode(canonicalJson(encrypted.toJson())),
    );
    if (envelopeBytes.length > maxSegmentEnvelopeBytes) {
      throw const FormatException('Encrypted segment envelope is too large');
    }
    final objectKey = objectKeyFor(
      spaceId: spaceId,
      deviceId: deviceId,
      firstSeq: firstSequence,
      lastSeq: lastSequenceText,
      segmentId: chosenSegmentId,
    );
    final timestamp = (now ?? DateTime.now()).toUtc().millisecondsSinceEpoch;
    await transaction.insert(_outboxTable, <String, Object?>{
      'segment_id': chosenSegmentId,
      'space_id': spaceId,
      'device_id': deviceId,
      'first_seq': firstSequence,
      'last_seq': lastSequenceText,
      'event_count': selected.length,
      'object_key': objectKey,
      'envelope_bytes': envelopeBytes,
      'status': 'pending',
      'attempt_count': 0,
      'created_at': timestamp,
    });

    return OutboxSegment(
      spaceId: spaceId,
      deviceId: deviceId,
      segmentId: chosenSegmentId,
      firstSeq: firstSequence,
      lastSeq: lastSequenceText,
      eventCount: selected.length,
      objectKey: objectKey,
      envelopeBytes: envelopeBytes,
      status: 'pending',
      attemptCount: 0,
    );
  }

  static Future<List<OutboxSegment>> listPendingOutbox(
    DatabaseExecutor executor, {
    required String spaceId,
    int limit = 100,
  }) async {
    _validateUuidV4(spaceId, 'space_id');
    if (limit < 1 || limit > 1000) {
      throw RangeError.range(limit, 1, 1000, 'limit');
    }
    final rows = await executor.query(
      _outboxTable,
      where: "space_id = ? AND status = 'pending'",
      whereArgs: <Object?>[spaceId],
      orderBy: 'LENGTH(first_seq), first_seq',
      limit: limit,
    );
    return rows.map(_outboxFromRow).toList(growable: false);
  }

  static Future<void> recordUploadAttempt(
    Transaction transaction, {
    required String segmentId,
    DateTime? now,
  }) async {
    _validateUuidV4(segmentId, 'segment_id');
    final timestamp = (now ?? DateTime.now()).toUtc().millisecondsSinceEpoch;
    final updated = await transaction.rawUpdate(
      "UPDATE $_outboxTable "
      "SET attempt_count = attempt_count + 1, last_attempt_at = ? "
      "WHERE segment_id = ? AND status = 'pending'",
      <Object?>[timestamp, segmentId],
    );
    if (updated == 0) {
      final exists = await transaction.query(
        _outboxTable,
        columns: <String>['segment_id'],
        where: 'segment_id = ?',
        whereArgs: <Object?>[segmentId],
        limit: 1,
      );
      if (exists.isEmpty) throw StateError('Outbox segment does not exist.');
    }
  }

  static Future<void> markUploaded(
    Transaction transaction, {
    required String segmentId,
    DateTime? now,
  }) async {
    _validateUuidV4(segmentId, 'segment_id');
    final timestamp = (now ?? DateTime.now()).toUtc().millisecondsSinceEpoch;
    final updated = await transaction.rawUpdate(
      "UPDATE $_outboxTable "
      "SET status = 'uploaded', uploaded_at = COALESCE(uploaded_at, ?) "
      "WHERE segment_id = ?",
      <Object?>[timestamp, segmentId],
    );
    if (updated == 0) throw StateError('Outbox segment does not exist.');
  }

  /// Decrypts, validates, materializes and advances one remote stream in one
  /// transaction. The caller supplies raw object bytes and an event handler.
  /// Unknown events can be retained while the handler deliberately no-ops.
  /// Returns false only when the same immutable object bytes were applied.
  static Future<bool> applyRemoteSegment(
    Transaction transaction, {
    required List<int> rootKey,
    required List<int> envelopeBytes,
    required String objectKey,
    required FutureOr<void> Function(
      Transaction transaction,
      Map<String, Object?> event,
    )
    applyEvent,
    DateTime? now,
  }) async {
    if (envelopeBytes.isEmpty ||
        envelopeBytes.length > maxSegmentEnvelopeBytes) {
      throw const FormatException('Remote envelope size is invalid');
    }
    final rawBytes = Uint8List.fromList(envelopeBytes);
    final decodedEnvelope = jsonDecode(utf8.decode(rawBytes));
    if (decodedEnvelope is! Map) {
      throw const FormatException('Remote segment envelope must be an object');
    }
    final envelope = SegmentEnvelope.fromJson(
      Map<String, Object?>.from(decodedEnvelope),
    );
    final expectedObjectKey = objectKeyFor(
      spaceId: envelope.spaceId,
      deviceId: envelope.deviceId,
      firstSeq: envelope.firstSeq,
      lastSeq: envelope.lastSeq,
      segmentId: envelope.segmentId,
    );
    if (objectKey != expectedObjectKey) {
      throw const FormatException(
        'Remote object key does not match its envelope',
      );
    }
    final digest = await Sha256().hash(rawBytes);
    final digestHex = digest.bytes
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();

    final duplicateRows = await transaction.query(
      _inboxTable,
      columns: <String>['object_key', 'envelope_sha256'],
      where: 'space_id = ? AND segment_id = ?',
      whereArgs: <Object?>[envelope.spaceId, envelope.segmentId],
      limit: 1,
    );
    if (duplicateRows.isNotEmpty) {
      final duplicate = duplicateRows.single;
      if (duplicate['object_key'] == objectKey &&
          duplicate['envelope_sha256'] == digestHex) {
        return false;
      }
      throw const SyncForkException(
        'The same segment ID was received with different object bytes.',
      );
    }

    final localDevice = await transaction.query(
      _localDeviceTable,
      columns: <String>['device_id'],
      where: 'singleton = 1',
      limit: 1,
    );
    if (localDevice.isEmpty) {
      throw StateError('Initialize the local FRAME Sync device first.');
    }
    if (localDevice.single['device_id'] == envelope.deviceId) {
      throw const SyncForkException(
        'A device must not download and apply its own event stream.',
      );
    }

    final cursorRows = await transaction.query(
      _cursorsTable,
      columns: <String>['last_applied_seq'],
      where: 'space_id = ? AND device_id = ?',
      whereArgs: <Object?>[envelope.spaceId, envelope.deviceId],
      limit: 1,
    );
    final lastApplied = cursorRows.isEmpty
        ? BigInt.zero
        : _parseSyncWatermark(
            cursorRows.single['last_applied_seq']! as String,
            'remote cursor',
          );
    final expectedFirst = lastApplied + BigInt.one;
    final actualFirst = _parseSyncPositiveSequence(envelope.firstSeq);
    if (actualFirst > expectedFirst) {
      throw SyncGapException(
        deviceId: envelope.deviceId,
        expectedFirstSeq: expectedFirst.toString(),
        actualFirstSeq: envelope.firstSeq,
      );
    }
    if (actualFirst < expectedFirst) {
      throw SyncForkException(
        'A different segment overlaps the applied range for '
        '${envelope.deviceId} at ${envelope.firstSeq}.',
      );
    }

    final plaintext = await decryptSegment(
      rootKey: rootKey,
      envelope: envelope,
    );
    final decodedPayload = jsonDecode(utf8.decode(plaintext));
    if (decodedPayload is! Map<String, dynamic>) {
      throw const FormatException(
        'Decrypted segment payload must be an object',
      );
    }
    if (decodedPayload.length != 3 ||
        decodedPayload['format'] != 'frame-sync-segment' ||
        decodedPayload['segment_version'] != 1 ||
        decodedPayload['events'] is! List) {
      throw const FormatException('Invalid decrypted segment payload');
    }
    final rawEvents = decodedPayload['events'] as List<dynamic>;
    if (rawEvents.length != envelope.eventCount) {
      throw const FormatException(
        'Decrypted event_count does not match envelope',
      );
    }

    final events = <Map<String, Object?>>[];
    var expectedSequence = actualFirst;
    for (final rawEvent in rawEvents) {
      if (rawEvent is! Map) {
        throw const FormatException('Segment event must be an object');
      }
      final event = Map<String, Object?>.from(rawEvent);
      _validateEvent(event, envelope.deviceId);
      final sequence = _parseSyncPositiveSequence(event['seq']! as String);
      if (sequence != expectedSequence) {
        throw const FormatException(
          'Segment events are not strictly contiguous',
        );
      }
      expectedSequence += BigInt.one;
      if (utf8.encode(canonicalJson(event)).length > maxEventPlaintextBytes) {
        throw const FormatException('A remote event exceeds the 64 KiB limit');
      }
      events.add(event);
    }
    if (events.first['seq'] != envelope.firstSeq ||
        events.last['seq'] != envelope.lastSeq) {
      throw const FormatException(
        'Inner and outer segment sequence ranges differ',
      );
    }

    final timestamp = (now ?? DateTime.now()).toUtc().millisecondsSinceEpoch;
    for (final event in events) {
      final eventId = event['event_id']! as String;
      final sequence = event['seq']! as String;
      final collisions = await transaction.query(
        _eventsTable,
        columns: <String>['event_id', 'device_id', 'seq'],
        where: 'event_id = ? OR (device_id = ? AND seq = ?)',
        whereArgs: <Object?>[eventId, envelope.deviceId, sequence],
        limit: 1,
      );
      if (collisions.isNotEmpty) {
        throw SyncForkException(
          'Event identity or device sequence collision at $sequence.',
        );
      }
      await transaction.insert(_eventsTable, <String, Object?>{
        'event_id': eventId,
        'device_id': envelope.deviceId,
        'seq': sequence,
        'direction': 'remote',
        'event_json': canonicalJson(event),
        'created_at': timestamp,
      });
      await applyEvent(transaction, event);
    }

    await transaction.insert(_inboxTable, <String, Object?>{
      'space_id': envelope.spaceId,
      'segment_id': envelope.segmentId,
      'device_id': envelope.deviceId,
      'first_seq': envelope.firstSeq,
      'last_seq': envelope.lastSeq,
      'event_count': envelope.eventCount,
      'object_key': objectKey,
      'envelope_sha256': digestHex,
      'applied_at': timestamp,
    });
    await transaction.rawInsert(
      'INSERT INTO $_cursorsTable '
      '(space_id, device_id, last_applied_seq, updated_at) '
      'VALUES (?, ?, ?, ?) '
      'ON CONFLICT(space_id, device_id) DO UPDATE SET '
      'last_applied_seq = excluded.last_applied_seq, '
      'updated_at = excluded.updated_at',
      <Object?>[
        envelope.spaceId,
        envelope.deviceId,
        envelope.lastSeq,
        timestamp,
      ],
    );
    return true;
  }

  static Future<String> remoteCursor(
    DatabaseExecutor executor, {
    required String spaceId,
    required String deviceId,
  }) async {
    _validateUuidV4(spaceId, 'space_id');
    _validateUuidV4(deviceId, 'device_id');
    final rows = await executor.query(
      _cursorsTable,
      columns: <String>['last_applied_seq'],
      where: 'space_id = ? AND device_id = ?',
      whereArgs: <Object?>[spaceId, deviceId],
      limit: 1,
    );
    return rows.isEmpty ? '0' : rows.single['last_applied_seq']! as String;
  }

  static String objectKeyFor({
    required String spaceId,
    required String deviceId,
    required String firstSeq,
    required String lastSeq,
    required String segmentId,
  }) {
    _validateUuidV4(spaceId, 'space_id');
    _validateUuidV4(deviceId, 'device_id');
    _validateUuidV4(segmentId, 'segment_id');
    final first = _parseSyncPositiveSequence(firstSeq);
    final last = _parseSyncPositiveSequence(lastSeq);
    if (last < first) throw const FormatException('Invalid object key range');
    return 'frame-sync/$spaceId/v1/segments/$deviceId/'
        '${first.toString().padLeft(20, '0')}-'
        '${last.toString().padLeft(20, '0')}-$segmentId.json';
  }

  static OutboxSegment _outboxFromRow(Map<String, Object?> row) {
    final rawBytes = row['envelope_bytes'];
    if (rawBytes is! List<int>) {
      throw const FormatException('Outbox envelope bytes are not a BLOB');
    }
    return OutboxSegment(
      spaceId: row['space_id']! as String,
      deviceId: row['device_id']! as String,
      segmentId: row['segment_id']! as String,
      firstSeq: row['first_seq']! as String,
      lastSeq: row['last_seq']! as String,
      eventCount: row['event_count']! as int,
      objectKey: row['object_key']! as String,
      envelopeBytes: Uint8List.fromList(rawBytes),
      status: row['status']! as String,
      attemptCount: row['attempt_count']! as int,
      lastAttemptAt: row['last_attempt_at'] as int?,
    );
  }

  static void _validateUuidV5(String value, String label) {
    if (!_uuidV5.hasMatch(value)) {
      throw FormatException('$label must be a canonical lowercase UUIDv5');
    }
  }

  static void _validateEventDraft(LocalEventDraft draft) {
    if (!_syncEventType.hasMatch(draft.type) || draft.type.length > 96) {
      throw const FormatException('Invalid event type');
    }
    if (draft.eventVersion < 1 || draft.eventVersion > 9007199254740991) {
      throw const FormatException('Invalid event_version');
    }
    if (draft.eventId != null) _validateUuidV4(draft.eventId!, 'event_id');
    if (draft.entityRef != null) _validateEntityRef(draft.entityRef!);
    canonicalJson(draft.payload);
  }

  static void _validateEvent(
    Map<String, Object?> event,
    String sourceDeviceId,
  ) {
    const required = <String>{
      'event_id',
      'event_version',
      'seq',
      'occurred_at',
      'causal',
      'type',
      'entity_ref',
      'payload',
    };
    if (!event.keys.toSet().containsAll(required)) {
      throw const FormatException('Remote event is missing required fields');
    }
    _validateUuidV4(event['event_id']! as String, 'event_id');
    final version = event['event_version'];
    if (version is! int || version < 1 || version > 9007199254740991) {
      throw const FormatException('Invalid event_version');
    }
    if (event['seq'] is! String) {
      throw const FormatException('Event seq must be a decimal string');
    }
    _parseSyncPositiveSequence(event['seq']! as String);
    final occurredAt = event['occurred_at'];
    if (occurredAt is! String ||
        !occurredAt.endsWith('Z') ||
        DateTime.tryParse(occurredAt) == null) {
      throw const FormatException(
        'occurred_at must be a UTC RFC3339 timestamp',
      );
    }
    final causal = event['causal'];
    if (causal is! Map) {
      throw const FormatException('Invalid causal vector');
    }
    for (final entry in causal.entries) {
      if (entry.key is! String || entry.value is! String) {
        throw const FormatException('Invalid causal vector entry');
      }
      final causalDeviceId = entry.key as String;
      if (causalDeviceId == sourceDeviceId) {
        throw const FormatException(
          'Causal vector must omit its own device ID',
        );
      }
      _validateUuidV4(causalDeviceId, 'causal device_id');
      _parseSyncPositiveSequence(entry.value as String);
    }
    final type = event['type'];
    if (type is! String || type.length > 96 || !_syncEventType.hasMatch(type)) {
      throw const FormatException('Invalid event type');
    }
    final entityRef = event['entity_ref'];
    if (entityRef != null) {
      if (entityRef is! Map) {
        throw const FormatException('entity_ref must be an object or null');
      }
      _validateEntityRef(Map<String, Object?>.from(entityRef));
    }
    if (event['payload'] is! Map) {
      throw const FormatException('Event payload must be an object');
    }
    canonicalJson(event);
  }

  /// Canonicalizes a WebDAV/HTTP media root without copying authentication
  /// material into event identity. Query, user-info and fragments are omitted.
  /// A source's path is part of its identity and is normalized to a trailing slash.
  static String canonicalSourceUri(String sourceUri) {
    final parsed = Uri.tryParse(sourceUri.trim());
    if (parsed == null ||
        !parsed.hasAuthority ||
        parsed.host.isEmpty ||
        !const <String>{'http', 'https'}.contains(parsed.scheme.toLowerCase())) {
      throw const FormatException('Media source must be an absolute HTTP(S) URI.');
    }
    final scheme = parsed.scheme.toLowerCase();
    final normalizedPath = parsed.normalizePath().path;
    var path = normalizedPath.isEmpty ? '/' : normalizedPath;
    if (!path.endsWith('/')) path = '$path/';
    final isDefaultPort =
        (scheme == 'https' && parsed.port == 443) ||
        (scheme == 'http' && parsed.port == 80);
    final port = parsed.hasPort && !isDefaultPort ? parsed.port : null;
    return Uri(
      scheme: scheme,
      host: parsed.host.toLowerCase(),
      port: port,
      path: path,
    ).toString();
  }

  /// Stable UUIDv5 source key shared by clients configured for the same root.
  /// Credentials, query parameters and fragments never enter the key.
  static String stableSourceKeyForUri(String sourceUri) {
    final canonical = canonicalSourceUri(sourceUri);
    return _uuidGenerator.v5(Namespace.url.value, canonical);
  }

  static void _validateEntityRef(Map<String, Object?> reference) {
    const modules = <String>{'audio', 'cinema', 'books'};
    if (!modules.contains(reference['module'])) {
      throw const FormatException('Invalid entity_ref module');
    }
    if (reference['kind'] is! String ||
        (reference['kind']! as String).isEmpty ||
        (reference['kind']! as String).length > 48) {
      throw const FormatException('Invalid entity_ref kind');
    }
    if (reference['source_key'] is! String) {
      throw const FormatException('Invalid entity_ref source_key');
    }
    _validateUuidV5(reference['source_key']! as String, 'source_key');
    if (reference['resource_key'] is! String ||
        (reference['resource_key']! as String).isEmpty ||
        (reference['resource_key']! as String).length > 2048) {
      throw const FormatException('Invalid entity_ref resource_key');
    }
  }

  static BigInt _parseSyncPositiveSequence(String value) {
    if (!_syncPositiveSequence.hasMatch(value)) {
      throw const FormatException('Invalid positive uint64 sequence');
    }
    final result = BigInt.parse(value);
    if (result > _maxUint64) {
      throw const FormatException('Sequence exceeds uint64');
    }
    return result;
  }

  static BigInt _parseSyncWatermark(String value, String label) {
    if (!_syncWatermark.hasMatch(value)) {
      throw FormatException('Invalid $label');
    }
    final result = BigInt.parse(value);
    if (result > _maxUint64) throw FormatException('$label exceeds uint64');
    return result;
  }

  static String _newSyncUuidV4() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    final hex = bytes
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
    return '${hex.substring(0, 8)}-'
        '${hex.substring(8, 12)}-'
        '${hex.substring(12, 16)}-'
        '${hex.substring(16, 20)}-'
        '${hex.substring(20)}';
  }
}
);
final RegExp _syncPositiveSequence = RegExp(r'^[1-9][0-9]{0,19}$');
final RegExp _syncWatermark = RegExp(r'^(0|[1-9][0-9]{0,19})$');

class LocalEventDraft {
  LocalEventDraft({
    required this.type,
    required this.payload,
    this.entityRef,
    this.eventVersion = 1,
    this.eventId,
    this.occurredAt,
  });

  final String type;
  final Map<String, Object?> payload;
  final Map<String, Object?>? entityRef;
  final int eventVersion;
  final String? eventId;
  final DateTime? occurredAt;
}

class OutboxSegment {
  const OutboxSegment({
    required this.spaceId,
    required this.deviceId,
    required this.segmentId,
    required this.firstSeq,
    required this.lastSeq,
    required this.eventCount,
    required this.objectKey,
    required this.envelopeBytes,
    required this.status,
    required this.attemptCount,
    this.lastAttemptAt,
  });

  final String spaceId;
  final String deviceId;
  final String segmentId;
  final String firstSeq;
  final String lastSeq;
  final int eventCount;
  final String objectKey;
  final Uint8List envelopeBytes;
  final String status;
  final int attemptCount;
  final int? lastAttemptAt;
}

class SyncGapException implements Exception {
  const SyncGapException({
    required this.deviceId,
    required this.expectedFirstSeq,
    required this.actualFirstSeq,
  });

  final String deviceId;
  final String expectedFirstSeq;
  final String actualFirstSeq;

  @override
  String toString() =>
      'FRAME Sync gap for $deviceId: expected $expectedFirstSeq, got $actualFirstSeq';
}

class SyncForkException implements Exception {
  const SyncForkException(this.message);

  final String message;

  @override
  String toString() => 'FRAME Sync fork/collision: $message';
}

/// Mutations require a Transaction so domain writes, journal/outbox writes,
/// remote materialization and cursor advancement can share one SQLite commit.
class FrameSyncLocalStore {
  FrameSyncLocalStore._();

  static const String _localDeviceTable = 'frame_sync_local_device';
  static const String _eventsTable = 'frame_sync_events';
  static const String _outboxTable = 'frame_sync_outbox';
  static const String _cursorsTable = 'frame_sync_remote_cursors';
  static const String _inboxTable = 'frame_sync_inbox_segments';

  static Future<void> createSchema(DatabaseExecutor executor) async {
    await executor.execute('''
      CREATE TABLE IF NOT EXISTS $_localDeviceTable (
        singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
        device_id TEXT NOT NULL UNIQUE,
        last_seq TEXT NOT NULL DEFAULT '0',
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      )
    ''');
    await executor.execute('''
      CREATE TABLE IF NOT EXISTS $_eventsTable (
        event_id TEXT PRIMARY KEY,
        device_id TEXT NOT NULL,
        seq TEXT NOT NULL,
        direction TEXT NOT NULL CHECK (direction IN ('local', 'remote')),
        event_json TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        UNIQUE(device_id, seq)
      )
    ''');
    await executor.execute(
      'CREATE INDEX IF NOT EXISTS idx_frame_sync_events_direction_seq '
      'ON $_eventsTable(direction, device_id, LENGTH(seq), seq)',
    );
    await executor.execute('''
      CREATE TABLE IF NOT EXISTS $_outboxTable (
        segment_id TEXT PRIMARY KEY,
        space_id TEXT NOT NULL,
        device_id TEXT NOT NULL,
        first_seq TEXT NOT NULL,
        last_seq TEXT NOT NULL,
        event_count INTEGER NOT NULL CHECK (event_count BETWEEN 1 AND 100),
        object_key TEXT NOT NULL UNIQUE,
        envelope_bytes BLOB NOT NULL,
        status TEXT NOT NULL DEFAULT 'pending'
          CHECK (status IN ('pending', 'uploaded')),
        attempt_count INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL,
        last_attempt_at INTEGER,
        uploaded_at INTEGER,
        UNIQUE(space_id, device_id, first_seq)
      )
    ''');
    await executor.execute(
      'CREATE INDEX IF NOT EXISTS idx_frame_sync_outbox_pending '
      'ON $_outboxTable(space_id, status, LENGTH(first_seq), first_seq)',
    );
    await executor.execute('''
      CREATE TABLE IF NOT EXISTS $_cursorsTable (
        space_id TEXT NOT NULL,
        device_id TEXT NOT NULL,
        last_applied_seq TEXT NOT NULL DEFAULT '0',
        updated_at INTEGER NOT NULL,
        PRIMARY KEY(space_id, device_id)
      )
    ''');
    await executor.execute('''
      CREATE TABLE IF NOT EXISTS $_inboxTable (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        space_id TEXT NOT NULL,
        segment_id TEXT NOT NULL,
        device_id TEXT NOT NULL,
        first_seq TEXT NOT NULL,
        last_seq TEXT NOT NULL,
        event_count INTEGER NOT NULL,
        object_key TEXT NOT NULL,
        envelope_sha256 TEXT NOT NULL,
        applied_at INTEGER NOT NULL,
        UNIQUE(space_id, segment_id),
        UNIQUE(space_id, device_id, first_seq),
        UNIQUE(object_key)
      )
    ''');
  }

  /// Device ID is non-secret, but must remain unique to one installation.
  /// A cloned/restored database cannot silently continue under a new identity.
  static Future<void> initializeLocalDevice(
    Transaction transaction, {
    required String deviceId,
    DateTime? now,
  }) async {
    _validateUuidV4(deviceId, 'device_id');
    final timestamp = (now ?? DateTime.now()).toUtc().millisecondsSinceEpoch;
    final existing = await transaction.query(
      _localDeviceTable,
      columns: <String>['device_id'],
      where: 'singleton = 1',
      limit: 1,
    );
    if (existing.isEmpty) {
      await transaction.insert(_localDeviceTable, <String, Object?>{
        'singleton': 1,
        'device_id': deviceId,
        'last_seq': '0',
        'created_at': timestamp,
        'updated_at': timestamp,
      });
      return;
    }
    if (existing.single['device_id'] != deviceId) {
      throw StateError(
        'This database belongs to device ${existing.single['device_id']}; '
        'it cannot continue as $deviceId.',
      );
    }
  }

  /// Append within the same transaction as the corresponding domain mutation.
  /// Causal vectors include applied remote streams only; same-device ordering
  /// is represented by seq, so the creating device is deliberately omitted.
  static Future<List<Map<String, Object?>>> appendLocalEvents(
    Transaction transaction, {
    required List<LocalEventDraft> drafts,
    String? spaceId,
    DateTime? now,
  }) async {
    if (drafts.isEmpty) return const <Map<String, Object?>>[];
    if (drafts.length > maxSegmentEvents) {
      throw const FormatException(
        'A local append batch may contain at most 100 events',
      );
    }
    if (spaceId != null) _validateUuidV4(spaceId, 'space_id');

    final localRows = await transaction.query(
      _localDeviceTable,
      where: 'singleton = 1',
      limit: 1,
    );
    if (localRows.isEmpty) {
      throw StateError('Initialize the local FRAME Sync device first.');
    }
    final localDeviceId = localRows.single['device_id']! as String;
    var lastSequence = _parseSyncWatermark(
      localRows.single['last_seq']! as String,
      'local last_seq',
    );

    final causal = <String, String>{};
    if (spaceId != null) {
      final cursorRows = await transaction.query(
        _cursorsTable,
        columns: <String>['device_id', 'last_applied_seq'],
        where: 'space_id = ?',
        whereArgs: <Object?>[spaceId],
      );
      for (final row in cursorRows) {
        final remoteDeviceId = row['device_id']! as String;
        final watermark = row['last_applied_seq']! as String;
        _parseSyncWatermark(watermark, 'remote cursor');
        if (remoteDeviceId != localDeviceId && watermark != '0') {
          causal[remoteDeviceId] = watermark;
        }
      }
    }

    final baseTime = (now ?? DateTime.now()).toUtc();
    final createdEvents = <Map<String, Object?>>[];
    for (var index = 0; index < drafts.length; index++) {
      final draft = drafts[index];
      _validateEventDraft(draft);
      lastSequence += BigInt.one;
      if (lastSequence > _maxUint64) {
        throw const FormatException('Local device sequence exhausted uint64');
      }
      final eventId = draft.eventId ?? _newSyncUuidV4();
      final occurredAt = (draft.occurredAt ?? baseTime)
          .toUtc()
          .toIso8601String();
      final event = <String, Object?>{
        'event_id': eventId,
        'event_version': draft.eventVersion,
        'seq': lastSequence.toString(),
        'occurred_at': occurredAt,
        'causal': Map<String, String>.from(causal),
        'type': draft.type,
        'entity_ref': draft.entityRef,
        'payload': draft.payload,
      };
      final eventJson = canonicalJson(event);
      if (utf8.encode(eventJson).length > maxEventPlaintextBytes) {
        throw const FormatException('A single event exceeds the 64 KiB limit');
      }
      await transaction.insert(_eventsTable, <String, Object?>{
        'event_id': eventId,
        'device_id': localDeviceId,
        'seq': lastSequence.toString(),
        'direction': 'local',
        'event_json': eventJson,
        'created_at': baseTime.millisecondsSinceEpoch + index,
      });
      createdEvents.add(event);
    }

    await transaction.update(_localDeviceTable, <String, Object?>{
      'last_seq': lastSequence.toString(),
      'updated_at': baseTime.millisecondsSinceEpoch,
    }, where: 'singleton = 1');
    return createdEvents;
  }

  /// Builds the next contiguous segment and stores its encrypted bytes before
  /// returning. Repeated uploads must read these bytes, never encrypt again.
  static Future<OutboxSegment?> prepareNextOutboxSegment(
    Transaction transaction, {
    required String spaceId,
    required List<int> rootKey,
    String? segmentId,
    List<int>? nonce,
    DateTime? now,
  }) async {
    _validateUuidV4(spaceId, 'space_id');
    final deviceRows = await transaction.query(
      _localDeviceTable,
      where: 'singleton = 1',
      limit: 1,
    );
    if (deviceRows.isEmpty) {
      throw StateError('Initialize the local FRAME Sync device first.');
    }
    final deviceId = deviceRows.single['device_id']! as String;
    final lastSequence = _parseSyncWatermark(
      deviceRows.single['last_seq']! as String,
      'local last_seq',
    );
    final eventRows = await transaction.query(
      _eventsTable,
      where: "device_id = ? AND direction = 'local'",
      whereArgs: <Object?>[deviceId],
      orderBy: 'LENGTH(seq), seq',
    );

    var journalExpected = BigInt.one;
    for (final row in eventRows) {
      final sequence = _parseSyncPositiveSequence(row['seq']! as String);
      if (sequence != journalExpected) {
        throw StateError(
          'Local event journal gap: expected $journalExpected, got $sequence.',
        );
      }
      journalExpected += BigInt.one;
    }
    if (journalExpected - BigInt.one != lastSequence) {
      throw StateError(
        'Local device sequence does not match the durable journal.',
      );
    }

    final outboxRows = await transaction.query(
      _outboxTable,
      columns: <String>['first_seq', 'last_seq'],
      where: 'space_id = ? AND device_id = ?',
      whereArgs: <Object?>[spaceId, deviceId],
    );
    final coveredRanges = outboxRows
        .map(
          (row) => (
            _parseSyncPositiveSequence(row['first_seq']! as String),
            _parseSyncPositiveSequence(row['last_seq']! as String),
          ),
        )
        .toList(growable: false);
    bool isCovered(BigInt sequence) => coveredRanges.any(
      (range) => sequence >= range.$1 && sequence <= range.$2,
    );

    final selected = <Map<String, Object?>>[];
    final selectedEvents = <Map<String, Object?>>[];
    BigInt? expectedNext;
    Uint8List? selectedPayload;
    for (final row in eventRows) {
      final sequence = _parseSyncPositiveSequence(row['seq']! as String);
      if (isCovered(sequence)) {
        if (selected.isNotEmpty) break;
        continue;
      }
      if (selected.isNotEmpty && sequence != expectedNext) {
        throw StateError('Local outbox candidate contains a sequence gap.');
      }
      final eventDecoded = jsonDecode(row['event_json']! as String);
      if (eventDecoded is! Map) {
        throw const FormatException('Stored local event is not a JSON object');
      }
      final event = Map<String, Object?>.from(eventDecoded);
      if (event['seq'] != sequence.toString()) {
        throw StateError('Stored local event sequence does not match its row.');
      }
      final candidateEvents = <Map<String, Object?>>[...selectedEvents, event];
      final candidatePayload = utf8.encode(
        canonicalJson(<String, Object?>{
          'format': 'frame-sync-segment',
          'segment_version': 1,
          'events': candidateEvents,
        }),
      );
      if (selected.isNotEmpty &&
          candidatePayload.length > targetSegmentPlaintextBytes) {
        break;
      }
      if (candidatePayload.length > maxSegmentPlaintextBytes) {
        throw const FormatException('Segment plaintext exceeds 512 KiB');
      }
      if (utf8.encode(canonicalJson(event)).length > maxEventPlaintextBytes) {
        throw const FormatException('A stored event exceeds 64 KiB');
      }
      selected.add(row);
      selectedEvents.add(event);
      selectedPayload = Uint8List.fromList(candidatePayload);
      expectedNext = sequence + BigInt.one;
      if (selected.length >= maxSegmentEvents) break;
    }
    if (selected.isEmpty || selectedPayload == null) return null;

    final firstSequence = selected.first['seq']! as String;
    final lastSequenceText = _parseSyncPositiveSequence(
      selected.last['seq']! as String,
    ).toString();
    final chosenSegmentId = segmentId ?? _newSyncUuidV4();
    _validateUuidV4(chosenSegmentId, 'segment_id');
    final metadata = SegmentMetadata(
      spaceId: spaceId,
      deviceId: deviceId,
      segmentId: chosenSegmentId,
      firstSeq: firstSequence,
      lastSeq: lastSequenceText,
      eventCount: selected.length,
    );
    final encrypted = await encryptSegment(
      rootKey: rootKey,
      metadata: metadata,
      plaintext: selectedPayload,
      nonce: nonce,
    );
    final envelopeBytes = Uint8List.fromList(
      utf8.encode(canonicalJson(encrypted.toJson())),
    );
    if (envelopeBytes.length > maxSegmentEnvelopeBytes) {
      throw const FormatException('Encrypted segment envelope is too large');
    }
    final objectKey = objectKeyFor(
      spaceId: spaceId,
      deviceId: deviceId,
      firstSeq: firstSequence,
      lastSeq: lastSequenceText,
      segmentId: chosenSegmentId,
    );
    final timestamp = (now ?? DateTime.now()).toUtc().millisecondsSinceEpoch;
    await transaction.insert(_outboxTable, <String, Object?>{
      'segment_id': chosenSegmentId,
      'space_id': spaceId,
      'device_id': deviceId,
      'first_seq': firstSequence,
      'last_seq': lastSequenceText,
      'event_count': selected.length,
      'object_key': objectKey,
      'envelope_bytes': envelopeBytes,
      'status': 'pending',
      'attempt_count': 0,
      'created_at': timestamp,
    });

    return OutboxSegment(
      spaceId: spaceId,
      deviceId: deviceId,
      segmentId: chosenSegmentId,
      firstSeq: firstSequence,
      lastSeq: lastSequenceText,
      eventCount: selected.length,
      objectKey: objectKey,
      envelopeBytes: envelopeBytes,
      status: 'pending',
      attemptCount: 0,
    );
  }

  static Future<List<OutboxSegment>> listPendingOutbox(
    DatabaseExecutor executor, {
    required String spaceId,
    int limit = 100,
  }) async {
    _validateUuidV4(spaceId, 'space_id');
    if (limit < 1 || limit > 1000) {
      throw RangeError.range(limit, 1, 1000, 'limit');
    }
    final rows = await executor.query(
      _outboxTable,
      where: "space_id = ? AND status = 'pending'",
      whereArgs: <Object?>[spaceId],
      orderBy: 'LENGTH(first_seq), first_seq',
      limit: limit,
    );
    return rows.map(_outboxFromRow).toList(growable: false);
  }

  static Future<void> recordUploadAttempt(
    Transaction transaction, {
    required String segmentId,
    DateTime? now,
  }) async {
    _validateUuidV4(segmentId, 'segment_id');
    final timestamp = (now ?? DateTime.now()).toUtc().millisecondsSinceEpoch;
    final updated = await transaction.rawUpdate(
      "UPDATE $_outboxTable "
      "SET attempt_count = attempt_count + 1, last_attempt_at = ? "
      "WHERE segment_id = ? AND status = 'pending'",
      <Object?>[timestamp, segmentId],
    );
    if (updated == 0) {
      final exists = await transaction.query(
        _outboxTable,
        columns: <String>['segment_id'],
        where: 'segment_id = ?',
        whereArgs: <Object?>[segmentId],
        limit: 1,
      );
      if (exists.isEmpty) throw StateError('Outbox segment does not exist.');
    }
  }

  static Future<void> markUploaded(
    Transaction transaction, {
    required String segmentId,
    DateTime? now,
  }) async {
    _validateUuidV4(segmentId, 'segment_id');
    final timestamp = (now ?? DateTime.now()).toUtc().millisecondsSinceEpoch;
    final updated = await transaction.rawUpdate(
      "UPDATE $_outboxTable "
      "SET status = 'uploaded', uploaded_at = COALESCE(uploaded_at, ?) "
      "WHERE segment_id = ?",
      <Object?>[timestamp, segmentId],
    );
    if (updated == 0) throw StateError('Outbox segment does not exist.');
  }

  /// Decrypts, validates, materializes and advances one remote stream in one
  /// transaction. The caller supplies raw object bytes and an event handler.
  /// Unknown events can be retained while the handler deliberately no-ops.
  /// Returns false only when the same immutable object bytes were applied.
  static Future<bool> applyRemoteSegment(
    Transaction transaction, {
    required List<int> rootKey,
    required List<int> envelopeBytes,
    required String objectKey,
    required FutureOr<void> Function(
      Transaction transaction,
      Map<String, Object?> event,
    )
    applyEvent,
    DateTime? now,
  }) async {
    if (envelopeBytes.isEmpty ||
        envelopeBytes.length > maxSegmentEnvelopeBytes) {
      throw const FormatException('Remote envelope size is invalid');
    }
    final rawBytes = Uint8List.fromList(envelopeBytes);
    final decodedEnvelope = jsonDecode(utf8.decode(rawBytes));
    if (decodedEnvelope is! Map) {
      throw const FormatException('Remote segment envelope must be an object');
    }
    final envelope = SegmentEnvelope.fromJson(
      Map<String, Object?>.from(decodedEnvelope),
    );
    final expectedObjectKey = objectKeyFor(
      spaceId: envelope.spaceId,
      deviceId: envelope.deviceId,
      firstSeq: envelope.firstSeq,
      lastSeq: envelope.lastSeq,
      segmentId: envelope.segmentId,
    );
    if (objectKey != expectedObjectKey) {
      throw const FormatException(
        'Remote object key does not match its envelope',
      );
    }
    final digest = await Sha256().hash(rawBytes);
    final digestHex = digest.bytes
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();

    final duplicateRows = await transaction.query(
      _inboxTable,
      columns: <String>['object_key', 'envelope_sha256'],
      where: 'space_id = ? AND segment_id = ?',
      whereArgs: <Object?>[envelope.spaceId, envelope.segmentId],
      limit: 1,
    );
    if (duplicateRows.isNotEmpty) {
      final duplicate = duplicateRows.single;
      if (duplicate['object_key'] == objectKey &&
          duplicate['envelope_sha256'] == digestHex) {
        return false;
      }
      throw const SyncForkException(
        'The same segment ID was received with different object bytes.',
      );
    }

    final localDevice = await transaction.query(
      _localDeviceTable,
      columns: <String>['device_id'],
      where: 'singleton = 1',
      limit: 1,
    );
    if (localDevice.isEmpty) {
      throw StateError('Initialize the local FRAME Sync device first.');
    }
    if (localDevice.single['device_id'] == envelope.deviceId) {
      throw const SyncForkException(
        'A device must not download and apply its own event stream.',
      );
    }

    final cursorRows = await transaction.query(
      _cursorsTable,
      columns: <String>['last_applied_seq'],
      where: 'space_id = ? AND device_id = ?',
      whereArgs: <Object?>[envelope.spaceId, envelope.deviceId],
      limit: 1,
    );
    final lastApplied = cursorRows.isEmpty
        ? BigInt.zero
        : _parseSyncWatermark(
            cursorRows.single['last_applied_seq']! as String,
            'remote cursor',
          );
    final expectedFirst = lastApplied + BigInt.one;
    final actualFirst = _parseSyncPositiveSequence(envelope.firstSeq);
    if (actualFirst > expectedFirst) {
      throw SyncGapException(
        deviceId: envelope.deviceId,
        expectedFirstSeq: expectedFirst.toString(),
        actualFirstSeq: envelope.firstSeq,
      );
    }
    if (actualFirst < expectedFirst) {
      throw SyncForkException(
        'A different segment overlaps the applied range for '
        '${envelope.deviceId} at ${envelope.firstSeq}.',
      );
    }

    final plaintext = await decryptSegment(
      rootKey: rootKey,
      envelope: envelope,
    );
    final decodedPayload = jsonDecode(utf8.decode(plaintext));
    if (decodedPayload is! Map<String, dynamic>) {
      throw const FormatException(
        'Decrypted segment payload must be an object',
      );
    }
    if (decodedPayload.length != 3 ||
        decodedPayload['format'] != 'frame-sync-segment' ||
        decodedPayload['segment_version'] != 1 ||
        decodedPayload['events'] is! List) {
      throw const FormatException('Invalid decrypted segment payload');
    }
    final rawEvents = decodedPayload['events'] as List<dynamic>;
    if (rawEvents.length != envelope.eventCount) {
      throw const FormatException(
        'Decrypted event_count does not match envelope',
      );
    }

    final events = <Map<String, Object?>>[];
    var expectedSequence = actualFirst;
    for (final rawEvent in rawEvents) {
      if (rawEvent is! Map) {
        throw const FormatException('Segment event must be an object');
      }
      final event = Map<String, Object?>.from(rawEvent);
      _validateEvent(event, envelope.deviceId);
      final sequence = _parseSyncPositiveSequence(event['seq']! as String);
      if (sequence != expectedSequence) {
        throw const FormatException(
          'Segment events are not strictly contiguous',
        );
      }
      expectedSequence += BigInt.one;
      if (utf8.encode(canonicalJson(event)).length > maxEventPlaintextBytes) {
        throw const FormatException('A remote event exceeds the 64 KiB limit');
      }
      events.add(event);
    }
    if (events.first['seq'] != envelope.firstSeq ||
        events.last['seq'] != envelope.lastSeq) {
      throw const FormatException(
        'Inner and outer segment sequence ranges differ',
      );
    }

    final timestamp = (now ?? DateTime.now()).toUtc().millisecondsSinceEpoch;
    for (final event in events) {
      final eventId = event['event_id']! as String;
      final sequence = event['seq']! as String;
      final collisions = await transaction.query(
        _eventsTable,
        columns: <String>['event_id', 'device_id', 'seq'],
        where: 'event_id = ? OR (device_id = ? AND seq = ?)',
        whereArgs: <Object?>[eventId, envelope.deviceId, sequence],
        limit: 1,
      );
      if (collisions.isNotEmpty) {
        throw SyncForkException(
          'Event identity or device sequence collision at $sequence.',
        );
      }
      await transaction.insert(_eventsTable, <String, Object?>{
        'event_id': eventId,
        'device_id': envelope.deviceId,
        'seq': sequence,
        'direction': 'remote',
        'event_json': canonicalJson(event),
        'created_at': timestamp,
      });
      await applyEvent(transaction, event);
    }

    await transaction.insert(_inboxTable, <String, Object?>{
      'space_id': envelope.spaceId,
      'segment_id': envelope.segmentId,
      'device_id': envelope.deviceId,
      'first_seq': envelope.firstSeq,
      'last_seq': envelope.lastSeq,
      'event_count': envelope.eventCount,
      'object_key': objectKey,
      'envelope_sha256': digestHex,
      'applied_at': timestamp,
    });
    await transaction.rawInsert(
      'INSERT INTO $_cursorsTable '
      '(space_id, device_id, last_applied_seq, updated_at) '
      'VALUES (?, ?, ?, ?) '
      'ON CONFLICT(space_id, device_id) DO UPDATE SET '
      'last_applied_seq = excluded.last_applied_seq, '
      'updated_at = excluded.updated_at',
      <Object?>[
        envelope.spaceId,
        envelope.deviceId,
        envelope.lastSeq,
        timestamp,
      ],
    );
    return true;
  }

  static Future<String> remoteCursor(
    DatabaseExecutor executor, {
    required String spaceId,
    required String deviceId,
  }) async {
    _validateUuidV4(spaceId, 'space_id');
    _validateUuidV4(deviceId, 'device_id');
    final rows = await executor.query(
      _cursorsTable,
      columns: <String>['last_applied_seq'],
      where: 'space_id = ? AND device_id = ?',
      whereArgs: <Object?>[spaceId, deviceId],
      limit: 1,
    );
    return rows.isEmpty ? '0' : rows.single['last_applied_seq']! as String;
  }

  static String objectKeyFor({
    required String spaceId,
    required String deviceId,
    required String firstSeq,
    required String lastSeq,
    required String segmentId,
  }) {
    _validateUuidV4(spaceId, 'space_id');
    _validateUuidV4(deviceId, 'device_id');
    _validateUuidV4(segmentId, 'segment_id');
    final first = _parseSyncPositiveSequence(firstSeq);
    final last = _parseSyncPositiveSequence(lastSeq);
    if (last < first) throw const FormatException('Invalid object key range');
    return 'frame-sync/$spaceId/v1/segments/$deviceId/'
        '${first.toString().padLeft(20, '0')}-'
        '${last.toString().padLeft(20, '0')}-$segmentId.json';
  }

  static OutboxSegment _outboxFromRow(Map<String, Object?> row) {
    final rawBytes = row['envelope_bytes'];
    if (rawBytes is! List<int>) {
      throw const FormatException('Outbox envelope bytes are not a BLOB');
    }
    return OutboxSegment(
      spaceId: row['space_id']! as String,
      deviceId: row['device_id']! as String,
      segmentId: row['segment_id']! as String,
      firstSeq: row['first_seq']! as String,
      lastSeq: row['last_seq']! as String,
      eventCount: row['event_count']! as int,
      objectKey: row['object_key']! as String,
      envelopeBytes: Uint8List.fromList(rawBytes),
      status: row['status']! as String,
      attemptCount: row['attempt_count']! as int,
      lastAttemptAt: row['last_attempt_at'] as int?,
    );
  }

  static void _validateEventDraft(LocalEventDraft draft) {
    if (!_syncEventType.hasMatch(draft.type) || draft.type.length > 96) {
      throw const FormatException('Invalid event type');
    }
    if (draft.eventVersion < 1 || draft.eventVersion > 9007199254740991) {
      throw const FormatException('Invalid event_version');
    }
    if (draft.eventId != null) _validateUuidV4(draft.eventId!, 'event_id');
    if (draft.entityRef != null) _validateEntityRef(draft.entityRef!);
    canonicalJson(draft.payload);
  }

  static void _validateEvent(
    Map<String, Object?> event,
    String sourceDeviceId,
  ) {
    const required = <String>{
      'event_id',
      'event_version',
      'seq',
      'occurred_at',
      'causal',
      'type',
      'entity_ref',
      'payload',
    };
    if (!event.keys.toSet().containsAll(required)) {
      throw const FormatException('Remote event is missing required fields');
    }
    _validateUuidV4(event['event_id']! as String, 'event_id');
    final version = event['event_version'];
    if (version is! int || version < 1 || version > 9007199254740991) {
      throw const FormatException('Invalid event_version');
    }
    if (event['seq'] is! String) {
      throw const FormatException('Event seq must be a decimal string');
    }
    _parseSyncPositiveSequence(event['seq']! as String);
    final occurredAt = event['occurred_at'];
    if (occurredAt is! String ||
        !occurredAt.endsWith('Z') ||
        DateTime.tryParse(occurredAt) == null) {
      throw const FormatException(
        'occurred_at must be a UTC RFC3339 timestamp',
      );
    }
    final causal = event['causal'];
    if (causal is! Map) {
      throw const FormatException('Invalid causal vector');
    }
    for (final entry in causal.entries) {
      if (entry.key is! String || entry.value is! String) {
        throw const FormatException('Invalid causal vector entry');
      }
      final causalDeviceId = entry.key as String;
      if (causalDeviceId == sourceDeviceId) {
        throw const FormatException(
          'Causal vector must omit its own device ID',
        );
      }
      _validateUuidV4(causalDeviceId, 'causal device_id');
      _parseSyncPositiveSequence(entry.value as String);
    }
    final type = event['type'];
    if (type is! String || type.length > 96 || !_syncEventType.hasMatch(type)) {
      throw const FormatException('Invalid event type');
    }
    final entityRef = event['entity_ref'];
    if (entityRef != null) {
      if (entityRef is! Map) {
        throw const FormatException('entity_ref must be an object or null');
      }
      _validateEntityRef(Map<String, Object?>.from(entityRef));
    }
    if (event['payload'] is! Map) {
      throw const FormatException('Event payload must be an object');
    }
    canonicalJson(event);
  }

  static void _validateEntityRef(Map<String, Object?> reference) {
    const modules = <String>{'audio', 'cinema', 'books'};
    if (!modules.contains(reference['module'])) {
      throw const FormatException('Invalid entity_ref module');
    }
    if (reference['kind'] is! String ||
        (reference['kind']! as String).isEmpty ||
        (reference['kind']! as String).length > 48) {
      throw const FormatException('Invalid entity_ref kind');
    }
    if (reference['source_key'] is! String) {
      throw const FormatException('Invalid entity_ref source_key');
    }
    _validateUuidV4(reference['source_key']! as String, 'source_key');
    if (reference['resource_key'] is! String ||
        (reference['resource_key']! as String).isEmpty ||
        (reference['resource_key']! as String).length > 2048) {
      throw const FormatException('Invalid entity_ref resource_key');
    }
  }

  static BigInt _parseSyncPositiveSequence(String value) {
    if (!_syncPositiveSequence.hasMatch(value)) {
      throw const FormatException('Invalid positive uint64 sequence');
    }
    final result = BigInt.parse(value);
    if (result > _maxUint64) {
      throw const FormatException('Sequence exceeds uint64');
    }
    return result;
  }

  static BigInt _parseSyncWatermark(String value, String label) {
    if (!_syncWatermark.hasMatch(value)) {
      throw FormatException('Invalid $label');
    }
    final result = BigInt.parse(value);
    if (result > _maxUint64) throw FormatException('$label exceeds uint64');
    return result;
  }

  static String _newSyncUuidV4() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    final hex = bytes
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
    return '${hex.substring(0, 8)}-'
        '${hex.substring(8, 12)}-'
        '${hex.substring(12, 16)}-'
        '${hex.substring(16, 20)}-'
        '${hex.substring(20)}';
  }
}
