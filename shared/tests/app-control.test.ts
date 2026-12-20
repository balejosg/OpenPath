import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';

import {
  ClassroomAppIdentitySchema,
  ClassroomAppControlConfigSchema,
  ClassroomApprovedAppSchema,
  ClassroomAppRequestSchema,
  MachineAppRequestSubmitSchema,
  MachineAppRequestSubmitResponseSchema,
  MachineAppRequestStatusResponseSchema,
  getPublisherOrganization,
  hasInterpreterWarning,
  isNeverApprovableProduct,
  normalizeAppIdentityKey,
} from '../src/app-control.js';
import { MachineClientConfigResponseSchema } from '../src/machine-decommission.js';

const contractPath = resolve(
  import.meta.dirname,
  '..',
  'contracts',
  'app-control-catalog.contract.json'
);
const contract = JSON.parse(readFileSync(contractPath, 'utf8')) as {
  normalizationVectors: { input: string; key: string }[];
};

describe('app-control catalog', () => {
  it('normalizes every contract vector', () => {
    for (const vector of contract.normalizationVectors) {
      assert.equal(
        normalizeAppIdentityKey(vector.input),
        vector.key,
        `vector ${JSON.stringify(vector.input)}`
      );
    }
  });

  it('normalizes the core edge vectors', () => {
    assert.equal(
      normalizeAppIdentityKey('MICROSOFT® WINDOWS® OPERATING SYSTEM'),
      'MICROSOFTWINDOWSOPERATINGSYSTEM'
    );
    assert.equal(normalizeAppIdentityKey('Visual Studio Code'), 'VISUALSTUDIOCODE');
    assert.equal(normalizeAppIdentityKey('Ｇｏｏｇｌｅ Ｃｈｒｏｍｅ'), 'GOOGLECHROME');
    assert.equal(normalizeAppIdentityKey('Microsoft™ Edge'), 'MICROSOFTTMEDGE');
    assert.equal(normalizeAppIdentityKey('Straße'), 'STRAßE');
    assert.equal(normalizeAppIdentityKey('Café'), 'CAFÉ');
    assert.equal(normalizeAppIdentityKey('Cafe\u0301'), 'CAFÉ');
    assert.equal(normalizeAppIdentityKey('GitHub Copilot'), 'GITHUBCOPILOT');
  });

  it('marks Chrome as never approvable regardless of case', () => {
    assert.equal(isNeverApprovableProduct('GOOGLE CHROME'), true);
    assert.equal(isNeverApprovableProduct('Google Chrome'), true);
  });

  it('compares never-approvable products by exact normalized equality', () => {
    assert.equal(isNeverApprovableProduct('MICROSOFT EDGE'), true);
    assert.equal(isNeverApprovableProduct('MICROSOFT EDGE WEBVIEW2'), false);
  });

  it('keeps Windows Terminal approvable with an interpreter warning', () => {
    assert.equal(isNeverApprovableProduct('WINDOWS TERMINAL'), false);
    assert.equal(hasInterpreterWarning('WINDOWS TERMINAL'), true);
  });

  it('vetoes other browsers and remote or transfer tools, not their unrelated neighbours', () => {
    for (const product of [
      'BRAVE BROWSER',
      'Opera Internet Browser',
      'OPERA GX',
      'VIVALDI',
      'TOR BROWSER',
      'CHROMIUM',
      'FIREFOX',
      'MOZILLA FIREFOX',
      'LIBREWOLF',
      'WATERFOX',
      'INTERNET EXPLORER',
      'POWERSHELL',
      'THE CURL EXECUTABLE',
      'OPENSSH FOR WINDOWS',
      'WINDOWS PACKAGE MANAGER',
      'FILEZILLA',
      'WINSCP',
      'PUTTY SUITE',
    ]) {
      assert.equal(isNeverApprovableProduct(product), true, product);
    }
    for (const product of [
      'MICROSOFT EDGE WEBVIEW2',
      'WINDOWS TERMINAL',
      'VISUAL STUDIO CODE',
      'POWERSHELL EXTENSION',
      'GIT',
      'PYTHON',
    ]) {
      assert.equal(isNeverApprovableProduct(product), false, product);
    }
  });

  it('rejects the Windows operating-system product', () => {
    assert.equal(isNeverApprovableProduct('MICROSOFT® WINDOWS® OPERATING SYSTEM'), true);
  });

  it('extracts the organization from a publisher DN', () => {
    assert.equal(
      getPublisherOrganization('O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US'),
      'MICROSOFT CORPORATION'
    );
    assert.equal(getPublisherOrganization('CN=Publisher, O=Example Inc, C=US'), 'Example Inc');
    assert.equal(getPublisherOrganization('CN=Unsigned'), 'CN=Unsigned');
    assert.equal(
      getPublisherOrganization('O="GITHUB, INC.", L=SAN FRANCISCO, S=CALIFORNIA, C=US'),
      'GITHUB, INC.'
    );
    assert.equal(
      getPublisherOrganization('CN="Fake, O=SPOOF", O="REAL, INC.", C=US'),
      'REAL, INC.'
    );
    assert.equal(getPublisherOrganization('O=ACME\\, S.L., C=ES'), 'ACME, S.L.');
  });

  it('allows slashes in identities but rejects wildcards, backslashes and control characters', () => {
    assert.equal(
      ClassroomAppIdentitySchema.safeParse({
        publisherName: 'O=LEGO SYSTEM A/S, C=DK',
        productName: 'PL/SQL DEVELOPER',
      }).success,
      true
    );
    for (const bad of ['*', '?', '\\', '-', 'CODE\u0007']) {
      assert.equal(
        ClassroomAppIdentitySchema.safeParse({
          publisherName: 'O=LEGO SYSTEM A/S, C=DK',
          productName: bad,
        }).success,
        false
      );
    }
    assert.equal(
      ClassroomAppIdentitySchema.safeParse({
        publisherName: 'CN="Fake, O=SPOOF", C=US',
        productName: 'VISUAL STUDIO CODE',
      }).success,
      false
    );
  });

  it('validates classroom app identities', () => {
    for (const publisherName of ['*', '-', '', 'CN=No Organization']) {
      assert.equal(
        ClassroomAppIdentitySchema.safeParse({
          publisherName,
          productName: 'VISUAL STUDIO CODE',
        }).success,
        false
      );
    }
    assert.equal(
      ClassroomAppIdentitySchema.safeParse({
        publisherName: 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US',
        productName: '*',
      }).success,
      false
    );
    assert.equal(
      ClassroomAppIdentitySchema.safeParse({
        publisherName: 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US',
        productName: 'VISUAL STUDIO CODE',
      }).success,
      true
    );
  });

  it('preserves non-ASCII identity characters exactly', () => {
    const publisherName = 'O=EXAMPLE® CORPORATION, C=ES';
    const productName = 'APLICACIÓN ÑANDÚ™';
    const parsed = ClassroomAppIdentitySchema.parse({ publisherName, productName });
    assert.equal(parsed.publisherName, publisherName);
    assert.equal(parsed.productName, productName);
  });

  it('parses classroom app control config and machine request schemas', () => {
    assert.equal(
      ClassroomAppControlConfigSchema.parse({
        approvedApplications: [
          {
            publisherName: 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US',
            productName: 'VISUAL STUDIO CODE',
          },
        ],
      }).approvedApplications.length,
      1
    );

    const submit = MachineAppRequestSubmitSchema.parse({
      publisherName: 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US',
      productName: 'VISUAL STUDIO CODE',
      displayName: 'Visual Studio Code',
      sampleBinary: 'Code.exe',
      reason: 'Clase de programación',
      clientVersion: '1.0.0',
    });
    assert.equal(submit.productName, 'VISUAL STUDIO CODE');

    assert.equal(
      MachineAppRequestSubmitResponseSchema.parse({
        success: true,
        requestId: 'req-1',
        status: 'pending',
        aggregated: false,
      }).aggregated,
      false
    );
    assert.equal(
      MachineAppRequestStatusResponseSchema.parse({
        success: true,
        status: 'pending',
        resolutionNote: null,
      }).status,
      'pending'
    );
  });

  it('describes classroom approved apps and requests with derived fields', () => {
    assert.equal(
      ClassroomApprovedAppSchema.parse({
        id: 'app-1',
        classroomId: 'class-1',
        publisherName: 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US',
        productName: 'VISUAL STUDIO CODE',
        approvedBy: 'teacher@example.com',
        approvedAt: '2026-12-18T10:00:00.000Z',
        sourceRequestId: null,
        publisherOrganization: 'MICROSOFT CORPORATION',
        interpreterWarning: true,
      }).interpreterWarning,
      true
    );
    assert.equal(
      ClassroomAppRequestSchema.parse({
        id: 'req-1',
        classroomId: 'class-1',
        publisherName: 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US',
        productName: 'WINDOWS TERMINAL',
        displayName: 'Windows Terminal',
        sampleBinary: 'OpenConsole.exe',
        reason: null,
        clientVersion: '1.0.0',
        status: 'pending',
        requestCount: 1,
        machineHostnames: ['pc01'],
        createdAt: '2026-12-18T10:00:00.000Z',
        updatedAt: '2026-12-18T10:00:00.000Z',
        resolvedAt: null,
        resolvedBy: null,
        resolutionNote: null,
        publisherOrganization: 'MICROSOFT CORPORATION',
        interpreterWarning: true,
      }).publisherOrganization,
      'MICROSOFT CORPORATION'
    );
  });

  it('extends client-config with optional appControl', () => {
    const without = MachineClientConfigResponseSchema.parse({
      success: true,
      captivePortalDomains: [],
    });
    assert.equal(without.appControl, undefined);

    const withApps = MachineClientConfigResponseSchema.parse({
      success: true,
      captivePortalDomains: [],
      appControl: { approvedApplications: [] },
    });
    assert.deepEqual(withApps.appControl, { approvedApplications: [] });
  });
});
