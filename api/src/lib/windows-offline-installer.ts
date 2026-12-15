import {
  createHash,
  createHmac,
  hkdfSync,
  randomBytes,
  randomUUID,
  timingSafeEqual,
} from 'node:crypto';
import { chmod, copyFile, mkdir, open, readFile, rename, rm } from 'node:fs/promises';
import path from 'node:path';

import {
  WINDOWS_OFFLINE_INSTALLER_ANY_CONFIG_SCHEMA,
  WINDOWS_OFFLINE_INSTALLER_EPILOGUE_MAGIC,
  WINDOWS_OFFLINE_INSTALLER_EPILOGUE_SIZE,
  WINDOWS_OFFLINE_INSTALLER_FLAGS,
  WINDOWS_OFFLINE_INSTALLER_HEADER_MAGIC,
  WINDOWS_OFFLINE_INSTALLER_HEADER_SIZE,
  WINDOWS_OFFLINE_INSTALLER_REUSABLE_SCHEMA_VERSION,
  WINDOWS_OFFLINE_INSTALLER_SCHEMA_VERSION,
  WINDOWS_OFFLINE_INSTALLER_SLOT_LENGTH,
  type WindowsOfflineInstallerAnyConfig,
} from '@openpath/shared/windows-offline-installer';

const HEADER_MAGIC_BYTES = Buffer.from(WINDOWS_OFFLINE_INSTALLER_HEADER_MAGIC, 'binary');
const EPILOGUE_MAGIC_BYTES = Buffer.from(WINDOWS_OFFLINE_INSTALLER_EPILOGUE_MAGIC, 'ascii');
const SHA256_SIZE = 32;

export interface ParsedWindowsOfflineInstaller {
  config: WindowsOfflineInstallerAnyConfig;
  trailerStart: number;
  payloadLength: number;
  slotLength: number;
  headerSize: number;
  epilogueSize: number;
  payloadSha256: Buffer;
}

function isSupportedSchemaVersion(schemaVersion: number): boolean {
  return (
    schemaVersion === WINDOWS_OFFLINE_INSTALLER_SCHEMA_VERSION ||
    schemaVersion === WINDOWS_OFFLINE_INSTALLER_REUSABLE_SCHEMA_VERSION
  );
}

function sha256(buffer: Buffer): Buffer {
  return createHash('sha256').update(buffer).digest();
}

function sha256Hex(buffer: Buffer): string {
  return createHash('sha256').update(buffer).digest('hex');
}

function buildHeader(payload: Buffer, slotLength: number, schemaVersion: number): Buffer {
  const header = Buffer.alloc(WINDOWS_OFFLINE_INSTALLER_HEADER_SIZE);
  HEADER_MAGIC_BYTES.copy(header, 0);
  header.writeUInt16LE(schemaVersion, 8);
  header.writeUInt16LE(WINDOWS_OFFLINE_INSTALLER_FLAGS, 10);
  header.writeUInt32LE(payload.length, 12);
  header.writeUInt32LE(slotLength, 16);
  sha256(payload).copy(header, 20);
  return header;
}

function buildEpilogue(slotLength: number): Buffer {
  const epilogue = Buffer.alloc(WINDOWS_OFFLINE_INSTALLER_EPILOGUE_SIZE);
  EPILOGUE_MAGIC_BYTES.copy(epilogue, 0);
  epilogue.writeUInt32LE(slotLength, 4);
  epilogue.writeUInt32LE(WINDOWS_OFFLINE_INSTALLER_HEADER_SIZE, 8);
  epilogue.writeUInt32LE(WINDOWS_OFFLINE_INSTALLER_EPILOGUE_SIZE, 12);
  return epilogue;
}

function serializePayload(config: WindowsOfflineInstallerAnyConfig): Buffer {
  const validated = WINDOWS_OFFLINE_INSTALLER_ANY_CONFIG_SCHEMA.parse(config);
  const payload = Buffer.from(JSON.stringify(validated), 'utf8');
  if (payload.length > WINDOWS_OFFLINE_INSTALLER_SLOT_LENGTH) {
    throw new Error('Payload exceeds offline installer slot length');
  }

  return payload;
}

function buildTrailer(payload: Buffer, slotLength: number, schemaVersion: number): Buffer {
  if (payload.length > slotLength) {
    throw new Error('Payload exceeds offline installer slot length');
  }

  const slot = Buffer.alloc(slotLength);
  payload.copy(slot, 0);
  return Buffer.concat([
    buildHeader(payload, slotLength, schemaVersion),
    slot,
    buildEpilogue(slotLength),
  ]);
}

