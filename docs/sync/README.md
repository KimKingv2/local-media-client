# FRAME Sync

FRAME Sync is the user-owned, local-first synchronization layer shared by the Flutter client and the existing JavaScript FRAME web apps.

It is **not** a FRAME account service and does not host media files.

## Product rules

- No FRAME registration or FRAME password.
- With no Sync Space configured, personal data stays on that installation.
- A user may connect a storage space they control, initially S3-compatible storage or WebDAV.
- The storage destination is independent from the media source. A client can read media from Alist/OpenList/WebDAV and synchronize personal state to a separate S3 bucket.
- Flutter/Dart and JavaScript implement separate platform adapters but must conform to the same wire protocol.
- Original music, video and book files remain in their media sources. Sync stores personal state and event history, not media bytes.

## Documents

- [Protocol V1](./PROTOCOL-V1.md): normative wire format, encryption, immutable journal, conflict semantics and provider contract.
- [Conformance tests](./CONFORMANCE-TESTS.md): implementation and interoperability acceptance checklist.
- [Schemas](./schemas/): machine-readable JSON Schemas for the space manifest, encrypted segment envelope and decrypted segment payload.
- [Fixture](./fixtures/crypto-segment-v1.json): deterministic cross-language HKDF/AES-256-GCM test vector. The key and nonce are public test values only.
- [JavaScript crypto reference](../../tool/sync/frame_sync_crypto.mjs) and [Node conformance tests](../../tool/sync/frame_sync_crypto.test.mjs).
- [Dart package](../../packages/frame_sync): independent JCS/HKDF/AES-GCM reference plus SQLite event journal, encrypted outbox, inbox receipts and per-space cursors.

## Status

**Draft protocol and package-level local store; product integration not implemented.** The branch contains the JavaScript crypto reference and the independent Dart package. The Dart package implements the local append-only event journal, per-installation device sequence, durable encrypted outbox, inbox segment receipts and per-space remote cursors. Mutating APIs require the caller's SQLite transaction so domain writes, journal writes and remote cursor advancement can be committed atomically. Its tests exercise transaction rollback, exact-byte upload retries, duplicate delivery, missing-segment blocking, fork detection and file-backed database close/reopen persistence.

The conformance workflow currently passes 8 JavaScript tests and 19 Dart tests (9 crypto and 10 SQLite local-store tests) with Dart 3.14.3 and `dart analyze --fatal-infos`.

**Not yet integrated or production-ready:** the existing Flutter app's LocalDatabase remains at schemaVersion 6; this package has not been added as its migration 7 or wired to the app's repositories. No S3-compatible or WebDAV Sync Storage provider, device pairing/root-key transfer, event materializer/conflict runtime, product JavaScript adapter, real Sync Space or two-device end-to-end acceptance has been implemented. No root key or storage credential is stored in the local SQLite tables.

Media Source and Sync Storage remain separate; local playback, reading and browsing must continue to work without a Sync Space or provider connection.
