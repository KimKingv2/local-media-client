# frame_sync

An isolated Dart package for the FRAME Sync V1 wire protocol and cryptographic
reference implementation.

## Current scope

- Restricted RFC 8785-compatible canonical JSON profile.
- Canonical, unpadded base64url encoding.
- Per-space HKDF-SHA-256 key derivation and key identifier.
- AES-256-GCM segment encryption/decryption with authenticated metadata.
- UUIDv4, uint64 sequence range, event-count, nonce, tag and payload-size checks.
- Shared fixture tests against the JavaScript reference.

This package is deliberately independent of the reconstructed Flutter app source
and the Books source-patch sequence. It does not yet implement SQLite persistence,
transactional outbox/cursors, storage providers, event materialization or UI.

## Test

Run from this directory:

    dart pub get
    dart format --output=none --set-exit-if-changed .
    dart analyze
    dart test

The fixed key and nonce in the shared fixture are public test values and must
never be used outside tests.