function validateSlotLength(slotLength: number): void {
  if (slotLength !== WINDOWS_OFFLINE_INSTALLER_SLOT_LENGTH) {
    throw new Error(
      `Offline installer trailer slot length must be ${String(WINDOWS_OFFLINE_INSTALLER_SLOT_LENGTH)} in schema v1/v2`
    );
  }
}

function validateZeroPadding(slot: Buffer, payloadLength: number): void {
  for (let index = payloadLength; index < slot.length; index += 1) {
    if (slot[index] !== 0) {
      throw new Error('Offline installer payload slot contains non-zero padding');
    }
  }
}

async function readExactly(
  handle: Awaited<ReturnType<typeof open>>,
  buffer: Buffer,
  position: number,
  label: string
): Promise<void> {
  let offset = 0;

  while (offset < buffer.length) {
    const { bytesRead } = await handle.read(
      buffer,
      offset,
      buffer.length - offset,
      position + offset
    );
    if (bytesRead <= 0) {
      throw new Error(
        `Failed to read complete ${label}: expected ${String(buffer.length)} bytes, received ${String(offset)}`
      );
    }

    offset += bytesRead;
  }
}

async function writeExactly(
  handle: Awaited<ReturnType<typeof open>>,
  buffer: Buffer,
  position: number,
  label: string
): Promise<void> {
  let offset = 0;

  while (offset < buffer.length) {
    const { bytesWritten } = await handle.write(
      buffer,
      offset,
      buffer.length - offset,
      position + offset
    );
    if (bytesWritten <= 0) {
      throw new Error(
        `Failed to write complete ${label}: expected ${String(buffer.length)} bytes, wrote ${String(offset)}`
      );
    }

    offset += bytesWritten;
  }
}

function parsePayload(
  payload: Buffer,
  expectedSchemaVersion: number
): WindowsOfflineInstallerAnyConfig {
  let parsed: unknown;
  try {
    parsed = JSON.parse(payload.toString('utf8'));
  } catch (error) {
    const message = error instanceof Error ? error.message : 'Unknown JSON parse error';
    throw new Error(`Offline installer payload contains invalid JSON: ${message}`, {
      cause: error,
    });
  }

  const config = WINDOWS_OFFLINE_INSTALLER_ANY_CONFIG_SCHEMA.parse(parsed);
  if (config.schemaVersion !== expectedSchemaVersion) {
    throw new Error('Offline installer payload schemaVersion does not match the trailer header');
  }
  return config;
}

export function serialize(config: WindowsOfflineInstallerAnyConfig): Buffer {
  const payload = serializePayload(config);
  return buildTrailer(payload, WINDOWS_OFFLINE_INSTALLER_SLOT_LENGTH, config.schemaVersion);
}

