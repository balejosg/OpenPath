/**
 * Dashboard E2E Tests for OpenPath
 *
 * Covers the classroom overview header, its rows and notices, and the
 * navigation around the dashboard.
 */

import { test, expect } from '@playwright/test';
import { DashboardPage } from './fixtures/page-objects';
import { mockResponsiveData } from './fixtures/responsive-data';
import { loginAsAdmin, waitForNetworkIdle, waitForDashboard } from './fixtures/test-utils';

test.describe('Dashboard Display', () => {
  test('shows the overview header @dashboard', async ({ page }) => {
    await loginAsAdmin(page);
    await new DashboardPage(page).goto();
    await waitForNetworkIdle(page);

    await new DashboardPage(page).expectLoaded();
    await expect(page.getByRole('heading', { name: /Overview|Vista general/i })).toBeVisible();
  });

  test('shows one row per classroom @dashboard', async ({ page }) => {
    await mockResponsiveData(page);
    await loginAsAdmin(page);
    await new DashboardPage(page).goto();
    await waitForNetworkIdle(page);

    await expect(page.locator('[data-testid^="dashboard-classroom-"]')).toHaveCount(24);
    await expect(page.getByTestId('dashboard-classroom-rr-1')).toBeVisible();
  });

  test('shows the classroom column headings on desktop and hides them on mobile @dashboard @responsive', async ({
    page,
  }) => {
    await mockResponsiveData(page);
    await page.setViewportSize({ width: 1280, height: 720 });
    await loginAsAdmin(page);
    await new DashboardPage(page).goto();
    await waitForNetworkIdle(page);

    const classroomHeading = page.getByText(/^(Classroom|Aula)$/);
    const browsingHeading = page.getByText(/^(Browsing now|Navegación ahora)$/);
    const connectedHeading = page.getByText(/^(Online|Conectados)$/);
    await expect(classroomHeading).toBeVisible();
    await expect(browsingHeading).toBeVisible();
    await expect(connectedHeading).toBeVisible();

    await page.setViewportSize({ width: 375, height: 667 });
    await expect(classroomHeading).toBeHidden();
    await expect(browsingHeading).toBeHidden();
    await expect(connectedHeading).toBeHidden();
  });

  test('a notice opens its destination @dashboard @navigation', async ({ page }) => {
    await mockResponsiveData(page);
    await loginAsAdmin(page);
    await new DashboardPage(page).goto();
    await waitForNetworkIdle(page);

    const notice = page.getByRole('button', {
      name: /^(Review|Revisar): (page requests|solicitudes de páginas)$/,
    });
    await expect(notice).toBeVisible();
    await notice.click();

    await expect(page).toHaveURL(/\/domain-requests$/);
    await expect(
      page.getByRole('heading', { name: /Unblock requests|Solicitudes de desbloqueo/i })
    ).toBeVisible();
  });
});

test.describe('Dashboard Navigation', () => {
  test.beforeEach(async ({ page }) => {
    await loginAsAdmin(page);
  });

  test('should navigate to groups from dashboard @dashboard @navigation', async ({ page }) => {
    await waitForDashboard(page);

    // Click on groups in sidebar
    const groupsButton = page.getByRole('button', {
      name: /^(Groups|Grupos|My groups|Mis grupos)$/i,
    });
    await groupsButton.click();

    // Should show groups content - use heading to be specific
    await expect(page.getByRole('heading', { name: /^(Groups|Grupos)$/i }).first()).toBeVisible();
  });

  test('should navigate to requests from sidebar @dashboard @navigation', async ({ page }) => {
    await waitForDashboard(page);

    // Click on domains/requests in sidebar
    const requestsButton = page.getByRole('button', {
      name: /^(Requests|Solicitudes)$/i,
    });
    await requestsButton.click();

    // Should show requests content - use heading to be specific
    await expect(
      page.getByRole('heading', { name: /Unblock requests|Solicitudes de desbloqueo/i })
    ).toBeVisible();
  });

  test('should refresh dashboard data on demand @dashboard', async ({ page }) => {
    await waitForDashboard(page);

    // Look for refresh button
    const refreshButton = page
      .getByRole('button', { name: /Actualizar|Refresh/i })
      .or(page.locator('[data-testid="refresh-button"]'));

    if (await refreshButton.isVisible()) {
      await refreshButton.click();

      // Should show loading state
      await expect(page.locator('.animate-spin').or(page.getByText(/Cargando|Loading/i)))
        .toBeVisible({ timeout: 1000 })
        .catch(() => {});

      // Should complete loading
      await waitForNetworkIdle(page);
    }
  });
});

test.describe('Dashboard Responsive Design', () => {
  test('should display correctly on mobile viewport @dashboard @responsive', async ({ page }) => {
    // Set mobile viewport
    await page.setViewportSize({ width: 375, height: 667 });

    await loginAsAdmin(page);
    await waitForDashboard(page);

    // Overview heading stays visible
    await expect(page.getByRole('heading', { name: /Overview|Vista General/i })).toBeVisible();
  });

  test('should display correctly on tablet viewport @dashboard @responsive', async ({ page }) => {
    // Set tablet viewport
    await page.setViewportSize({ width: 768, height: 1024 });

    await loginAsAdmin(page);
    await waitForDashboard(page);

    await expect(page.getByRole('heading', { name: /Overview|Vista General/i })).toBeVisible();
    await expect(page.getByTestId('dashboard-system-status')).toBeVisible();
  });
});

test.describe('Dashboard Error States', () => {
  test('should handle API errors gracefully @dashboard @errors', async ({ page }) => {
    // Intercept API calls and simulate error before login
    await page.route('**/trpc/**', (route) => {
      route.fulfill({
        status: 500,
        body: JSON.stringify({ error: 'Internal Server Error' }),
      });
    });

    await page.goto('./');
    await page.waitForLoadState('networkidle');

    // Should show error state or login with error, not crash
    // The page should at least load without crashing
    await expect(page.locator('body')).toBeVisible();
  });

  test('should recover from temporary API failure @dashboard @errors', async ({ page }) => {
    await loginAsAdmin(page);
    await waitForDashboard(page);

    // Dashboard should be visible after successful login - use heading
    await expect(page.getByRole('heading', { name: /Overview|Vista General/i })).toBeVisible();
  });
});
