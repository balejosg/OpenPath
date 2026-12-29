/**
 * Visual Regression Tests for OpenPath
 *
 * Uses Playwright's screenshot comparison for visual consistency.
 * Run with: npx playwright test visual.spec.ts --update-snapshots to create baselines.
 */

import { test, expect, type Page } from '@playwright/test';
import { DashboardPage, GroupsPage, DomainRequestsPage } from './fixtures/page-objects';
import { mockResponsiveData } from './fixtures/responsive-data';
import { loginAsAdmin, waitForNetworkIdle } from './fixtures/test-utils';

type Read = (input: Record<string, unknown>) => unknown;

// Pinned with the fake clock so the class time in the captures does not depend on the runner timezone.
test.use({ timezoneId: 'Europe/Madrid' });

const DASHBOARD_NOW = new Date('2026-12-29T10:42:00.000Z');

async function mockDashboardReads(page: Page, empty: boolean): Promise<void> {
  const now = DASHBOARD_NOW.getTime();
  const hoursAgo = (hours: number): string => new Date(now - hours * 3_600_000).toISOString();
  const daysAgo = (days: number): string => new Date(now - days * 86_400_000).toISOString();

  const fixedClassrooms = [
    {
      id: 'fixed-library',
      name: 'Biblioteca',
      displayName: 'Biblioteca',
      defaultGroupId: 'fixed-general',
      defaultGroupDisplayName: 'General',
      activeGroup: null,
      activeGroupId: null,
      currentGroupId: 'fixed-general',
      currentGroupDisplayName: 'General',
      currentGroupSource: 'default',
      currentClass: {
        teacherName: 'Ana Ruiz',
        endsAt: new Date(now + 90 * 60_000).toISOString(),
      },
      status: 'operational',
      machineCount: 10,
      onlineMachineCount: 0,
      computerCount: 10,
      machines: [
        {
          id: 'fixed-library-m1',
          hostname: 'PC-01',
          lastSeen: '2020-12-19T12:00:00.000Z',
          status: 'offline',
        },
      ],
    },
    {
      id: 'fixed-lab',
      name: 'Laboratorio',
      displayName: 'Laboratorio',
      defaultGroupId: 'fixed-general',
      defaultGroupDisplayName: 'General',
      activeGroup: null,
      activeGroupId: null,
      currentGroupId: 'fixed-general',
      currentGroupDisplayName: 'General',
      currentGroupSource: 'default',
      status: 'operational',
      machineCount: 3,
      onlineMachineCount: 3,
      computerCount: 3,
      machines: [
        {
          id: 'fixed-lab-m1',
          hostname: 'PC-11',
          lastSeen: hoursAgo(1),
          status: 'online',
          health: {
            status: 'FAIL_OPEN',
            reasonCodes: ['fail_open_activated'],
            firewallActive: true,
            dnsResolving: true,
            reportedAt: hoursAgo(1),
          },
        },
        {
          id: 'fixed-lab-m2',
          hostname: 'PC-12',
          lastSeen: hoursAgo(1),
          status: 'online',
          health: {
            status: 'HEALTHY',
            reasonCodes: ['appcontrol_edition_not_enforced'],
            firewallActive: true,
            dnsResolving: true,
            reportedAt: hoursAgo(1),
          },
        },
        {
          id: 'fixed-lab-m3',
          hostname: 'PC-13',
          lastSeen: hoursAgo(1),
          status: 'online',
          health: null,
        },
      ],
    },
    {
      id: 'fixed-it2',
      name: 'Informática 2',
      displayName: 'Informática 2',
      defaultGroupId: null,
      defaultGroupDisplayName: null,
      activeGroup: null,
      activeGroupId: null,
      currentGroupId: null,
      currentGroupDisplayName: null,
      currentGroupSource: 'none',
      status: 'operational',
      machineCount: 2,
      onlineMachineCount: 1,
      computerCount: 2,
      machines: [],
    },
    {
      id: 'fixed-workshop',
      name: 'Taller',
      displayName: 'Taller',
      defaultGroupId: 'fixed-off',
      defaultGroupDisplayName: 'FP',
      activeGroup: null,
      activeGroupId: null,
      currentGroupId: 'fixed-off',
      currentGroupDisplayName: 'FP',
      currentGroupSource: 'schedule',
      status: 'operational',
      machineCount: 4,
      onlineMachineCount: 3,
      computerCount: 4,
      machines: [
        { id: 'fixed-workshop-m1', hostname: 'PC07', lastSeen: daysAgo(10), status: 'offline' },
        { id: 'fixed-workshop-m2', hostname: 'PC08', lastSeen: hoursAgo(1), status: 'online' },
        { id: 'fixed-workshop-m3', hostname: 'PC09', lastSeen: hoursAgo(2), status: 'online' },
        { id: 'fixed-workshop-m4', hostname: 'PC10', lastSeen: hoursAgo(3), status: 'online' },
      ],
    },
  ];

  const fixedGroups = [
    {
      id: 'fixed-general',
      name: 'General',
      displayName: 'General sites',
      enabled: true,
      status: 'Active',
      whitelistCount: 10,
      blockedSubdomainCount: 1,
      blockedPathCount: 1,
    },
    {
      id: 'fixed-off',
      name: 'FP',
      displayName: 'Vocational training',
      enabled: false,
      status: 'Inactive',
      whitelistCount: 5,
      blockedSubdomainCount: 0,
      blockedPathCount: 0,
    },
  ];

  const fixedAppRequests = [
    {
      id: 'fixed-app-request',
      classroomId: 'fixed-library',
      publisherName: 'O=School',
      publisherOrganization: 'School Foundation',
      productName: 'Math Lab',
      displayName: 'Math Lab 2026',
      sampleBinary: 'math-lab.exe',
      reason: 'Needed for class',
      clientVersion: '1.0.0',
      status: 'pending',
      requestCount: 1,
      machineHostnames: ['PC-01'],
      createdAt: hoursAgo(2),
      updatedAt: hoursAgo(2),
      resolvedAt: null,
      resolvedBy: null,
      resolutionNote: null,
      interpreterWarning: false,
    },
  ];

  const reads: Record<string, Read> = empty
    ? {
        'classrooms.list': () => [],
        'groups.list': () => [],
        'requests.stats': () => ({ total: 0, pending: 0, approved: 0, rejected: 0 }),
        'classrooms.listAppRequests': () => [],
        'requests.list': () => [],
      }
    : {
        'classrooms.list': () => fixedClassrooms,
        'groups.list': () => fixedGroups,
        'requests.stats': () => ({ total: 7, pending: 3, approved: 2, rejected: 2 }),
        'classrooms.listAppRequests': () => fixedAppRequests,
        'requests.list': () => [],
      };

  await mockResponsiveData(page, reads);
}

