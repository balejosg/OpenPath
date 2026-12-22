import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import assert from 'node:assert/strict';

import { buildWindowsAgentFileManifest } from '../src/lib/server-asset-windows.js';

void test('the Windows agent manifest publishes windows/tray/*.cs and nothing else from tray/', () => {
  const files = buildWindowsAgentFileManifest();
  const paths = files.map((file) => file.relativePath);
  assert.ok(paths.includes('tray/OpenPathTray.cs'), 'tray/OpenPathTray.cs must be in the manifest');
  assert.ok(
    paths.every((entry) => !entry.startsWith('tray/') || entry.endsWith('.cs')),
    'only .cs files may ship from tray/'
  );
});

void test('the Windows agent manifest ignores non-source files in tray/', () => {
  const windowsRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'openpath-win-tray-'));
  const previous = process.env.OPENPATH_WINDOWS_AGENT_ROOT;
  try {
    fs.mkdirSync(path.join(windowsRoot, 'tray'), { recursive: true });
    fs.mkdirSync(path.join(windowsRoot, 'lib'), { recursive: true });
    fs.writeFileSync(path.join(windowsRoot, 'tray', 'OpenPathTray.cs'), '// tray source\n');
    fs.writeFileSync(path.join(windowsRoot, 'tray', 'notes.txt'), 'not shippable\n');
    process.env.OPENPATH_WINDOWS_AGENT_ROOT = windowsRoot;

    const paths = buildWindowsAgentFileManifest().map((file) => file.relativePath);
    assert.ok(paths.includes('tray/OpenPathTray.cs'));
    assert.ok(!paths.includes('tray/notes.txt'));
  } finally {
    if (previous === undefined) {
      delete process.env.OPENPATH_WINDOWS_AGENT_ROOT;
    } else {
      process.env.OPENPATH_WINDOWS_AGENT_ROOT = previous;
    }
    fs.rmSync(windowsRoot, { recursive: true, force: true });
  }
});

void test('the Windows agent manifest publishes only the Rust prebuilt native host artifacts from native-host/', () => {
  const windowsRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'openpath-win-native-host-'));
  const previous = process.env.OPENPATH_WINDOWS_AGENT_ROOT;
  try {
    fs.mkdirSync(path.join(windowsRoot, 'lib'), { recursive: true });
    fs.mkdirSync(path.join(windowsRoot, 'scripts'), { recursive: true });
    fs.mkdirSync(path.join(windowsRoot, 'tray'), { recursive: true });
    fs.mkdirSync(path.join(windowsRoot, 'native-host', 'prebuilt'), { recursive: true });
    fs.writeFileSync(path.join(windowsRoot, 'tray', 'OpenPathTray.cs'), '// tray source\n');
    fs.writeFileSync(
      path.join(windowsRoot, 'native-host', 'prebuilt', 'OpenPath-NativeHost.exe'),
      Buffer.from('MZ-prebuilt')
    );
    fs.writeFileSync(
      path.join(windowsRoot, 'native-host', 'prebuilt', 'OpenPath-NativeHost.prebuilt.json'),
      '{"schemaVersion":1}\n'
    );
    fs.writeFileSync(
      path.join(windowsRoot, 'native-host', 'prebuilt', 'notes.txt'),
      'not shippable\n'
    );
    fs.writeFileSync(
      path.join(windowsRoot, 'native-host', 'OpenPathNativeHost.cs'),
      '// retired C# source\n'
    );
    process.env.OPENPATH_WINDOWS_AGENT_ROOT = windowsRoot;

    const paths = buildWindowsAgentFileManifest().map((file) => file.relativePath);
    assert.ok(paths.includes('native-host/prebuilt/OpenPath-NativeHost.exe'));
    assert.ok(paths.includes('native-host/prebuilt/OpenPath-NativeHost.prebuilt.json'));
    assert.ok(!paths.includes('native-host/prebuilt/notes.txt'));
    assert.ok(!paths.includes('native-host/OpenPathNativeHost.cs'));
    assert.ok(
      paths.every(
        (entry) =>
          !entry.startsWith('native-host/') ||
          entry === 'native-host/prebuilt/OpenPath-NativeHost.exe' ||
          entry === 'native-host/prebuilt/OpenPath-NativeHost.prebuilt.json'
      )
    );
  } finally {
    if (previous === undefined) {
      delete process.env.OPENPATH_WINDOWS_AGENT_ROOT;
    } else {
      process.env.OPENPATH_WINDOWS_AGENT_ROOT = previous;
    }
    fs.rmSync(windowsRoot, { recursive: true, force: true });
  }
});

void test('the Windows agent manifest publishes only the openpathd prebuilt pair from agent/', () => {
  const windowsRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'openpath-win-agent-service-'));
  const previous = process.env.OPENPATH_WINDOWS_AGENT_ROOT;
  try {
    for (const relativePath of [
      'agent/prebuilt/openpathd.exe',
      'agent/prebuilt/openpathd.prebuilt.json',
      'agent/prebuilt/notes.txt',
      'agent/prebuilt/not-openpathd.exe',
      'agent/signed/openpathd.exe',
    ]) {
      fs.mkdirSync(path.dirname(path.join(windowsRoot, relativePath)), { recursive: true });
      fs.writeFileSync(path.join(windowsRoot, relativePath), relativePath);
    }
    process.env.OPENPATH_WINDOWS_AGENT_ROOT = windowsRoot;

    for (const includeBootstrapFiles of [false, true]) {
      const paths = buildWindowsAgentFileManifest({ includeBootstrapFiles })
        .map((file) => file.relativePath)
        .filter((entry) => entry.startsWith('agent/'));
      assert.deepEqual(paths, [
        'agent/prebuilt/openpathd.exe',
        'agent/prebuilt/openpathd.prebuilt.json',
      ]);
    }
  } finally {
    if (previous === undefined) {
      delete process.env.OPENPATH_WINDOWS_AGENT_ROOT;
    } else {
      process.env.OPENPATH_WINDOWS_AGENT_ROOT = previous;
    }
    fs.rmSync(windowsRoot, { recursive: true, force: true });
  }
});
