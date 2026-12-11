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
- [JavaScript crypto reference](../../tool/sync/frame_sync_crypto.mjs) and [Node conformance tests](../../tool/sync/frame_sync_crypto.test.mjs): executable JCS/HKDF/AES-GCM reference implementation, not yet wired into the product UI or local database.

## Status

**Draft protocol; product integration not implemented.** The current branch contains the normative protocol draft plus a tested, standalone JavaScript crypto reference. It does not modify the app's SQLite schema, WebDAV media provider or MediaKit player.

The first product implementation target is a native Flutter/Dart sync engine in Local Media Client. The JavaScript adapters in FRAME Audio, Cinema and Reader will follow after Dart/JavaScript cross-runtime fixtures pass.
