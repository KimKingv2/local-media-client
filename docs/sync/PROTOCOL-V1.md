# FRAME Sync Protocol V1

**Status:** Draft 0.1  
**Date:** 2026-12-11  
**Scope:** User-owned synchronization of personal media state between Flutter/Dart clients and JavaScript Web clients.

This document is the normative starting point for V1. Implementations must not silently invent different wire formats or merge rules. Items marked as deferred are deliberately out of V1.

## 1. Goals and non-goals

### 1.1 Goals

1. Local-first operation. A client remains fully usable when no Sync Space is configured or when the storage provider is offline.
2. No FRAME identity service. Users do not register a FRAME account or create a FRAME password.
3. User-owned storage. The user chooses the remote destination and supplies its connection details.
4. Cross-language interoperability. Flutter/Dart and JavaScript use identical identifiers, canonical JSON, encryption, event semantics and conflict rules.
5. Safe multi-device writes. Devices never edit one shared database or overwrite one shared mutable state document.
6. Recoverable synchronization. Repeated uploads, interrupted downloads and retries are idempotent. A client does not advance a cursor past a missing or invalid segment.
7. Media separation. The sync layer never proxies or stores the original music, video, EPUB, PDF or CBZ files.

### 1.2 Non-goals for V1

- A FRAME account, password, identity provider or hosted sync server.
- Synchronizing media bytes or automatically synchronizing media-source passwords.
- SMB access from a browser. SMB may be added to native clients later; Web would require an HTTP(S) gateway.
- Automatic key rotation or guaranteed per-device revocation from a shared WebDAV/S3 credential.
- Remote deletion, log compaction or automatic garbage collection.
- Artwork binary synchronization. V1 may sync stable artwork references/metadata; independent encrypted artwork objects are a later extension.
- Merging every FRAME domain database into one schema.

## 2. Core concepts

### 2.1 Local-only mode

Every installation has its own local database. If the user does not configure a Sync Space, there is no network synchronization and personal state stays local.

### 2.2 Sync Space

A Sync Space is a namespace in a storage destination chosen by the user. It is identified by a random UUID and protected by a random 256-bit secret key generated on a trusted client.

A Sync Space is not an account. It has no FRAME username, email or password. The storage provider may still require its own credentials, such as an S3 access key or WebDAV username/password.

The same Sync Space can be imported into multiple trusted devices. Sharing its secret key grants access to the data encrypted in that space; treat the key as a secret.

### 2.3 Media Source versus Sync Storage

These are separate settings with separate credentials and responsibilities:

- **Media Source:** where original files live, such as Alist, OpenList or WebDAV.
- **Sync Storage:** where personal state and encrypted event segments live, such as S3-compatible storage or WebDAV.

They may point to the same provider, but they do not need to. Sync must not rewrite an existing media source merely because the user enabled synchronization.

Media-source credentials are local-only in V1. A synced media reference may include a logical source key and a relative resource key, but never a password, access token, signed URL or credential-bearing URL.

### 2.4 Device

Every installation generates a random UUIDv4 `device_id`. It is created locally and must not be copied when setting up another physical device. Importing a Sync Space creates a new device identity.

A device ID is stable for that installation. A reinstall that loses its local database/outbox should create a new ID rather than reuse an ID whose sequence history may be incomplete.

Only one active writer may use a given device ID. Cloning an installation or restoring the same device database to two concurrently active installations is unsupported and must be detected as a fork, not merged silently.

## 3. Storage layout

The user selects a bucket or WebDAV collection and optionally a base prefix. The app creates a dedicated namespace using the Sync Space UUID, so two spaces can safely coexist in one bucket or collection. Within the selected base prefix V1 uses:

```text
frame-sync/
  <space-id>/
    space.json
    v1/
      segments/
        <device-id>/
          <first-seq-20-digits>-<last-seq-20-digits>-<segment-id>.json
```

Example:

```text
frame-sync/11111111-2222-4333-8444-555555555555/v1/segments/2d8b.../00000000000000000001-00000000000000000020-8c91....json
```

Rules:

