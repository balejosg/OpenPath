import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import { loadConfig } from '../src/config-loader.js';

void describe('config loader', () => {
  void test('normalizes the legacy GitHub Pages APT repository override to the raw gh-pages origin', () => {
    const config = loadConfig({
      NODE_ENV: 'test',
      APT_REPO_URL: 'https://balejosg.github.io/openpath/apt',
    });

    assert.equal(
      config.aptRepoUrl,
      'https://raw.githubusercontent.com/balejosg/openpath/gh-pages/apt'
    );
  });

  void test('defaults the enrollment token max TTL to 24 hours', () => {
    const config = loadConfig({ NODE_ENV: 'test' });
    assert.equal(config.enrollmentTokenMaxTtlHours, 24);
  });

  void test('accepts a positive integer enrollment token max TTL override', () => {
    const config = loadConfig({ NODE_ENV: 'test', ENROLLMENT_TOKEN_MAX_TTL_HOURS: '48' });
    assert.equal(config.enrollmentTokenMaxTtlHours, 48);
  });

  void test('rejects non-positive or non-integer enrollment token max TTL overrides', () => {
    assert.throws(
      () => loadConfig({ NODE_ENV: 'test', ENROLLMENT_TOKEN_MAX_TTL_HOURS: '0' }),
      /positive integer/
    );
    assert.throws(
      () => loadConfig({ NODE_ENV: 'test', ENROLLMENT_TOKEN_MAX_TTL_HOURS: '-4' }),
      /positive integer/
    );
    assert.throws(
      () => loadConfig({ NODE_ENV: 'test', ENROLLMENT_TOKEN_MAX_TTL_HOURS: '2.5' }),
      /positive integer/
    );
    assert.throws(
      () => loadConfig({ NODE_ENV: 'test', ENROLLMENT_TOKEN_MAX_TTL_HOURS: 'soon' }),
      /positive integer/
    );
  });

  void test('requires a credential-free HTTPS PUBLIC_URL in production when configured', () => {
    assert.throws(
      () =>
        loadConfig({
          NODE_ENV: 'production',
          JWT_SECRET: 'config-loader-production-secret',
          PUBLIC_URL: 'http://internal-container:3000',
        }),
      /PUBLIC_URL must use HTTPS/u
    );
    assert.throws(
      () =>
        loadConfig({
          NODE_ENV: 'production',
          JWT_SECRET: 'config-loader-production-secret',
          PUBLIC_URL: 'https://user:password@openpath.example.test',
        }),
      /PUBLIC_URL must contain a hostname and no URL credentials/u
    );

    const config = loadConfig({
      NODE_ENV: 'production',
      JWT_SECRET: 'config-loader-production-secret',
      PUBLIC_URL: 'https://openpath.example.test/',
    });
    assert.equal(config.publicUrl, 'https://openpath.example.test/');
  });

  void test('rejects PUBLIC_URL query strings and fragments', () => {
    assert.throws(
      () =>
        loadConfig({
          NODE_ENV: 'test',
          PUBLIC_URL: 'https://openpath.example.test/base?tenant=one',
        }),
      /query string or fragment/i
    );
    assert.throws(
      () =>
        loadConfig({
          NODE_ENV: 'test',
          PUBLIC_URL: 'https://openpath.example.test/base#installer',
        }),
      /query string or fragment/i
    );
  });

  void test('requires PUBLIC_URL during production startup when offline installer is configured', () => {
    assert.throws(
      () =>
        loadConfig({
          NODE_ENV: 'production',
          JWT_SECRET: 'config-loader-production-secret',
          OPENPATH_WINDOWS_OFFLINE_TEMPLATE_DIR: '/srv/templates',
          OPENPATH_WINDOWS_OFFLINE_ARTIFACTS_DIR: '/srv/artifacts',
          OPENPATH_WINDOWS_OFFLINE_TEMPLATE_VERSION: '4.1.0',
          OPENPATH_WINDOWS_OFFLINE_TEMPLATE_COMMIT: 'a'.repeat(40),
          OPENPATH_WINDOWS_OFFLINE_TEMPLATE_SHA256: 'b'.repeat(64),
          OPENPATH_WINDOWS_OFFLINE_TEMPLATE_RELEASE_TAG: 'scripts-v4.1.0-aaaaaaa',
        }),
      /PUBLIC_URL.*required.*offline installer/i
    );
  });

  void test('leaves the brand unset unless BRAND_NAME, BRAND_LOGO_URL and BRAND_ICON_PATH are configured', () => {
    for (const env of [
      {},
      { BRAND_NAME: '  ', BRAND_LOGO_URL: '', BRAND_ICON_PATH: '' },
      { BRAND_ICON_PATH: '   ' },
    ]) {
      const config = loadConfig({ NODE_ENV: 'test', ...env });
      assert.equal(config.brandName, null);
      assert.equal(config.brandLogoUrl, null);
      assert.equal(config.brandIconPath, null);
    }
  });

  void test('accepts a root-relative brand icon path with surrounding spaces', () => {
    const config = loadConfig({
      NODE_ENV: 'test',
      BRAND_ICON_PATH: ' /brand/example.ico ',
    });
    assert.equal(config.brandIconPath, '/brand/example.ico');
  });

  void test('rejects brand icon paths that are not safe root-relative paths', () => {
    for (const icon of [
      '/',
      'https://x/y.ico',
      '//x/y.ico',
      '/\\x',
      'brand.ico',
      '/a b.ico',
      `/brand/${'a'.repeat(300)}.ico`,
      '/brand/\u0001.ico',
    ]) {
      assert.throws(
        () => loadConfig({ NODE_ENV: 'test', BRAND_ICON_PATH: icon }),
        /^Error: BRAND_ICON_PATH must be/,
        icon
      );
    }
  });

  void test('accepts a brand name with a root-relative or absolute logo', () => {
    for (const logo of ['/brand/logo.svg', 'https://cdn.example.test/logo.png']) {
      const config = loadConfig({
        NODE_ENV: 'test',
        BRAND_NAME: ' Example School ',
        BRAND_LOGO_URL: ` ${logo} `,
      });
      assert.equal(config.brandName, 'Example School');
      assert.equal(config.brandLogoUrl, logo);
    }
  });

  void test('rejects brand logos that are neither http(s) nor root-relative', () => {
    for (const logo of [
      'logo.svg',
      '//cdn.example.test/logo.svg',
      '/\\cdn.example.test',
      'javascript:alert(1)',
    ]) {
      assert.throws(
        () => loadConfig({ NODE_ENV: 'test', BRAND_LOGO_URL: logo }),
        /BRAND_LOGO_URL/,
        logo
      );
    }
  });

  void test('observes unknown machine tokens unless rejection is configured', () => {
    for (const value of [undefined, '', 'observe']) {
      const config = loadConfig({ NODE_ENV: 'test', MACHINE_UNKNOWN_TOKEN_MODE: value });
      assert.equal(config.machineUnknownTokenMode, 'observe');
    }
    assert.equal(
      loadConfig({ NODE_ENV: 'test', MACHINE_UNKNOWN_TOKEN_MODE: ' reject ' })
        .machineUnknownTokenMode,
      'reject'
    );
  });

  void test('refuses to start with an unrecognised unknown token mode', () => {
    for (const value of ['Reject', 'enforce', 'true']) {
      assert.throws(
        () => loadConfig({ NODE_ENV: 'test', MACHINE_UNKNOWN_TOKEN_MODE: value }),
        /MACHINE_UNKNOWN_TOKEN_MODE must be "observe" or "reject"/,
        value
      );
    }
  });
});
