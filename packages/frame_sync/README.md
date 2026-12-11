# frame_sync

An isolated Dart package for the FRAME Sync V1 wire protocol, cryptographic
reference and transactional local persistence layer.

## Current scope

- Restricted RFC 8785-compatible canonical JSON profile.
- Canonical, unpadded base64url encoding.
- Per-space HKDF-SHA-256 key derivation and key identifier.
- AES-256-GCM segment encryption/decryption with authenticated metadata.
- UUIDv4 device/segment IDs, deterministic UUIDv5 media-source keys, uint64 sequence range, event-count, nonce, tag and payload-size checks.
- Shared fixture tests against the JavaScript reference.
- SQLite schema for the local append-only event journal, durable encrypted
  outbox, immutable inbox segment receipts and per-space remote cursors.
- Transaction-required APIs to append local events with domain mutations,
  persist ciphertext before upload, retry exact bytes, apply remote events and
  advance cursors atomically. A file-backed SQLite test also verifies that device identity/sequence, journal rows, pending ciphertext bytes and remote cursors survive closing and reopening the database.
- SQLite tests run with sqflite_common_ffi, using the same Database /
  Transaction API expected by the Flutter app's sqflite integration.

This package is deliberately independent of the reconstructed Flutter app
source and the Books source-patch sequence. It does not yet implement storage
providers, product UI, device pairing/key transfer, domain-specific event
materializers or two-device acceptance.

## Transaction contract

Every mutation API accepts a Transaction, never a bare Database.
Callers must perform a user-visible domain write and append its sync event
inside the same SQLite transaction. Remote domain application, inbox receipt,
event journal insertion and cursor update must likewise share one transaction.

The package creates and persists a stable per-installation device ID on first use. It is not a secret. Restoring a database image onto a second physical device requires a new device-pairing/identity operation before that copy can sync. The Sync Space root key and
storage credentials are never persisted in these SQLite tables.

## Test

Run from this directory:

    dart pub get
    dart format .
    dart analyze --fatal-infos
    dart test

The fixed key and nonce in the shared fixture are public test values and must
never be used outside tests.