- `space.json` is a small, non-secret, immutable manifest.
- Each segment is immutable after creation.
- A device writes only under its own device-ID directory.
- No shared mutable `state.json`, shared SQLite file, global head pointer or lock file is used.
- The object key includes a unique random segment ID. Retries must reuse the exact same key and encrypted bytes.
- V1 never deletes event segments. No client may compact or garbage-collect the journal.

The path reveals the space's device IDs and sequence ranges, but not media titles, paths, timestamps, event types or personal payloads. Those values are encrypted.

## 4. Space manifest

The manifest is UTF-8 JSON:

```json
{
  "protocol": "frame-sync",
  "protocol_version": 1,
  "space_id": "UUIDv4",
  "created_at": "2026-12-11T00:00:00.000Z",
  "crypto_suite": "HKDF-SHA-256+A256GCM",
  "key_id": "16-byte-SHA256-prefix-as-lowercase-hex"
}
```

The manifest contains no root key, provider credentials, device name or personal data.

Creation must be conditional where the provider supports create-if-absent. If two clients initialize the same destination concurrently, the second client must read the existing manifest and verify that its `space_id`, protocol and `key_id` match. A mismatch is a hard error; clients must not overwrite an existing manifest.

Unknown major protocol versions must be rejected. A future optional manifest field may be ignored only when this specification says it is non-critical.

## 5. Cryptography and key handling

### 5.1 Root key

Space creation generates 32 cryptographically random bytes using the platform CSPRNG. V1 does not derive the root key from a human password. Password-based recovery and KDF selection are deferred because Dart and browser runtimes must produce identical parameters and must not silently downgrade work factors.

The root key is exported/imported only through an explicit trusted-device handoff. A QR code may be used later, but it must be shown only after a warning that anyone who scans it obtains Sync Space access. Storage-provider credentials must never be placed in that QR payload.

### 5.2 Key derivation

Derive one 256-bit segment-encryption key using HKDF-SHA-256:

- IKM: the 32-byte root key.
- Salt: UTF-8 bytes of the canonical lowercase `space_id` UUID.
- Info: UTF-8 bytes of `FRAME-Sync-V1/segment-encryption`.
- Output length: 32 bytes.

`key_id` is the first 16 bytes of SHA-256(rootKey), encoded as 32 lowercase hexadecimal characters. It is an identifier, not a secret.

V1 uses exactly one active key ID per space. Key rotation is not supported in V1. If the key is lost, the encrypted remote journal cannot be recovered. If a key must be replaced, create a new Sync Space and explicitly re-seed it from a trusted device; do not overwrite the old key ID.

### 5.3 Canonical JSON numeric constraints

The plaintext and AAD are serialized using RFC 8785 JCS. To guarantee the same number representation in Dart and JavaScript:

- JSON numeric values must be finite integers in the inclusive range -(2^53 - 1) through +(2^53 - 1).
- Floating-point values are forbidden in V1 event payloads. Represent fractional settings as scaled integers (for example, volume percent) or canonical decimal strings with an event-specific rule.
- Unsigned 64-bit sequence numbers, causal watermarks and millisecond values that may exceed the safe integer range are decimal strings, not JSON numbers.
- Object keys are ordered by the JCS UTF-16 code-unit ordering; strings are emitted according to RFC 8785, without ad-hoc normalization. Path-based resource keys separately require Unicode NFC as described in §7.3.

### 5.4 Segment encryption

Each segment is encrypted using AES-256-GCM:

- Nonce: 12 bytes generated by the CSPRNG.
- Authentication tag: 16 bytes, appended to ciphertext as produced by the platform crypto API.
- Nonce reuse with the same derived key is forbidden.
- The exact encrypted segment bytes and nonce must be persisted in the local outbox before upload. A failed upload retry reuses those bytes; it must not encrypt the same segment again with a new nonce or mutate its contents.
- `nonce` and `ciphertext` use unpadded base64url encoding.

The authenticated additional data (AAD) is the RFC 8785 JSON Canonicalization Scheme (JCS) UTF-8 encoding of this object, with exactly these fields:

```json
{
  "protocol": "frame-sync",
  "protocol_version": 1,
  "space_id": "UUIDv4",
  "device_id": "UUIDv4",
  "segment_id": "UUIDv4",
  "first_seq": "1",
  "last_seq": "20",
  "event_count": 20,
  "key_id": "32-lowercase-hex-characters",
  "algorithm": "A256GCM"
}
```

All listed fields must match the outer envelope. Changing any one of them causes authentication to fail.

### 5.5 Local storage and credentials

- Android credentials belong in Android Keystore-backed secure storage.
- macOS credentials belong in Keychain.
- Web clients must not ship long-lived S3 secrets in JavaScript or persist broad long-lived secrets in localStorage. Prefer short-lived, prefix-scoped provider credentials; otherwise require explicit session unlock and explain the browser exposure risk.
- WebDAV browser use requires server CORS support for the actual methods and headers used by the adapter. A browser adapter must not claim compatibility when CORS/preflight blocks it.
- Encryption protects event content from the storage provider. It does not prevent a holder of the storage credential from deleting, withholding, replaying or replacing remote objects. GCM rejects modified ciphertext, but V1 has no remote anti-rollback authority.

## 6. Segment envelope

Every segment is one JSON object, with the schema in [schemas/segment-envelope.schema.json](./schemas/segment-envelope.schema.json). The decrypted plaintext must match [schemas/decrypted-segment.schema.json](./schemas/decrypted-segment.schema.json):

```json
{
  "protocol": "frame-sync",
  "protocol_version": 1,
  "space_id": "UUIDv4",
  "device_id": "UUIDv4",
  "segment_id": "UUIDv4",
  "first_seq": "1",
  "last_seq": "20",
  "event_count": 20,
  "key_id": "32-lowercase-hex-characters",
  "algorithm": "A256GCM",
  "nonce": "unpadded-base64url-12-bytes",
  "ciphertext": "unpadded-base64url-ciphertext-and-tag"
}
```

The decrypted plaintext is a JCS-encoded UTF-8 JSON object:

```json
{
  "format": "frame-sync-segment",
  "segment_version": 1,
  "events": [
    {
      "event_id": "UUIDv4",
      "event_version": 1,
      "seq": "1",
      "occurred_at": "2026-12-11T01:00:00.000Z",
      "causal": {},
      "type": "favorite.set",
      "entity_ref": {
        "module": "cinema",
        "kind": "movie",
        "source_key": "UUIDv4",
        "resource_key": "path:Movies/Example.mkv"
      },
      "payload": {
        "value": true
      }
    }
  ]
}
```

This is an illustrative one-event plaintext. Real segments contain contiguous events for one device.

### 6.1 Segment limits

- A segment contains between 1 and 100 events.
- Target plaintext size is at most 256 KiB.
- Hard plaintext limit is 512 KiB; an individual event may not exceed 64 KiB.
- If the next event would exceed the hard limit, flush the current segment first.
- The decrypted event count must equal `event_count`.
- Events must be ordered by ascending `seq`, with no gaps. The first and last event sequence must equal the outer range.
- A client must reject a segment whose encoded size exceeds the configured hard limit before allocating an unbounded buffer.

### 6.2 Sequence format

`seq`, `first_seq` and `last_seq` are unsigned 64-bit positive integers encoded as decimal strings without leading zeroes (except the value `0`, used only in causal vectors). In object paths they are left-padded to exactly 20 digits so lexical ordering matches numeric ordering.

JavaScript implementations must use `BigInt` or validated decimal-string comparisons; IEEE-754 `Number` is not safe for all uint64 values.

## 7. Event model

An event is an immutable user action. Required fields:

| Field | Meaning |
|---|---|
| `event_id` | Random UUIDv4, unique across the Sync Space |
| `event_version` | Positive integer identifying the payload schema for this event type |
| `seq` | Monotonic per-device sequence number |
| `occurred_at` | UTC RFC3339 timestamp for display/analytics only; never used as conflict authority |
| `causal` | Vector of highest contiguous sequence numbers from other devices that this device had applied before creating the event |
| `type` | Namespaced event type |
| `entity_ref` | Stable logical reference to the entity, when applicable |
| `payload` | Event-type-specific data |

