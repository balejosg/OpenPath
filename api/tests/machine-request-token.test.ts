import assert from 'node:assert/strict';
import { createHmac } from 'node:crypto';
import { describe, test } from 'node:test';

process.env.NODE_ENV = 'test';
process.env.JWT_SECRET = 'test-jwt-secret';

const MACHINE = { id: 'machine_1a2b3c4d', downloadTokenHash: 'a'.repeat(64) };

function encode(value: string | Buffer): string {
  return Buffer.from(value).toString('base64url');
}

function sign(key: string | Buffer, value: string): Buffer {
  return createHmac('sha256', key).update(value).digest();
}

await describe('machine request token', async () => {
  const { createMachineRequestToken, isMachineRequestTokenFor, readMachineRequestTokenId } =
    await import('../src/lib/machine-request-token.js');
  const { generateMachineToken } = await import('../src/lib/machine-download-token.js');

  function issue(machine = MACHINE): string {
    const value = createMachineRequestToken(machine);
    assert.ok(value);
    return value;
  }

  await test('has a versioned format bound to a key derived from the server secret', () => {
    const key = sign('test-jwt-secret', 'openpath:machine-request-token:v1');
    const mac = sign(key, `${MACHINE.id}\0${MACHINE.downloadTokenHash}`);

    assert.equal(issue(), `ort1.${encode(MACHINE.id)}.${encode(mac)}`);
  });

  await test('identifies its machine and verifies against it', () => {
    const value = issue();

    assert.equal(readMachineRequestTokenId(value), MACHINE.id);
    assert.equal(isMachineRequestTokenFor(value, MACHINE), true);
  });

  await test('dies when the machine token hash changes', () => {
    const value = issue();

    assert.equal(
      isMachineRequestTokenFor(value, { ...MACHINE, downloadTokenHash: 'b'.repeat(64) }),
      false
    );
  });

  await test('does not exist for a machine without a machine token', () => {
    const machine = { ...MACHINE, downloadTokenHash: null };

    assert.equal(createMachineRequestToken(machine), null);
    assert.equal(isMachineRequestTokenFor(issue(), machine), false);
  });

  await test('cannot be moved to another machine', () => {
    const other = { ...MACHINE, id: 'machine_99999999' };
    const [version, , mac] = issue().split('.');
    const forged = `${String(version)}.${encode(other.id)}.${String(mac)}`;

    assert.equal(isMachineRequestTokenFor(issue(), other), false);
    assert.equal(isMachineRequestTokenFor(forged, other), false);
  });

  await test('refuses anything that is not exactly the issued value, without throwing', () => {
    const value = issue();
    const [version, id, mac] = value.split('.') as [string, string, string];
    const flipped = `${mac.startsWith('A') ? 'B' : 'A'}${mac.slice(1)}`;
    const malformed = [
      '',
      '.',
      '..',
      version,
      `${version}.${id}`,
      `${version}.${id}.`,
      `${version}..${mac}`,
      `ort2.${id}.${mac}`,
      `${version}.${id}.${mac}.`,
      `${version}.${id}.${mac}=`,
      `${version}.${id}.${flipped}`,
      `${version}.${id}.${mac.slice(0, -1)}`,
      `${version}.${id}.${mac}A`,
      `${version}.${id}.${'ñ'.repeat(mac.length)}`,
      ` ${value}`,
      `${value}\n`,
      `${version}.${id}.${mac.repeat(1_000)}`,
      generateMachineToken(),
    ];

    for (const [index, candidate] of malformed.entries()) {
      assert.equal(isMachineRequestTokenFor(candidate, MACHINE), false, `case ${String(index)}`);
    }
  });

  await test('reads no machine id from a value it could not have issued', () => {
    const [version, id, mac] = issue().split('.') as [string, string, string];
    const unreadable = [
      '',
      `${version}.${id}`,
      `ort2.${id}.${mac}`,
      `${version}.!!!.${mac}`,
      `${version}.${id}=.${mac}`,
      `${version}.${encode('machine\u0000x')}.${mac}`,
      `${version}.${encode('x'.repeat(51))}.${mac}`,
      `${version}.${encode(Buffer.from([0xff, 0xfe]))}.${mac}`,
    ];

    for (const [index, candidate] of unreadable.entries()) {
      assert.equal(readMachineRequestTokenId(candidate), null, `case ${String(index)}`);
    }
  });
});
