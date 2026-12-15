import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { mkdtemp, readFile, rm, stat, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { describe, test } from 'node:test';

import { parseFromFile, serialize } from '../src/lib/windows-offline-installer.js';
import {
  createWindowsOfflineInstallerService,
  WindowsOfflineInstallerError,
} from '../src/services/windows-offline-installer-artifact.service.js';
import type { WindowsOfflineInstallerReusableConfig } from '@openpath/shared/windows-offline-installer';

const adminUser = {
  sub: 'user_admin_1',
  email: 'admin@example.test',
  name: 'Admin',
  roles: [{ role: 'admin' as const, groupIds: [] }],
  type: 'access' as const,
};

const teacherUser = {
  sub: 'user_teacher_1',
  email: 'teacher@example.test',
  name: 'Teacher',
  roles: [{ role: 'teacher' as const, groupIds: [] }],
  type: 'access' as const,
};

function sha256(value: Buffer): string {
  return createHash('sha256').update(value).digest('hex');
}

function buildEnv(root: string, templateSha256: string): Record<string, string> {
  return {
    OPENPATH_WINDOWS_OFFLINE_TEMPLATE_DIR: path.join(root, 'templates'),
    OPENPATH_WINDOWS_OFFLINE_ARTIFACTS_DIR: path.join(root, 'artifacts'),
    OPENPATH_WINDOWS_OFFLINE_TEMPLATE_VERSION: '4.1.0',
    OPENPATH_WINDOWS_OFFLINE_TEMPLATE_COMMIT: 'b'.repeat(40),
    OPENPATH_WINDOWS_OFFLINE_TEMPLATE_SHA256: templateSha256,
    PUBLIC_URL: 'https://openpath.example.test',
  };
}

void describe('OpenPath Windows offline installer reusable artifact service', () => {
  void test('requires an admin user before generating anything', async () => {
    const root = await mkdtemp(path.join(tmpdir(), 'openpath-artifact-admin-'));
    const templateBytes = Buffer.from('template');
    let overlayCalls = 0;

    try {
      const service = createWindowsOfflineInstallerService({
        env: buildEnv(root, sha256(templateBytes)),
        signingSecret: 'artifact-test-secret',
        loadTemplate: () => ({
          filePath: path.join(root, 'template.exe'),
          version: '4.1.0',
          commit: 'b'.repeat(40),
          sha256: sha256(templateBytes),
        }),
        applyOverlay: () => {
          overlayCalls += 1;
          return Promise.resolve();
        },
      });

      await assert.rejects(
        () =>
          service.generate({
            apiUrl: 'https://openpath.example.test',
            user: teacherUser,
          }),
        (error: unknown) =>
          error instanceof WindowsOfflineInstallerError && error.code === 'FORBIDDEN'
      );
      assert.equal(overlayCalls, 0);
    } finally {
      await rm(root, { recursive: true, force: true });
    }
  });

  void test('overlays a reusable v2 instance installer, caches it per template/apiUrl, and returns reusable metadata', async () => {
    const root = await mkdtemp(path.join(tmpdir(), 'openpath-artifact-reusable-'));
    const templateBytes = serialize({
      schemaVersion: 1,
      apiUrl: 'https://openpath.example.test',
      classroomId: 'template-classroom',
      enrollmentToken: 'template-token',
      enrollmentTokenExpiresAt: '2036-01-01T00:00:00.000Z',
      captivePortalDomains: [],
      options: {
        approvedStudentBrowsers: ['Firefox'],
        installFirefoxIfMissing: true,
        enforceManagedBrowserBoundary: true,
      },
    });
    const env = buildEnv(root, sha256(templateBytes));
    const overlayCalls: WindowsOfflineInstallerReusableConfig[] = [];
    const templatePath = path.join(root, 'template.exe');

    try {
      await writeFile(templatePath, templateBytes);
      const service = createWindowsOfflineInstallerService({
        env,
        signingSecret: 'artifact-test-secret',
        loadTemplate: () => ({
          filePath: templatePath,
          version: '4.1.0',
          commit: 'b'.repeat(40),
          sha256: sha256(templateBytes),
        }),
        applyOverlay: async (_templatePath, outputPath, payload) => {
          overlayCalls.push(payload as WindowsOfflineInstallerReusableConfig);
          await writeFile(outputPath, serialize(payload));
        },
      });

      const first = await service.generate({
        apiUrl: 'https://openpath.example.test/base',
        classroomId: 'classroom-7',
        user: adminUser,
      });
      assert.equal(first.fileName, 'OpenPath-Windows-Setup.exe');
      assert.equal(first.version, '4.1.0');
      assert.equal(first.reusable, true);
      assert.equal('tokenExpiresAt' in first, false);
      assert.match(
        first.downloadUrl,
        /^https:\/\/openpath\.example\.test\/base\/api\/windows-offline-installer\/download\?ref=r1_/u
      );
      assert.equal((await stat(path.join(root, 'artifacts'))).mode & 0o777, 0o700);
      assert.equal(overlayCalls.length, 1);
      const overlayPayload = overlayCalls[0];
      assert.ok(overlayPayload);
      assert.equal(overlayPayload.schemaVersion, 2);
      assert.equal(overlayPayload.apiUrl, 'https://openpath.example.test/base');
      assert.equal('classroomId' in overlayPayload, false);
      assert.equal('enrollmentToken' in overlayPayload, false);
      assert.equal(overlayPayload.options.appControlProfile, 'ManagedBrowserCompatibility');
      assert.deepEqual(overlayPayload.options.approvedStudentBrowsers, ['Firefox']);

      const parsed = await parseFromFile(first.artifactPath);
      assert.deepEqual(parsed.config, overlayPayload);

      const second = await service.generate({
        apiUrl: 'https://openpath.example.test/base',
        classroomId: 'classroom-8',
        user: adminUser,
      });
      assert.equal(second.sha256, first.sha256);
      assert.equal(second.artifactPath, first.artifactPath);
      assert.equal(second.reusable, true);
      assert.notEqual(second.downloadUrl, first.downloadUrl);
      assert.equal(overlayCalls.length, 1, 'same template/apiUrl must reuse cached bytes');

      const differentApi = await service.generate({
        apiUrl: 'https://openpath.example.test/other',
        user: adminUser,
      });
      assert.equal(overlayCalls.length, 2, 'different apiUrl must build a distinct artifact');
      assert.notEqual(differentApi.sha256, first.sha256);
    } finally {
      await rm(root, { recursive: true, force: true });
    }
  });

  void test('regenerates the cached artifact when the cached bytes no longer match metadata', async () => {
    const root = await mkdtemp(path.join(tmpdir(), 'openpath-artifact-corrupt-'));
    const templateBytes = Buffer.from('template');
    let overlayCalls = 0;
    const templatePath = path.join(root, 'template.exe');

    try {
      await writeFile(templatePath, templateBytes);
      const service = createWindowsOfflineInstallerService({
        env: buildEnv(root, sha256(templateBytes)),
        signingSecret: 'artifact-test-secret',
        loadTemplate: () => ({
          filePath: templatePath,
          version: '4.1.0',
          commit: 'b'.repeat(40),
          sha256: sha256(templateBytes),
        }),
        applyOverlay: async (_templatePath, outputPath, payload) => {
          overlayCalls += 1;
          await writeFile(outputPath, serialize(payload));
        },
      });

      const first = await service.generate({
        apiUrl: 'https://openpath.example.test',
        user: adminUser,
      });
      await writeFile(first.artifactPath, 'tampered');
      const second = await service.generate({
        apiUrl: 'https://openpath.example.test',
        user: adminUser,
      });
      assert.equal(overlayCalls, 2);
      assert.equal(second.sha256, first.sha256);
      assert.notEqual(await readFile(second.artifactPath, 'utf8'), 'tampered');
    } finally {
      await rm(root, { recursive: true, force: true });
    }
  });

  void test('fails safely when publishing the cached artifact fails', async () => {
    const root = await mkdtemp(path.join(tmpdir(), 'openpath-artifact-publish-failure-'));
    const templateBytes = Buffer.from('template');
    const templatePath = path.join(root, 'template.exe');

    try {
      await writeFile(templatePath, templateBytes);
      const service = createWindowsOfflineInstallerService({
        env: buildEnv(root, sha256(templateBytes)),
        signingSecret: 'artifact-test-secret',
        loadTemplate: () => ({
          filePath: templatePath,
          version: '4.1.0',
          commit: 'b'.repeat(40),
          sha256: sha256(templateBytes),
        }),
        applyOverlay: async (_templatePath, outputPath, payload) => {
          await writeFile(outputPath, serialize(payload));
        },
        renameArtifact: () => Promise.reject(new Error('simulated publish failure')),
      });

      await assert.rejects(
        () =>
          service.generate({
            apiUrl: 'https://openpath.example.test',
            user: adminUser,
          }),
        (error: unknown) =>
          error instanceof WindowsOfflineInstallerError && error.code === 'ARTIFACT_PUBLISH_FAILED'
      );
    } finally {
      await rm(root, { recursive: true, force: true });
    }
  });
});
