const textEncoder = new TextEncoder();
const BASE64URL = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";

function requireCondition(condition, message) {
  if (!condition) throw new TypeError(message);
}

function assertWellFormedUnicode(value, label) {
  for (let i = 0; i < value.length; i += 1) {
    const code = value.charCodeAt(i);
    if (code >= 0xd800 && code <= 0xdbff) {
      const next = value.charCodeAt(i + 1);
      requireCondition(next >= 0xdc00 && next <= 0xdfff, label + " contains an unpaired high surrogate");
      i += 1;
    } else {
      requireCondition(!(code >= 0xdc00 && code <= 0xdfff), label + " contains an unpaired low surrogate");
    }
  }
}

/**
 * RFC 8785-compatible canonical JSON for FRAME Sync V1's restricted JSON
 * profile: null, booleans, strings, arrays, plain objects and safe integers.
 * Floating-point numbers and values outside the IEEE-754 safe integer range
 * are deliberately rejected; encode those as decimal strings instead.
 */
export function canonicalJson(value, ancestors = new Set()) {
  if (value === null) return "null";
  if (typeof value === "boolean") return value ? "true" : "false";

  if (typeof value === "string") {
    assertWellFormedUnicode(value, "String");
    return JSON.stringify(value);
  }

  if (typeof value === "number") {
    requireCondition(Number.isSafeInteger(value), "FRAME Sync V1 only permits safe integer JSON numbers");
    return Object.is(value, -0) ? "0" : String(value);
  }

  requireCondition(typeof value === "object", "Unsupported JSON value type");
  requireCondition(!ancestors.has(value), "Circular JSON structure");
  ancestors.add(value);

  try {
    if (Array.isArray(value)) {
      const items = [];
      for (let i = 0; i < value.length; i += 1) {
        requireCondition(Object.prototype.hasOwnProperty.call(value, i), "Sparse arrays are not permitted");
        items.push(canonicalJson(value[i], ancestors));
      }
      return "[" + items.join(",") + "]";
    }

    const prototype = Object.getPrototypeOf(value);
    requireCondition(prototype === Object.prototype || prototype === null, "Only plain JSON objects are permitted");

    const keys = Object.keys(value).sort();
    const members = [];
    for (const key of keys) {
      assertWellFormedUnicode(key, "Object key");
      const descriptor = Object.getOwnPropertyDescriptor(value, key);
      requireCondition(descriptor && Object.prototype.hasOwnProperty.call(descriptor, "value"), "JSON accessors are not permitted");
      members.push(JSON.stringify(key) + ":" + canonicalJson(descriptor.value, ancestors));
    }
    return "{" + members.join(",") + "}";
  } finally {
    ancestors.delete(value);
  }
}

export function base64UrlEncode(bytes) {
  requireCondition(bytes instanceof Uint8Array, "Expected Uint8Array");
  let output = "";
  for (let i = 0; i < bytes.length; i += 3) {
    const a = bytes[i];
    const hasB = i + 1 < bytes.length;
    const hasC = i + 2 < bytes.length;
    const b = hasB ? bytes[i + 1] : 0;
    const c = hasC ? bytes[i + 2] : 0;

    output += BASE64URL[a >> 2];
    output += BASE64URL[((a & 0x03) << 4) | (b >> 4)];
    if (hasB) output += BASE64URL[((b & 0x0f) << 2) | (c >> 6)];
    if (hasC) output += BASE64URL[c & 0x3f];
  }
  return output;
}

export function base64UrlDecode(value) {
  requireCondition(typeof value === "string", "Expected base64url string");
  requireCondition(/^[A-Za-z0-9_-]*$/.test(value), "Invalid unpadded base64url characters");
  requireCondition(value.length % 4 !== 1, "Invalid base64url length");

  const output = [];
  let accumulator = 0;
  let bits = 0;

  for (const character of value) {
    const digit = BASE64URL.indexOf(character);
    requireCondition(digit >= 0, "Invalid base64url character");
    accumulator = (accumulator << 6) | digit;
    bits += 6;
    if (bits >= 8) {
      bits -= 8;
      output.push((accumulator >> bits) & 0xff);
    }
  }

  if (bits > 0) {
    const remainderMask = (1 << bits) - 1;
    requireCondition((accumulator & remainderMask) === 0, "Non-canonical base64url trailing bits");
  }
  return new Uint8Array(output);
}

const MAX_UINT64 = (1n << 64n) - 1n;
const MAX_SEGMENT_PLAINTEXT_BYTES = 512 * 1024;

function parseSequence(value, label) {
  requireCondition(typeof value === "string" && /^[1-9][0-9]{0,19}$/.test(value), "Invalid " + label);
  const parsed = BigInt(value);
  requireCondition(parsed <= MAX_UINT64, label + " exceeds uint64");
  return parsed;
}

function getCrypto(cryptoProvider) {
  const provider = cryptoProvider || globalThis.crypto;
  requireCondition(provider && provider.subtle && typeof provider.getRandomValues === "function", "Web Crypto API is required");
  return provider;
}

function toBytes(value, expectedLength, label) {
  const bytes = value instanceof Uint8Array ? value : new Uint8Array(value);
  if (expectedLength !== undefined) {
    requireCondition(bytes.length === expectedLength, label + " must be exactly " + expectedLength + " bytes");
  }
  return bytes;
}

