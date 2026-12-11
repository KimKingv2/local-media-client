# FRAME Sync + Books app integration

This integration is intentionally a separate Draft PR based on the Books WebDAV branch. It does not modify the existing Books PR branch or the standalone FRAME Sync protocol PR.

## What changes in the app

- SQLite schema advances from version 6 to version 7 using an additive migration.
- The existing media catalogue and reading-state tables are preserved.
- A per-installation device identity and the FRAME Sync local tables are created: append-only events, encrypted outbox, inbox receipts, and remote cursors.
- Books reading progress is saved to the existing materialized read-state table and appended as a `reading.progress.set` event inside the same SQLite transaction.
- The event identifies a book by a stable source UUIDv5 derived from the normalized HTTP(S) media-root URI, plus a path-relative resource key. Credentials, URL query strings, fragments, and user-info are not part of the identity.
- Progress is stored as integer parts-per-million; the event journal and materialized read state either both commit or both roll back.
- Existing schema-v6 databases migrate in place. Existing version-6 backup files remain accepted and are upgraded when opened.
- The integration source applies a narrow follow-up compatibility patch for `pdfrx` 3.7.0, replacing the older boolean dark-mode argument with `const PdfDarkModeSettings()` without changing the intended dark rendering.
- A preview-script patch parses machine-readable Flutter analyzer output: warnings/errors remain build-blocking, while pre-existing info-only lint diagnostics are reported but do not block platform tests and builds.
- A project-level Flutter configuration disables Swift Package Manager for this integration preview so the existing `flutter_inappwebview_macos 1.2.0-beta.3` plugin uses the CocoaPods path. This avoids the Xcode 26.6 availability failure in that plugin's SPM manifest without forking or patching third-party Swift code.

## What does not change

- Books, Cinema, Audio, the MediaKit player, and existing WebDAV media-source authentication remain intact.
- Media Source credentials are not reused as Sync Storage credentials.
- No FRAME account, mandatory sign-in, device pairing, network upload/download, or automatic conflict materialization is added here.
- No media files, Production data, Cloudflare services, D1/R2 buckets, or remote storage objects are changed or deleted.
- Existing Books PR #2 and FRAME Sync core PR #3 remain separate and unmerged.

## Build and validation

The CI workflow reconstructs the exact Books-enabled Flutter source, applies checksum-verified patches 0037, 0038, 0039 and 0040, copies the tested `packages/frame_sync` Dart package and shared crypto fixture, runs package tests independently, then analyzes/tests the app and builds Android and macOS previews.

The application integration is considered validated only after both platform jobs pass. A successful package-level conformance workflow alone does not prove the full Flutter app integration or real two-device synchronization.

## Scope boundary

This PR wires local event capture into Books reading progress. Remote Sync Space providers (S3-compatible storage and WebDAV), root-key/device transfer, remote segment transport, conflict materializers, and cross-device end-to-end tests remain later milestones.