All event fields are encrypted inside the segment.

### 7.1 Causal vector

The `causal` object maps known remote `device_id` values to the highest contiguous sequence already applied from that device. Omit entries whose value is zero. The creating device is omitted because same-device order is established by `seq`.

Example: `{"device-A":"12","device-B":"4"}` means the event was created after the client had applied events 1–12 from device A and 1–4 from device B.

A client must update its local sync cursor and the applied event state in the same local database transaction. It must never publish a causal watermark beyond events successfully applied or safely retained as unsupported.

### 7.2 Event identity and ordering

An event is identified by `(device_id, seq)`; its `event_id` is an additional globally unique deduplication key.

- Re-seeing the exact same event is an idempotent no-op.
- The same `event_id` with different plaintext is corruption.
- Two different events from the same `device_id` with the same `seq` indicate a cloned/forked device identity. Stop applying that device's later segments and surface a blocking diagnostic. Do not pick one arbitrarily.
- A segment range overlapping another different segment from the same device is a fork/collision and must not be silently resolved.
- A gap in a device sequence means an earlier segment is missing or has not propagated. Do not advance that device's cursor beyond the gap.

### 7.3 Stable media references

A synced media reference must not contain a signed URL, credential, local absolute path or device-specific cache path.

V1 uses:

```json
{
  "module": "audio | cinema | books",
  "kind": "track | movie | episode | book | chapter",
  "source_key": "UUIDv5 of the canonical media-root URI",
  "resource_key": "provider ID or normalized path-relative key"
}
```

For HTTP(S) media roots, V1 derives `source_key` as UUIDv5 using the RFC URL namespace and a canonical source URI. The canonical URI lowercases scheme and host, removes user-info, query, fragment and default ports, normalizes dot segments, preserves path case, and ensures exactly one trailing slash. Credentials and query parameters never enter the identifier. For example, `https://user:secret@EXAMPLE.TEST:443/dav?token=private` and `https://example.test/dav/` produce the same source key.

Each device maps the deterministic source key to its own local source configuration. V1 does not synchronize source credentials or assume that two differently named local connections are the same source. For sources whose identity is not representable by an HTTP(S) root URI, an explicit shared source mapping is required before cross-device events are applied.

For path-based resource keys, use a path relative to the configured media root, forward slashes, Unicode NFC and no leading slash. Prefer a stable provider item ID where it is available and consistent across clients.

## 8. V1 event types and merge semantics

Every event type must have a stable schema version. Unknown future event types must be retained as unsupported events; they must not be discarded or cause a cursor to skip invalid ciphertext.

### 8.1 Favorites and boolean state

`favorite.set`

Payload:

```json
{"value": true}
```

Favorites are a last-writer-wins register using causal order, not wall-clock time:

1. If event A causally observes event B, A wins.
2. If B causally observes A, B wins.
3. If concurrent, choose the event with lexicographically greater `device_id`; if equal, greater numeric `seq`.

This deterministic tie-break guarantees convergence even when devices edit offline. It is not a claim that the chosen concurrent action happened later in real time.

### 8.2 Playback and reading progress

- `playback.progress.set`
- `reading.progress.set`

Progress is a causal last-writer-wins register per stable media reference. Use explicit integer millisecond fields encoded as decimal strings where a value could exceed JavaScript's safe integer range. A user can rewind; do not merge by taking the maximum position.

A progress payload should include the position, duration when known, completion state and any domain-specific locator (for example EPUB CFI or manga page index). Unknown optional fields must be preserved when round-tripping.

### 8.3 Playback history and reports

`playback.session.recorded` is append-only. Every playback session has a unique `event_id`; duplicate delivery is ignored by ID, not by timestamp or track name.

Monthly/yearly reports are derived from deduplicated playback and reading events. Clients must not synchronize pre-aggregated report totals as authoritative facts.

### 8.4 Playlists

`playlist.snapshot` stores a versioned ordered playlist document with a stable playlist ID and a base revision/causal context.

- If an update causally follows the current revision, apply it.
- If two different updates are concurrent, preserve both branches as a conflict copy instead of silently replacing one with the other.
- A user resolution creates a new snapshot event that causally observes both branches.