async function hideLastCheck(page: Page): Promise<void> {
  await page.evaluate(() => {
    for (const element of document.querySelectorAll('main *')) {
      if (element.childElementCount > 0) continue;
      const text = element.textContent?.trim() ?? '';
      if (text.startsWith('Last check:') || text.startsWith('Última comprobación:')) {
        (element as HTMLElement).style.display = 'none';
      }
    }
  });
}

async function loadMockedDashboard(page: Page, empty: boolean): Promise<void> {
  await mockDashboardReads(page, empty);
  await page.reload();
  await waitForNetworkIdle(page);
  if (empty) {
    await expect(page.getByTestId('dashboard-system-status')).toHaveText(
      /^(No alerts|Sin avisos)$/
    );
    await expect(
      page.getByText(/No classrooms configured\.|No hay aulas configuradas\./)
    ).toBeVisible();
  } else {
    await expect(page.getByTestId('dashboard-system-status')).toHaveText(/^6 (alerts|avisos)$/);
    await expect(page.getByTestId('dashboard-classroom-fixed-library')).toBeVisible();
  }
  await hideLastCheck(page);
}

test.describe('Visual Regression - Login Page', () => {
  test('login page desktop @visual', async ({ page }) => {
    await page.setViewportSize({ width: 1280, height: 720 });
    await page.goto('./');
    await page.waitForLoadState('networkidle');

    // Wait for any animations to complete
    await page.waitForTimeout(500);

    await expect(page).toHaveScreenshot('login-desktop.png', {
      maxDiffPixelRatio: 0.01,
      animations: 'disabled',
    });
  });

  test('login page mobile @visual', async ({ page }) => {
    await page.setViewportSize({ width: 375, height: 667 });
    await page.goto('./');
    await page.waitForLoadState('networkidle');
    await page.waitForTimeout(500);

    await expect(page).toHaveScreenshot('login-mobile.png', {
      maxDiffPixelRatio: 0.03,
      animations: 'disabled',
    });
  });

  test('login page tablet @visual', async ({ page }) => {
    await page.setViewportSize({ width: 768, height: 1024 });
    await page.goto('./');
    await page.waitForLoadState('networkidle');
    await page.waitForTimeout(500);

    await expect(page).toHaveScreenshot('login-tablet.png', {
      maxDiffPixelRatio: 0.01,
      animations: 'disabled',
    });
  });

  test('login page with error state @visual', async ({ page }) => {
    await page.setViewportSize({ width: 1280, height: 720 });
    await page.goto('./');
    await page.waitForLoadState('networkidle');

    // Trigger error state
    await page.locator('input[type="email"]').fill('invalid@test.com');
    await page.locator('input[type="password"]').fill('wrongpassword');
    await page.getByRole('button', { name: /Entrar|Sign in/i }).click();

    // Wait for error to appear
    await page
      .getByText(/Credenciales|Invalid credentials|Error|inválid|connection error/i)
      .waitFor({ state: 'visible', timeout: 5000 })
      .catch(() => {});
    await page.waitForTimeout(500);

    await expect(page).toHaveScreenshot('login-error-state.png', {
      maxDiffPixelRatio: 0.02,
      animations: 'disabled',
    });
  });
});

