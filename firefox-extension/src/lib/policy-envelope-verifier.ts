import { parsePolicySnapshot, type SignedPolicyPayload } from './managed-trust.js';

export type VerifyEnvelopeFailureReason =
  | 'invalid-shape'
  | 'key-mismatch'
  | 'invalid-signature'
  | 'seq-rollback'
  | 'expired';

export type VerifyEnvelopeResult =
  | { ok: true; payload: SignedPolicyPayload }
  | { ok: false; reason: VerifyEnvelopeFailureReason };

export function decodeBase64Url(input: string): Uint8Array | null {
  const trimmed = input.trim();
  if (!trimmed || !/^[A-Za-z0-9_-]+$/.test(trimmed)) {
    return null;
  }
  const remainder = trimmed.length % 4;
  if (remainder === 1) {
    return null;
  }
  const padded =
    trimmed.replace(/-/g, '+').replace(/_/g, '/') +
    (remainder === 0 ? '' : '='.repeat(4 - remainder));
  try {
    const binary = atob(padded);
    const bytes = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) {
      bytes[i] = binary.charCodeAt(i);
    }
    return bytes;
  } catch {
    return null;
  }
}

export async function importPolicyPublicKey(
  raw65B64Url: string,
  subtle: SubtleCrypto | undefined = (globalThis.crypto as Crypto | undefined)?.subtle
): Promise<CryptoKey | null> {
  if (!subtle) {
    return null;
  }
  const keyBytes = decodeBase64Url(raw65B64Url);
  if (keyBytes?.length !== 65 || keyBytes[0] !== 0x04) {
    return null;
  }
  try {
    return await subtle.importKey(
      'raw',
      keyBytes.slice(),
      { name: 'ECDSA', namedCurve: 'P-256' },
      false,
      ['verify']
    );
  } catch {
    return null;
  }
}

export async function verifySignedPolicyEnvelope(options: {
  envelope: unknown;
  cryptoKey: CryptoKey;
  expectedKeyId: string;
  minSeq: number;
  nowMs?: number;
  subtle?: SubtleCrypto | undefined;
}): Promise<VerifyEnvelopeResult> {
  const subtle = options.subtle ?? (globalThis.crypto as Crypto | undefined)?.subtle;
  const nowMs = options.nowMs ?? Date.now();
  if (!subtle || !options.envelope || typeof options.envelope !== 'object') {
    return { ok: false, reason: 'invalid-shape' };
  }
  const env = options.envelope as Record<string, unknown>;
  if (env.schemaVersion !== 1 || env.alg !== 'ES256') {
    return { ok: false, reason: 'invalid-shape' };
  }
  const keyId = typeof env.keyId === 'string' ? env.keyId.trim().toLowerCase() : '';
  if (!keyId || keyId !== options.expectedKeyId.trim().toLowerCase()) {
    return { ok: false, reason: 'key-mismatch' };
  }
  const payloadB64Url = typeof env.payloadB64Url === 'string' ? env.payloadB64Url.trim() : '';
  const signatureB64Url = typeof env.signatureB64Url === 'string' ? env.signatureB64Url.trim() : '';
  const sigBytes = decodeBase64Url(signatureB64Url);
  if (!payloadB64Url || sigBytes?.length !== 64) {
    return { ok: false, reason: 'invalid-shape' };
  }

  let signatureValid: boolean;
  try {
    const signedBytes = new TextEncoder().encode(payloadB64Url);
    signatureValid = await subtle.verify(
      { name: 'ECDSA', hash: 'SHA-256' },
      options.cryptoKey,
      sigBytes.slice(),
      signedBytes
    );
  } catch {
    signatureValid = false;
  }
  if (!signatureValid) {
    return { ok: false, reason: 'invalid-signature' };
  }

  const payloadBytes = decodeBase64Url(payloadB64Url);
  if (!payloadBytes) {
    return { ok: false, reason: 'invalid-shape' };
  }
  let rawPayload: unknown;
  try {
    rawPayload = JSON.parse(new TextDecoder().decode(payloadBytes));
  } catch {
    return { ok: false, reason: 'invalid-shape' };
  }
  if (!rawPayload || typeof rawPayload !== 'object') {
    return { ok: false, reason: 'invalid-shape' };
  }
  const record = rawPayload as Record<string, unknown>;
  if (record.schemaVersion !== 1) {
    return { ok: false, reason: 'invalid-shape' };
  }
  const seq = typeof record.seq === 'number' && Number.isSafeInteger(record.seq) ? record.seq : -1;
  const issuedAt = typeof record.issuedAt === 'string' ? record.issuedAt : '';
  const expiresAt = typeof record.expiresAt === 'string' ? record.expiresAt : '';
  const expiresMs = Date.parse(expiresAt);
  if (seq < 0 || !issuedAt || !Number.isFinite(expiresMs)) {
    return { ok: false, reason: 'invalid-shape' };
  }
  if (seq < options.minSeq) {
    return { ok: false, reason: 'seq-rollback' };
  }
  const snapshot = parsePolicySnapshot(record);
  if (!snapshot) {
    return { ok: false, reason: 'invalid-shape' };
  }
  if (nowMs > expiresMs) {
    return { ok: false, reason: 'expired' };
  }
  return {
    ok: true,
    payload: {
      schemaVersion: 1,
      seq,
      issuedAt,
      expiresAt,
      ...snapshot,
    },
  };
}