export async function parseFromFile(filePath: string): Promise<ParsedWindowsOfflineInstaller> {
  const handle = await open(filePath, 'r');
  try {
    const { size: fileSize } = await handle.stat();
    if (fileSize < WINDOWS_OFFLINE_INSTALLER_EPILOGUE_SIZE) {
      throw new Error('Offline installer file is too small to contain a trailer epilogue');
    }

    const epilogue = Buffer.alloc(WINDOWS_OFFLINE_INSTALLER_EPILOGUE_SIZE);
    await readExactly(handle, epilogue, fileSize - epilogue.length, 'trailer epilogue');

    if (!epilogue.subarray(0, 4).equals(EPILOGUE_MAGIC_BYTES)) {
      throw new Error('Offline installer trailer epilogue magic is invalid');
    }

    const slotLength = epilogue.readUInt32LE(4);
    const headerSize = epilogue.readUInt32LE(8);
    const epilogueSize = epilogue.readUInt32LE(12);

    validateSlotLength(slotLength);

    if (headerSize !== WINDOWS_OFFLINE_INSTALLER_HEADER_SIZE) {
      throw new Error('Offline installer trailer header size is invalid');
    }
    if (epilogueSize !== WINDOWS_OFFLINE_INSTALLER_EPILOGUE_SIZE) {
      throw new Error('Offline installer trailer epilogue size is invalid');
    }

    const trailerStart = fileSize - headerSize - slotLength - epilogueSize;
    if (trailerStart < 0) {
      throw new Error('Offline installer trailer start is out of bounds');
    }

    const header = Buffer.alloc(headerSize);
    await readExactly(handle, header, trailerStart, 'trailer header');

    if (!header.subarray(0, 8).equals(HEADER_MAGIC_BYTES)) {
      throw new Error('Offline installer trailer header magic is invalid');
    }

    const schemaVersion = header.readUInt16LE(8);
    if (!isSupportedSchemaVersion(schemaVersion)) {
      throw new Error(`Unsupported offline installer schema version: ${String(schemaVersion)}`);
    }

    const flags = header.readUInt16LE(10);
    if (flags !== WINDOWS_OFFLINE_INSTALLER_FLAGS) {
      throw new Error('Offline installer trailer uses unsupported flags; schema requires 0');
    }

    const headerSlotLength = header.readUInt32LE(16);
    validateSlotLength(headerSlotLength);
    if (headerSlotLength !== slotLength) {
      throw new Error('Offline installer trailer slot length does not match the epilogue');
    }

    const payloadLength = header.readUInt32LE(12);
    if (payloadLength > slotLength) {
      throw new Error('Offline installer payload length exceeds slot length');
    }

    const slot = Buffer.alloc(slotLength);
    await readExactly(handle, slot, trailerStart + headerSize, 'payload slot');

    validateZeroPadding(slot, payloadLength);
    const payload = slot.subarray(0, payloadLength);
    const expectedHash = header.subarray(20, 20 + SHA256_SIZE);
    const actualHash = sha256(payload);
    if (!actualHash.equals(expectedHash)) {
      throw new Error('Offline installer payload SHA-256 does not match the header');
    }

    return {
      config: parsePayload(payload, schemaVersion),
      trailerStart,
      payloadLength,
      slotLength,
      headerSize,
      epilogueSize,
      payloadSha256: Buffer.from(expectedHash),
    };
  } finally {
    await handle.close();
  }
}

export async function applyOverlay(
  templatePath: string,
  outputPath: string,
  config: WindowsOfflineInstallerAnyConfig
): Promise<void> {
  const payload = serializePayload(config);
  const parsedTemplate = await parseFromFile(templatePath);
  const outputDirectory = path.dirname(outputPath);
  const outputFileName = path.basename(outputPath);
  await mkdir(outputDirectory, { recursive: true });

  const stagedOutputPath = path.join(
    outputDirectory,
    `.${outputFileName}.${process.pid.toString()}.${randomUUID()}.tmp-overlay`
  );

  try {
    await copyFile(templatePath, stagedOutputPath);
    // GitHub-provisioned templates are intentionally read-only. Make only the
    // private overlay temporary writable; the published artifact retains the
    // restrictive mode and the canonical template is never modified.
    await chmod(stagedOutputPath, 0o600);
    const handle = await open(stagedOutputPath, 'r+');
    try {
      const header = buildHeader(
        payload,
        WINDOWS_OFFLINE_INSTALLER_SLOT_LENGTH,
        config.schemaVersion
      );
      const slot = Buffer.alloc(WINDOWS_OFFLINE_INSTALLER_SLOT_LENGTH);
      payload.copy(slot, 0);
      const epilogue = buildEpilogue(WINDOWS_OFFLINE_INSTALLER_SLOT_LENGTH);

      await writeExactly(handle, header, parsedTemplate.trailerStart, 'trailer header');
      await writeExactly(
        handle,
        slot,
        parsedTemplate.trailerStart + parsedTemplate.headerSize,
        'payload slot'
      );
      await writeExactly(
        handle,
        epilogue,
        parsedTemplate.trailerStart +
          parsedTemplate.headerSize +
          WINDOWS_OFFLINE_INSTALLER_SLOT_LENGTH,
        'trailer epilogue'
      );
    } finally {
      await handle.close();
    }

    await rename(stagedOutputPath, outputPath);
  } finally {
    await rm(stagedOutputPath, { force: true });
  }
}

export async function hashFileSha256(filePath: string): Promise<string> {
  return sha256Hex(await readFile(filePath));
}

const REUSABLE_CACHE_KEY_CONTEXT = 'openpath:windows-offline-installer:reusable-cache:v1';
const REUSABLE_DOWNLOAD_REF_CONTEXT = 'openpath:windows-offline-installer:download-ref:v1';
const REUSABLE_DOWNLOAD_REF_PATTERN =
  /^r1_([0-9a-f]{32})_(\d{1,12})_([0-9a-f]{16})_([0-9a-f]{64})$/u;