export async function deriveSegmentKey(rootKey, spaceId, cryptoProvider) {
  const crypto = getCrypto(cryptoProvider);
  const rootBytes = toBytes(rootKey, 32, "Sync Space root key");
  requireCondition(typeof spaceId === "string" && /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(spaceId), "space_id must be a canonical lowercase UUID");

  const rootMaterial = await crypto.subtle.importKey("raw", rootBytes, "HKDF", false, ["deriveBits"]);
  const salt = textEncoder.encode(spaceId);
  const info = textEncoder.encode("FRAME-Sync-V1/segment-encryption");
  const bits = await crypto.subtle.deriveBits(
    { name: "HKDF", hash: "SHA-256", salt, info },
    rootMaterial,
    256
  );

  const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", rootBytes));
  return {
    key: new Uint8Array(bits),
    keyId: Array.from(digest.slice(0, 16), byte => byte.toString(16).padStart(2, "0")).join("")
  };
}

export function segmentAadFields(envelope) {
  return {
    protocol: envelope.protocol,
    protocol_version: envelope.protocol_version,
    space_id: envelope.space_id,
    device_id: envelope.device_id,
    segment_id: envelope.segment_id,
    first_seq: envelope.first_seq,
    last_seq: envelope.last_seq,
    event_count: envelope.event_count,
    key_id: envelope.key_id,
    algorithm: envelope.algorithm
  };
}

function validateEnvelopeMetadata(envelope) {
  requireCondition(envelope && typeof envelope === "object", "Segment envelope is required");
  requireCondition(envelope.protocol === "frame-sync", "Unsupported protocol name");
  requireCondition(envelope.protocol_version === 1, "Unsupported protocol version");
  requireCondition(envelope.algorithm === "A256GCM", "Unsupported encryption algorithm");
  requireCondition(Number.isSafeInteger(envelope.event_count) && envelope.event_count >= 1 && envelope.event_count <= 100, "Invalid event_count");
  const first = parseSequence(envelope.first_seq, "first_seq");
  const last = parseSequence(envelope.last_seq, "last_seq");
  requireCondition(last >= first, "last_seq precedes first_seq");
  requireCondition(last - first + 1n === BigInt(envelope.event_count), "Sequence range is not contiguous with event_count");
  requireCondition(/^[0-9a-f]{32}$/.test(envelope.key_id), "Invalid key_id");
  requireCondition(/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(envelope.space_id), "Invalid space_id");
  requireCondition(/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(envelope.device_id), "Invalid device_id");
  requireCondition(/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(envelope.segment_id), "Invalid segment_id");
  requireCondition(typeof envelope.nonce === "string" && /^[A-Za-z0-9_-]{16}$/.test(envelope.nonce), "Invalid nonce encoding");
  requireCondition(typeof envelope.ciphertext === "string" && /^[A-Za-z0-9_-]+$/.test(envelope.ciphertext), "Invalid ciphertext encoding");
}

export async function encryptSegment({
  rootKey,
  metadata,
  plaintext,
  nonce,
  cryptoProvider
}) {
  const crypto = getCrypto(cryptoProvider);
  const derived = await deriveSegmentKey(rootKey, metadata.space_id, crypto);
  const nonceBytes = nonce === undefined
    ? crypto.getRandomValues(new Uint8Array(12))
    : toBytes(nonce, 12, "AES-GCM nonce");

  const envelope = {
    protocol: "frame-sync",
    protocol_version: 1,
    space_id: metadata.space_id,
    device_id: metadata.device_id,
    segment_id: metadata.segment_id,
    first_seq: metadata.first_seq,
    last_seq: metadata.last_seq,
    event_count: metadata.event_count,
    key_id: derived.keyId,
    algorithm: "A256GCM",
    nonce: base64UrlEncode(nonceBytes),
    ciphertext: ""
  };
  validateEnvelopeMetadata(envelope);

  const aad = textEncoder.encode(canonicalJson(segmentAadFields(envelope)));
  const aesKey = await crypto.subtle.importKey("raw", derived.key, { name: "AES-GCM" }, false, ["encrypt"]);
  const plainBytes = typeof plaintext === "string" ? textEncoder.encode(plaintext) : toBytes(plaintext);
  requireCondition(plainBytes.length <= MAX_SEGMENT_PLAINTEXT_BYTES, "Segment plaintext exceeds 512 KiB");
  const encrypted = await crypto.subtle.encrypt(
    { name: "AES-GCM", iv: nonceBytes, additionalData: aad, tagLength: 128 },
    aesKey,
    plainBytes
  );
  envelope.ciphertext = base64UrlEncode(new Uint8Array(encrypted));
  return envelope;
}

export async function decryptSegment({ rootKey, envelope, cryptoProvider }) {
  const crypto = getCrypto(cryptoProvider);
  validateEnvelopeMetadata(envelope);

  const derived = await deriveSegmentKey(rootKey, envelope.space_id, crypto);
  requireCondition(derived.keyId === envelope.key_id, "Sync Space key ID mismatch");

  const nonce = base64UrlDecode(envelope.nonce);
  requireCondition(nonce.length === 12, "AES-GCM nonce must be 12 bytes");
  const ciphertext = base64UrlDecode(envelope.ciphertext);
  requireCondition(ciphertext.length >= 16, "AES-GCM ciphertext is shorter than its tag");
  requireCondition(ciphertext.length <= MAX_SEGMENT_PLAINTEXT_BYTES + 16, "Segment ciphertext exceeds the 512 KiB plaintext limit");
  const aad = textEncoder.encode(canonicalJson(segmentAadFields(envelope)));

  const aesKey = await crypto.subtle.importKey("raw", derived.key, { name: "AES-GCM" }, false, ["decrypt"]);
  const decrypted = await crypto.subtle.decrypt(
    { name: "AES-GCM", iv: nonce, additionalData: aad, tagLength: 128 },
    aesKey,
    ciphertext
  );
  return new TextDecoder("utf-8", { fatal: true }).decode(decrypted);
}