V1 deliberately does not attempt distributed concurrent list reordering with a complex CRDT.

### 8.5 Bookmarks, annotations and notes

- `bookmark.upsert`
- `bookmark.delete`
- `annotation.upsert`
- `annotation.delete`

Every item has a stable UUID independent of its list position. Updates use causal ordering. Deletes create tombstones; V1 never physically removes the corresponding journal events. Concurrent delete/update must be surfaced as a conflict or resolved by the documented domain rule, never silently lost.

### 8.6 Preferences

`preference.set` updates one preference key at a time using the same causal register rule. Do not replace the entire preference object when only one key changes.

Device-local settings such as output device, volume, window size, subtitle font rendering cache, local file paths and provider credentials are not Sync events.

## 9. Upload algorithm

A local user action must be committed locally before any network operation.

1. In one local database transaction:
   - apply the user action to local domain state;
   - allocate the next per-device sequence;
   - create the event with the current causal vector;
   - append the event to the durable outbox.
2. When Sync runs, take the next contiguous group of pending events for this device (up to the segment limits).
3. Create a random segment ID and nonce, canonicalize and encrypt the segment, then persist the complete immutable envelope bytes and object key in the local outbox **before** uploading.
4. Upload only to the current device's segment prefix. Do not update a shared mutable head/index/manifest.
5. If the request fails or the response is lost, retry the same key and exact same bytes. If the key already exists, read/compare its bytes or SHA-256; identical bytes mean the prior upload succeeded, different bytes mean a hard integrity error.
6. Mark the outbox segment acknowledged only after the provider confirms the object exists and matches the persisted bytes.

A later segment from a device must not be acknowledged/uploaded past an unacknowledged earlier segment. This keeps each device journal contiguous.

## 10. Download and apply algorithm

1. List all segment objects for the Sync Space using provider pagination. A partial listing is not a complete sync.
2. Validate path, JSON size, outer schema, `space_id`, key ID, segment ID and device ID before decrypting.
3. Recreate AAD exactly and authenticate/decrypt AES-GCM. Authentication failure is a hard integrity error; do not advance any cursor.
4. Validate decrypted segment format, count, sequence range, ordering, event IDs, causal vectors and event schemas.
5. Detect overlapping ranges and duplicate sequence numbers for the same device before applying the affected range.
6. For each device, process only contiguous segments beginning at local cursor + 1. Leave later segments pending while an earlier range is missing.
7. In one local database transaction:
   - store each event ID and supported/unsupported status;
   - apply known events idempotently;
   - retain unknown event payloads as unsupported so a newer client can process them later;
   - advance that device's contiguous cursor.
8. Update the client's causal vector only after the transaction commits.
9. New local events capture the newly committed vector.

If the storage provider returns stale or incomplete listings, the client must report that sync is incomplete and retry later. It must not infer that missing objects were deleted.

## 11. Conflict comparison

For events A and B:

- A is causally after B if either they share a device and `A.seq > B.seq`, or `A.causal[B.device_id] >= B.seq`.
- B is causally after A by the symmetric rule.
- If neither is causally after the other, they are concurrent.

For causal registers, a causally later event wins. For concurrent register events, use the stable tie-break defined in §8.1. Wall-clock timestamps are informational only and must never decide conflict outcomes.

Implementations must use the same comparison function and must test it with both device arrival orders.

## 12. Provider adapter contract

The sync engine requires only these logical operations:

- `list(prefix, continuation)`: return one page of object keys and a continuation token.
- `get(key)`: read a complete bounded object.
- `putImmutable(key, bytes)`: create a new object; never update an existing different object.
- `head(key)`: optional existence/size/hash check.

The engine does not require remote rename, lock, transaction, delete, atomic batch or mutable compare-and-swap operations.

For S3-compatible providers, use a unique object key and conditional create where reliably supported; verify provider behavior rather than assuming every S3-compatible product implements every AWS extension.