function deriveReusableKey(secret: string, context: string): Buffer {
  const trimmed = secret.trim();
  if (trimmed.length === 0) {
    throw new Error('Windows offline installer signing secret is required');
  }

  return Buffer.from(
    hkdfSync(
      'sha256',
      Buffer.from(trimmed, 'utf8'),
      Buffer.alloc(0),
      Buffer.from(context, 'utf8'),
      32
    )
  );
}

export function computeReusableInstallerCacheKey(params: {
  templateVersion: string;
  templateCommit: string;
  apiUrl: string;
}): string {
  return createHash('sha256')
    .update(REUSABLE_CACHE_KEY_CONTEXT)
    .update('\0')
    .update(params.templateVersion)
    .update('\0')
    .update(params.templateCommit)
    .update('\0')
    .update(params.apiUrl)
    .digest('hex');
}

export function reusableInstallerStorageFileName(cacheKeyHash: string): string {
  if (!/^[0-9a-f]{64}$/u.test(cacheKeyHash)) {
    throw new Error('Invalid reusable installer cache key hash');
  }
  return `reusable-${cacheKeyHash.slice(0, 32)}.exe`;
}

export function computeReusableDownloadReferenceSignature(
  keyPrefix: string,
  expiresUnixSeconds: number,
  nonce: string,
  secret: string
): string {
  const signingKey = deriveReusableKey(secret, REUSABLE_DOWNLOAD_REF_CONTEXT);
  return createHmac('sha256', signingKey)
    .update(`r1_${keyPrefix}_${String(expiresUnixSeconds)}_${nonce}`)
    .digest('hex');
}

export function createReusableWindowsOfflineDownloadReference(params: {
  cacheKeyHash: string;
  expiresAt: Date;
  secret: string;
}): string {
  const keyPrefix = params.cacheKeyHash.slice(0, 32);
  const expiresUnixSeconds = Math.floor(params.expiresAt.getTime() / 1000);
  if (!Number.isFinite(expiresUnixSeconds) || expiresUnixSeconds <= 0) {
    throw new Error('Invalid reusable installer download expiry');
  }
  if (!/^[0-9a-f]{32}$/u.test(keyPrefix)) {
    throw new Error('Invalid reusable installer cache key hash');
  }
  const nonce = randomBytes(8).toString('hex');
  const signature = computeReusableDownloadReferenceSignature(
    keyPrefix,
    expiresUnixSeconds,
    nonce,
    params.secret
  );
  return `r1_${keyPrefix}_${String(expiresUnixSeconds)}_${nonce}_${signature}`;
}

export function isReusableWindowsOfflineDownloadReference(value: string): boolean {
  return value.startsWith('r1_');
}

export function verifyReusableWindowsOfflineDownloadReference(
  value: string,
  secret: string,
  now: Date = new Date()
):
  | { ok: true; keyPrefix: string; artifactStorageFileName: string }
  | {
      ok: false;
      reason: 'INVALID' | 'EXPIRED';
    } {
  const match = REUSABLE_DOWNLOAD_REF_PATTERN.exec(value);
  if (!match) return { ok: false, reason: 'INVALID' };

  const keyPrefix = match[1] ?? '';
  const expiresUnixSeconds = Number.parseInt(match[2] ?? '', 10);
  const nonce = match[3] ?? '';
  const providedSignature = match[4] ?? '';
  if (!Number.isFinite(expiresUnixSeconds) || expiresUnixSeconds <= 0) {
    return { ok: false, reason: 'INVALID' };
  }

  let expectedSignature: string;
  try {
    expectedSignature = computeReusableDownloadReferenceSignature(
      keyPrefix,
      expiresUnixSeconds,
      nonce,
      secret
    );
  } catch {
    return { ok: false, reason: 'INVALID' };
  }

  const provided = Buffer.from(providedSignature, 'hex');
  const expected = Buffer.from(expectedSignature, 'hex');
  if (provided.length !== expected.length || !timingSafeEqual(provided, expected)) {
    return { ok: false, reason: 'INVALID' };
  }
  if (expiresUnixSeconds * 1000 <= now.getTime()) {
    return { ok: false, reason: 'EXPIRED' };
  }

  return {
    ok: true,
    keyPrefix,
    artifactStorageFileName: `reusable-${keyPrefix}.exe`,
  };
}
