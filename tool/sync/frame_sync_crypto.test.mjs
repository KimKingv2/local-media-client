import test from "node:test";
import assert from "node:assert/strict";
import { webcrypto } from "node:crypto";
import fixture from "../../docs/sync/fixtures/crypto-segment-v1.json" with { type: "json" };
import {
  base64UrlDecode,
  base64UrlEncode,
  canonicalJson,
  decryptSegment,
  deriveSegmentKey,
  encryptSegment
} from "./frame_sync_crypto.mjs";

const rootKey = Uint8Array.from(
  fixture.derivation.ikm_root_key_hex.match(/../g),
  byte => Number.parseInt(byte, 16)
);

test("restricted JCS output matches the shared AAD and plaintext fixtures", () => {
  assert.equal(canonicalJson(fixture.associated_data.fields), fixture.associated_data.jcs_utf8);
  assert.equal(canonicalJson(JSON.parse(fixture.plaintext.jcs_utf8)), fixture.plaintext.jcs_utf8);
  assert.throws(() => canonicalJson(1.5), /safe integer/);
  assert.throws(() => canonicalJson(Number.MAX_SAFE_INTEGER + 1), /safe integer/);
});

test("base64url codec uses unpadded canonical encoding", () => {
  const nonce = Uint8Array.from({ length: 12 }, (_, index) => index);
  assert.equal(base64UrlEncode(nonce), fixture.encryption.nonce_base64url);
  assert.deepEqual(base64UrlDecode(fixture.encryption.nonce_base64url), nonce);
  assert.throws(() => base64UrlDecode("AA=="), /characters/);
});

test("HKDF-SHA-256 and key identifier match the shared fixture", async () => {
  const result = await deriveSegmentKey(rootKey, fixture.associated_data.fields.space_id, webcrypto);
  assert.equal(
    Array.from(result.key, byte => byte.toString(16).padStart(2, "0")).join(""),
    fixture.derivation.derived_key_hex
  );
  assert.equal(result.keyId, fixture.derivation.key_id);
});

test("AES-256-GCM encryption matches the deterministic wire vector", async () => {
  const nonce = base64UrlDecode(fixture.encryption.nonce_base64url);
  const envelope = await encryptSegment({
    rootKey,
    metadata: {
      space_id: fixture.associated_data.fields.space_id,
      device_id: fixture.associated_data.fields.device_id,
      segment_id: fixture.associated_data.fields.segment_id,
      first_seq: fixture.associated_data.fields.first_seq,
      last_seq: fixture.associated_data.fields.last_seq,
      event_count: fixture.associated_data.fields.event_count
    },
    plaintext: fixture.plaintext.jcs_utf8,
    nonce,
    cryptoProvider: webcrypto
  });

  assert.deepEqual(envelope, fixture.expected_envelope);
});

test("segment metadata must describe one contiguous uint64 range", async () => {
  await assert.rejects(
    encryptSegment({
      rootKey,
      metadata: {
        space_id: fixture.associated_data.fields.space_id,
        device_id: fixture.associated_data.fields.device_id,
        segment_id: fixture.associated_data.fields.segment_id,
        first_seq: "1",
        last_seq: "3",
        event_count: 2
      },
      plaintext: fixture.plaintext.jcs_utf8,
      nonce: base64UrlDecode(fixture.encryption.nonce_base64url),
      cryptoProvider: webcrypto
    }),
    /not contiguous/
  );

  await assert.rejects(
    encryptSegment({
      rootKey,
      metadata: {
        space_id: fixture.associated_data.fields.space_id,
        device_id: fixture.associated_data.fields.device_id,
        segment_id: fixture.associated_data.fields.segment_id,
        first_seq: "18446744073709551616",
        last_seq: "18446744073709551616",
        event_count: 1
      },
      plaintext: fixture.plaintext.jcs_utf8,
      nonce: base64UrlDecode(fixture.encryption.nonce_base64url),
      cryptoProvider: webcrypto
    }),
    /exceeds uint64/
  );
});

test("segment plaintext hard limit is enforced before encryption", async () => {
  await assert.rejects(
    encryptSegment({
      rootKey,
      metadata: {
        space_id: fixture.associated_data.fields.space_id,
        device_id: fixture.associated_data.fields.device_id,
        segment_id: fixture.associated_data.fields.segment_id,
        first_seq: "1",
        last_seq: "1",
        event_count: 1
      },
      plaintext: new Uint8Array(512 * 1024 + 1),
      nonce: base64UrlDecode(fixture.encryption.nonce_base64url),
      cryptoProvider: webcrypto
    }),
    /exceeds 512 KiB/
  );
});

test("decryption authenticates the envelope metadata", async () => {
  const envelope = structuredClone(fixture.expected_envelope);
  const plaintext = await decryptSegment({ rootKey, envelope, cryptoProvider: webcrypto });
  assert.equal(plaintext, fixture.plaintext.jcs_utf8);

  const tampered = { ...envelope, device_id: "77777777-7777-4777-8777-bbbbbbbbbbbb" };
  await assert.rejects(
    decryptSegment({ rootKey, envelope: tampered, cryptoProvider: webcrypto })
  );
});

test("different root key is rejected before decrypting", async () => {
  const wrongKey = new Uint8Array(32).fill(0x42);
  await assert.rejects(
    decryptSegment({ rootKey: wrongKey, envelope: fixture.expected_envelope, cryptoProvider: webcrypto }),
    /key ID mismatch/
  );
});