For WebDAV, use HTTPS and PUT/GET/PROPFIND with complete pagination if available. Conditional PUT/LOCK support varies. The random segment ID and immutable-key comparison are the baseline; if the server cannot guarantee that an existing key will not be overwritten, the adapter must GET and compare before treating the object as acknowledged. CORS must permit browser use of the necessary methods and headers.

SMB is outside the browser provider contract. Native SMB support may be added as another adapter without changing the wire protocol.

## 13. Device retirement and revocation limits

V1 can record a `device.retired` event and compliant clients can stop accepting new events from a retired device after observing that event.

This is **logical retirement only**, not a cryptographic or storage-layer access revocation. If all devices share one WebDAV password or one broad S3 credential, a retired device that still holds those credentials and the Sync Space root key can continue accessing the storage and can construct valid encrypted events.

Strong revocation requires provider-side per-device scoped credentials/ACLs and/or rotating the Sync Space key and re-seeding trusted devices. V1 does not implement automatic key rotation. The UI must not claim a device has been securely revoked unless the provider credential or key has actually been invalidated.

## 14. Snapshots, retention and recovery

V1 is append-only:

- No event-segment deletion.
- No automatic retention cleanup.
- No compaction based on a device being recently online.
- No requirement for a global mutable sync pointer.

A future snapshot may contain the materialized state plus a per-device contiguous watermark vector. It must be immutable and encrypted, and clients must verify the watermark before using it. Event deletion/compaction requires a separate protocol revision and a safe acknowledgement policy for long-offline devices.

A lost device may be replaced by a new device ID and a fresh local database, then replay the remote journal. If local pending events existed only on the lost device and had not been uploaded, those events cannot be recovered. This is why the outbox is durable and uploads must be retried.

A lost Sync Space root key makes the encrypted remote state unreadable. The app must explain this before space creation and provide a deliberate key export/backup mechanism before enabling additional devices.

## 15. Privacy and data ownership

Sync events can reveal personal habits after decryption. The remote storage provider sees object sizes, device IDs, sequence ranges, access times and the fact that the user has a Sync Space, but it must not see media titles, paths, notes, preferences or event types.

V1 must not upload:
- media bytes;
- provider passwords, access tokens, cookies, signed URLs or authorization headers;
- absolute local filesystem paths;
- device-local cache paths;
- secrets in logs or error reports.

Encrypted payloads should use a conservative size limit. Event logs and sync diagnostics must never print plaintext payloads or keys.

## 16. Versioning and compatibility

- Outer envelope `protocol_version` is the wire protocol major version.
- Decrypted segment `segment_version` identifies the segment plaintext layout.
- Each event includes an explicit positive integer `event_version`. V1 event definitions start at version 1. A changed incompatible payload requires a new event version or event type, with a documented migration/projector.
- Unknown optional fields must be preserved or safely ignored as specified by the owning event schema.
- Unknown event types or event schema versions are retained as unsupported; they are not silently discarded.
- Unknown major protocol versions are rejected without cursor advancement.
- No event schema or field name may be changed incompatibly without a new protocol/versioned event definition.

## 17. V1 implementation order

1. Freeze this wire contract and JSON schemas.
2. Add shared conformance fixtures for canonical JSON, HKDF, AES-GCM, AAD, segment bounds and causal comparison.
3. Implement Dart crypto/serialization/provider interfaces and local outbox/cursor transaction boundaries in Local Media Client.
4. Test two native devices against the same disposable Sync Space, including offline edits, duplicate upload, interrupted upload, event gaps and cloned-device fork detection.
5. Implement JavaScript adapters in one existing FRAME Web product using IndexedDB and the same fixtures.
6. Only after Dart/JS interoperability passes, connect all Audio/Cinema/Reader domains.
7. Add optional artwork objects and native SMB adapter in later revisions.

## 18. Explicit implementation status

This document defines the protocol draft only. At this point:
- no FRAME Sync engine or storage adapter has been added to the Flutter app;
- no JavaScript web app has been modified;
- no S3 bucket, WebDAV sync folder, new key or device pairing has been created;
- no existing D1/R2/Production data has been deleted or modified.

V1 is ready to be translated into conformance fixtures and implementation interfaces, but its event schemas and test vectors must be frozen before a production client writes to a real Sync Space.
