# FRAME Sync V1 Conformance Tests

Both Dart and JavaScript implementations must pass the same language-neutral fixtures. A green unit-test suite in one language is not sufficient to establish interoperability. The deterministic crypto vector is [crypto-segment-v1.json](./fixtures/crypto-segment-v1.json); its root key and nonce are public test data and must never be reused in production.

## Executable JavaScript reference

The JavaScript reference is in tool/sync/frame_sync_crypto.mjs. Run its independent test suite with Node.js 22 using:

    node --test tool/sync/frame_sync_crypto.test.mjs

## Executable Dart reference

The independent Dart package is in packages/frame_sync. Run it from that directory:

    dart pub get
    dart format .
    dart analyze --fatal-infos
    dart test

The Dart and JavaScript implementations both consume the same crypto fixture. The conformance workflow runs both suites independently whenever protocol, reference code or fixture files change. Their shared deterministic encryption vector must remain byte-for-byte identical.

## Transactional local-store tests

The Dart package uses `sqflite_common` and `sqflite_common_ffi` so its package-level database tests use the same `DatabaseExecutor` / `Transaction` abstraction as the Flutter app's existing `sqflite` integration.

The current local-store implementation tests:

- Additive, repeatable creation of the local device, event journal, encrypted outbox, remote cursor and inbox receipt tables.
- Stable installation device identity and monotonic per-device sequence allocation.
- Domain-write and local event-journal rollback in one caller-owned transaction.
- Causal vectors built from already-applied remote cursors, excluding the event's own device.
- Persisted encrypted envelope bytes reused unchanged across upload retries.
- Atomic remote event journal, inbox receipt, caller materializer callback and cursor update.
- Exact duplicate delivery is idempotent; a sequence gap or overlapping fork does not advance the cursor.
- A domain-apply failure rolls back journal, inbox and cursor together.
- A file-backed SQLite database can be closed and reopened with the device identity/sequence, event journal, pending encrypted outbox bytes and remote cursor intact.

These are package-level SQLite tests. They do not establish that the existing Flutter app's schemaVersion 6 has been migrated to 7, or that its Books / Audio / Cinema repositories are wired to append sync events.

Latest code workflow: [Run 48709247902](https://github.com/KimKingv2/local-media-client/actions/runs/48709247902). Node.js 22 passed 8/8 tests; Dart 3.14.3 passed 19/19 tests (9 crypto + 10 local-store tests), formatter succeeded and `dart analyze --fatal-infos` reported no issues.

## Stable media source references

- The same canonical HTTP(S) media root derives the same RFC UUIDv5 source key on every runtime.
- User-info, query parameters and fragments are excluded from source identity and never copied into events.
- Scheme/host are lowercase, default ports are removed, path dot segments are normalized, path case is preserved and one trailing slash is enforced.
- The source-key fixture `https://example.test/dav/` maps to `3eba219c-84c4-5f59-a3f0-5d2d6e1857e2`.
- Device-local database source IDs must never be used as cross-device entity references.

## Canonical JSON

- Same input object produces byte-identical RFC 8785 JCS UTF-8 output in Dart and JavaScript.
- Reject invalid Unicode, non-finite numbers and values outside the agreed JSON type constraints.
- Sequence numbers, causal watermarks and large millisecond values remain decimal strings, never unsafe JavaScript numbers.
- Fractional JSON numbers are rejected; JCS numeric fields use only safe integers.

## Cryptography

- HKDF-SHA-256 output matches published RFC 5869 test vectors and the FRAME-specific space derivation fixture.
- AES-256-GCM output matches shared nonce/key/plaintext/AAD fixtures byte-for-byte.
- A one-bit change to space ID, device ID, sequence range, segment ID, key ID, nonce or ciphertext fails authentication.
- Nonce is exactly 12 bytes; tag is exactly 16 bytes.
- Base64url encoding is unpadded and round-trips exactly.
- Retrying an upload reuses exactly the persisted envelope bytes.

## Segment validation

- One-event segment accepted.
- Maximum event count and plaintext byte limit enforced.
- Empty segment, unsorted events, sequence gap, duplicate sequence, wrong first/last range, non-contiguous outer sequence range, uint64 overflow and incorrect event count rejected.
- Plaintext over 512 KiB and ciphertext over 512 KiB plus the 16-byte GCM tag are rejected before unbounded decoding.
- Path identity and outer-envelope identity must match.
- Same immutable object key with identical bytes is an idempotent success; different bytes is an integrity error.
- Different segments with overlapping sequence ranges for one device trigger fork/collision diagnostics.

## Synchronization behaviour

- Two devices can create events offline, reconnect in either order and converge to the same materialized state.
- Repeating upload/download any number of times does not duplicate history, playlist items or notes.
- An interrupted upload retries the same segment ID and exact bytes.
- A missing segment prevents the cursor from advancing past the gap.
- A partial object listing is never treated as a complete sync.
- Invalid GCM tag, wrong key ID or mismatched space ID does not advance any cursor.
- Applying a segment and updating the local cursor is one atomic local transaction.
- Unknown event types are retained as unsupported and do not corrupt known state.
- A duplicate active device identity with overlapping sequence ranges is detected and blocks that device stream.

## Conflict semantics

- Causally later favorite/progress/preference update wins regardless of arrival order.
- Concurrent register updates resolve identically on every client using the defined device-ID/sequence tie-break.
- Wall-clock changes do not alter conflict resolution.
- Concurrent playlist snapshots preserve a conflict copy.
- Deletion tombstones do not disappear because an older device reconnects.
- Report totals calculated from event history are identical after duplicate delivery is removed.

## Provider contract

- S3-compatible and WebDAV adapters both support list pagination, bounded GET and immutable PUT semantics.
- A provider failure never blocks local playback, reading or browsing.
- Credentials are not included in event payloads, logs or exported Sync Space metadata.
- Browser tests verify actual CORS/preflight behaviour for list, GET and PUT methods; a provider failing CORS is reported as unsupported by that web adapter.

## Cross-language acceptance gate

Before using one Sync Space in production:
1. Dart creates a disposable space and uploads a fixture segment.
2. JavaScript downloads, authenticates and applies it.
3. JavaScript creates a second segment.
4. Dart downloads, authenticates and applies it.
5. Both clients compare canonical materialized-state exports and must produce byte-identical normalized results.
6. Repeat with devices offline and editing the same favorite, progress item, playlist and note concurrently.
