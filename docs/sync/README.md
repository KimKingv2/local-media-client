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
- [Dart crypto package](../../packages/frame_sync): independent Dart JCS/HKDF/AES-GCM implementation and shared-fixture tests.

## Status

**Draft protocol; product integration not implemented.** The branch now contains standalone JavaScript and Dart cryptographic references that target the same fixture. CI runs both suites independently. SQLite persistence, transactional outbox/cursors, provider adapters, product integration and two-device acceptance are not implemented yet.

The next product-engineering phase is the local durable event store and transactional outbox/cursor layer. It will remain separate from media-source credentials and existing media playback.