test.describe('Visual Regression - Register Page', () => {
  test('register page desktop @visual', async ({ page }) => {
    await page.setViewportSize({ width: 1280, height: 720 });
    await page.goto('./');
    await page.waitForLoadState('networkidle');

    // Navigate to register
    await page.getByRole('button', { name: /Crear cuenta|Create account/i }).click();
    await page.waitForTimeout(500);

    await expect(page).toHaveScreenshot('register-desktop.png', {
      maxDiffPixelRatio: 0.03,
      animations: 'disabled',
    });
  });

  test('register page mobile @visual', async ({ page }) => {
    await page.setViewportSize({ width: 375, height: 667 });
    await page.goto('./');
    await page.getByRole('button', { name: /Crear cuenta|Create account/i }).click();
    await page.waitForTimeout(500);

    await expect(page).toHaveScreenshot('register-mobile.png', {
      maxDiffPixelRatio: 0.04,
      animations: 'disabled',
    });
  });
});

test.describe('Visual Regression - Dashboard', () => {
  test.beforeEach(async ({ page }) => {
    await loginAsAdmin(page);
    await waitForNetworkIdle(page);
  });

  test('dashboard desktop @visual', async ({ page }) => {
    await page.setViewportSize({ width: 1280, height: 720 });
    await page.clock.setFixedTime(DASHBOARD_NOW);
    await loadMockedDashboard(page, false);
    await page.waitForTimeout(300);

    await expect(page).toHaveScreenshot('dashboard-desktop.png', {
      maxDiffPixelRatio: 0.01,
      animations: 'disabled',
      fullPage: true,
    });
  });

  test('dashboard mobile @visual', async ({ page }) => {
    await page.setViewportSize({ width: 375, height: 667 });
    await page.clock.setFixedTime(DASHBOARD_NOW);
    await loadMockedDashboard(page, false);
    await page.waitForTimeout(300);

    await expect(page).toHaveScreenshot('dashboard-mobile.png', {
      maxDiffPixelRatio: 0.01,
      animations: 'disabled',
      fullPage: true,
    });
  });

  test('dashboard empty state @visual', async ({ page }) => {
    await page.setViewportSize({ width: 1280, height: 720 });
    await page.clock.setFixedTime(DASHBOARD_NOW);
    await loadMockedDashboard(page, true);
    await page.waitForTimeout(300);

    await expect(page).toHaveScreenshot('dashboard-empty.png', {
      maxDiffPixelRatio: 0.01,
      animations: 'disabled',
    });
  });
});

test.describe('Visual Regression - Groups Page', () => {
  test.beforeEach(async ({ page }) => {
    await loginAsAdmin(page);
  });

  test('groups list desktop @visual', async ({ page }) => {
    await page.setViewportSize({ width: 1280, height: 720 });
    await new GroupsPage(page).goto();
    await waitForNetworkIdle(page);
    await page.waitForTimeout(500);

    await expect(page).toHaveScreenshot('groups-list-desktop.png', {
      maxDiffPixelRatio: 0.04,
      animations: 'disabled',
    });
  });

  test('groups list mobile @visual', async ({ page }) => {
    await page.setViewportSize({ width: 375, height: 667 });
    await new GroupsPage(page).goto();
    await waitForNetworkIdle(page);
    await page.waitForTimeout(500);

    await expect(page).toHaveScreenshot('groups-list-mobile.png', {
      maxDiffPixelRatio: 0.1,
      animations: 'disabled',
    });
  });
});

test.describe('Visual Regression - Domain Requests', () => {
  test.beforeEach(async ({ page }) => {
    await loginAsAdmin(page);
  });

  test('requests page desktop @visual', async ({ page }) => {
    await page.setViewportSize({ width: 1280, height: 720 });
    await new DomainRequestsPage(page).goto();
    await waitForNetworkIdle(page);
    await page.waitForTimeout(500);

    await expect(page).toHaveScreenshot('requests-desktop.png', {
      maxDiffPixelRatio: 0.04,
      animations: 'disabled',
    });
  });
});

test.describe('Visual Regression - Dark Mode', () => {
  test('login page dark mode @visual @dark', async ({ page }) => {
    // Enable dark mode via media preference
    await page.emulateMedia({ colorScheme: 'dark' });

    await page.setViewportSize({ width: 1280, height: 720 });
    await page.goto('./');
    await page.waitForLoadState('networkidle');
    await page.waitForTimeout(500);

    await expect(page).toHaveScreenshot('login-dark-mode.png', {
      maxDiffPixelRatio: 0.01,
      animations: 'disabled',
    });
  });

  test('dashboard dark mode @visual @dark', async ({ page }) => {
    await page.emulateMedia({ colorScheme: 'dark' });

    await loginAsAdmin(page);
    await page.setViewportSize({ width: 1280, height: 720 });
    await page.clock.setFixedTime(DASHBOARD_NOW);
    await loadMockedDashboard(page, false);
    await page.waitForTimeout(300);

    await expect(page).toHaveScreenshot('dashboard-dark-mode.png', {
      maxDiffPixelRatio: 0.01,
      animations: 'disabled',
      fullPage: true,
    });
  });
});
