import { expect, test, type Locator, type Page, type Route } from '@playwright/test';

import { loginAsAdmin, waitForNetworkIdle } from './fixtures/test-utils';

const classrooms = Array.from({ length: 24 }, (_, index) => ({
  id: `layout-room-${index + 1}`,
  name: `Layout Room ${String(index + 1).padStart(2, '0')}`,
  displayName: `Layout Room ${String(index + 1).padStart(2, '0')}`,
  defaultGroupId: 'layout-group',
  defaultGroupDisplayName: 'Layout Group',
  activeGroup: null,
  activeGroupId: null,
  currentGroupId: 'layout-group',
  currentGroupDisplayName: 'Layout Group',
  currentGroupSource: 'default',
  status: index % 5 === 0 ? 'degraded' : 'operational',
  machineCount: 8,
  onlineMachineCount: 6,
  computerCount: 8,
  machines: Array.from({ length: 8 }, (_, machineIndex) => ({
    id: `layout-room-${index + 1}-machine-${machineIndex + 1}`,
    hostname: `layout-${index + 1}-${machineIndex + 1}`,
    lastSeen: '2026-05-21T08:00:00.000Z',
    status: machineIndex < 6 ? 'online' : 'offline',
  })),
}));

const schedules = Array.from({ length: 10 }, (_, index) => ({
  id: `layout-schedule-${index + 1}`,
  classroomId: 'layout-room-1',
  dayOfWeek: (index % 5) + 1,
  startTime: `${String(8 + (index % 8)).padStart(2, '0')}:00`,
  endTime: `${String(9 + (index % 8)).padStart(2, '0')}:00`,
  groupId: 'layout-group',
  groupDisplayName: 'Layout Group',
  teacherId: 'layout-teacher',
  teacherName: 'Layout Teacher',
  recurrence: 'weekly',
  createdAt: '2026-05-21T08:00:00.000Z',
  isMine: true,
  canEdit: true,
}));

const layoutGroup = {
  id: 'layout-group',
  name: 'layout-group',
  displayName: 'Layout Group',
  enabled: true,
};

function setJson(entry: unknown, value: unknown): unknown {
  if (!entry || typeof entry !== 'object') return entry;
  const e = entry as { result?: { data?: unknown } };
  if (!e.result || typeof e.result !== 'object') return entry;
  const result = e.result as { data?: unknown };
  if (result.data && typeof result.data === 'object' && 'json' in result.data) {
    (result.data as { json?: unknown }).json = value;
  } else {
    result.data = value;
  }
  return entry;
}

function patchTrpcEntry(entry: unknown, procedure: string): unknown {
  switch (procedure) {
    case 'classrooms.list':
      return setJson(entry, classrooms);
    case 'classrooms.listExemptions':
      return setJson(entry, []);
    case 'groups.list':
      return setJson(entry, [layoutGroup]);
    case 'schedules.getByClassroom':
      return setJson(entry, { schedules, oneOffSchedules: [] });
    default:
      return entry;
  }
}

async function patchClassroomsLayoutData(route: Route): Promise<void> {
  const url = new URL(route.request().url());
  const marker = '/trpc/';
  const markerIndex = url.pathname.indexOf(marker);
  if (markerIndex < 0) {
    await route.continue();
    return;
  }

  const proceduresPart = url.pathname.slice(markerIndex + marker.length);
  const procedures = proceduresPart.split(',').filter(Boolean);

  const response = await route.fetch();
  const contentType = response.headers()['content-type'] || '';
  if (!contentType.includes('application/json')) {
    await route.fulfill({ response });
    return;
  }

  const originalBody: unknown = await response.json();
  const patchedBody = Array.isArray(originalBody)
    ? originalBody.map((entry, index) => patchTrpcEntry(entry, procedures[index] ?? proceduresPart))
    : patchTrpcEntry(originalBody, proceduresPart);

  await route.fulfill({ response, json: patchedBody });
}

async function installClassroomsLayoutPatch(page: Page): Promise<void> {
  await page.route(/\/trpc(\/|$)/, patchClassroomsLayoutData);
}

async function navigateToClassrooms(page: Page): Promise<void> {
  const menuButton = page.getByRole('button', { name: /Abrir menú|Open menu/i });
  if (await menuButton.isVisible({ timeout: 500 }).catch(() => false)) {
    const sidebar = page.locator('aside').first();
    const sidebarClosed = await sidebar
      .evaluate((el) => el.className.includes('-translate-x-full'))
      .catch(() => false);
    if (sidebarClosed) {
      await menuButton.click();
      await expect(sidebar).not.toHaveClass(/-translate-x-full/);
    }
  }

  await page.getByRole('button', { name: /Classrooms|Aulas/i }).click();
  await waitForNetworkIdle(page).catch(() => {});
  await expect(classroomCard(page, 'Layout Room 01')).toBeVisible();
}

function classroomCard(page: Page, name: string): Locator {
  return page.getByRole('button', { name, exact: true });
}

const backBar = (page: Page) => page.getByRole('button', { name: /^(Classrooms|Aulas)$/ }).last();
const tabList = (page: Page) => page.getByRole('tablist', { name: /classroom detail sections/i });
const detailHeading = (page: Page, name: string) =>
  page.getByRole('heading', { name, level: 2, exact: true });

/** Below `xl` either the window or `main` scrolls; positions are read from both. */
async function scrollPosition(page: Page): Promise<number> {
  return page.evaluate(() => {
    const main = document.querySelector('[data-testid="openpath-shell-main"]');
    return window.scrollY + (main?.scrollTop ?? 0);
  });
}

async function expectListScreen(page: Page): Promise<void> {
  await expect(page).toHaveURL(/\/classrooms$/);
  await expect(classroomCard(page, 'Layout Room 01')).toBeVisible();
  await expect(tabList(page)).toBeHidden();
}

async function expectDetailScreen(page: Page, id: string, name: string): Promise<void> {
  await expect(page).toHaveURL(new RegExp(`/classrooms/${id}$`));
  await expect(backBar(page)).toBeVisible();
  await expect(detailHeading(page, name)).toBeVisible();
  await expect(classroomCard(page, 'Layout Room 01')).toBeHidden();
}

async function getClassroomListScrollArea(page: Page): Promise<Locator> {
  const roomOne = page.locator('h3').filter({ hasText: 'Layout Room 01' });
  await expect(roomOne).toBeVisible();
  return page.locator('div.custom-scrollbar').filter({ hasText: 'Layout Room 01' }).first();
}

test.describe('Classrooms split-view layout', () => {
  test.beforeEach(async ({ page }) => {
    await installClassroomsLayoutPatch(page);
    await loginAsAdmin(page);
  });

  test.afterEach(async ({ page }) => {
    // Requests still in flight would fail their route when the page closes.
    await page.unrouteAll({ behavior: 'ignoreErrors' });
  });

  test('keeps desktop scrolling inside the split-view panes', async ({ page }) => {
    await page.setViewportSize({ width: 1280, height: 800 });
    await navigateToClassrooms(page);

    const documentScroll = await page.evaluate(() => ({
      scrollHeight: document.documentElement.scrollHeight,
      clientHeight: document.documentElement.clientHeight,
      bodyScrollHeight: document.body.scrollHeight,
      bodyClientHeight: document.body.clientHeight,
    }));
    expect(documentScroll.scrollHeight).toBeLessThanOrEqual(documentScroll.clientHeight + 2);
    expect(documentScroll.bodyScrollHeight).toBeLessThanOrEqual(
      documentScroll.bodyClientHeight + 2
    );

    const mainScroll = await page.getByTestId('openpath-shell-main').evaluate((main) => ({
      scrollHeight: main.scrollHeight,
      clientHeight: main.clientHeight,
      overflowY: window.getComputedStyle(main).overflowY,
    }));
    expect(mainScroll.overflowY).toBe('hidden');
    expect(mainScroll.scrollHeight).toBeLessThanOrEqual(mainScroll.clientHeight + 2);

    const listScrollArea = await getClassroomListScrollArea(page);
    const listMetrics = await listScrollArea.evaluate((list) => ({
      scrollHeight: list.scrollHeight,
      clientHeight: list.clientHeight,
      before: list.scrollTop,
    }));
    expect(listMetrics.scrollHeight).toBeGreaterThan(listMetrics.clientHeight + 100);

    await listScrollArea.evaluate((list) => {
      list.scrollTop = list.scrollHeight;
    });
    await expect(page.getByText('Layout Room 24', { exact: true })).toBeVisible();

    const scrolledTop = await listScrollArea.evaluate((list) => list.scrollTop);
    expect(scrolledTop).toBeGreaterThan(listMetrics.before);
    await expect(page.getByRole('heading', { name: 'Layout Room 01', level: 2 })).toBeVisible();

    await page.getByRole('tab', { name: /Schedule/i }).click();
    await expect(page.getByRole('tabpanel', { name: /Schedule/i })).toBeVisible();
    await expect(page.getByText('Classroom schedule')).toBeVisible();
    await expect(page.getByText('layout-group').first()).toBeVisible();

    const schedulePanelBox = await page.locator('#classroom-detail-panel-schedule').boundingBox();
    const calendarBox = await page.getByText('Classroom schedule').boundingBox();
    expect(schedulePanelBox).not.toBeNull();
    expect(calendarBox).not.toBeNull();
    expect(calendarBox!.y).toBeGreaterThanOrEqual(schedulePanelBox!.y);
    expect(calendarBox!.y).toBeLessThan(800);

    // The hour grid must scroll inside the panel instead of being clipped by it.
    const calendarScroll = page.getByTestId('weekly-calendar-scroll');
    const scrollBox = await calendarScroll.boundingBox();
    expect(scrollBox).not.toBeNull();
    expect(scrollBox!.y + scrollBox!.height).toBeLessThanOrEqual(
      schedulePanelBox!.y + schedulePanelBox!.height + 2
    );
    const calendarMetrics = await calendarScroll.evaluate((el) => ({
      scrollHeight: el.scrollHeight,
      clientHeight: el.clientHeight,
    }));
    expect(calendarMetrics.scrollHeight).toBeGreaterThan(calendarMetrics.clientHeight);
    await calendarScroll.evaluate((el) => {
      el.scrollTop = el.scrollHeight;
    });
    await expect(page.getByText('20:00', { exact: true })).toBeInViewport();

    const monthLabel = page.getByTestId('weekly-calendar-month-label');
    const currentWeekLabel = await monthLabel.textContent();
    const todayButton = page.getByRole('button', { name: 'Today', exact: true });
    await expect(todayButton).toBeDisabled();
    for (let i = 0; i < 6; i += 1) {
      await page.getByRole('button', { name: 'Next week' }).click();
    }
    await expect(todayButton).toBeEnabled();
    await expect(monthLabel).not.toHaveText(currentWeekLabel ?? '');
    await todayButton.click();
    await expect(monthLabel).toHaveText(currentWeekLabel ?? '');
  });

  test('shows the list and the detail as two screens on a phone', async ({ page }) => {
    await page.setViewportSize({ width: 390, height: 844 });
    await navigateToClassrooms(page);
    await expectListScreen(page);

    // The list takes the height of the page instead of scrolling in a box of its own.
    const listScrollArea = await getClassroomListScrollArea(page);
    const listMetrics = await listScrollArea.evaluate((list) => ({
      scrollHeight: list.scrollHeight,
      clientHeight: list.clientHeight,
    }));
    expect(listMetrics.scrollHeight).toBeLessThanOrEqual(listMetrics.clientHeight + 2);

    await classroomCard(page, 'Layout Room 10').scrollIntoViewIfNeeded();
    const listPosition = await scrollPosition(page);
    expect(listPosition).toBeGreaterThan(100);
    await classroomCard(page, 'Layout Room 10').click();

    await expectDetailScreen(page, 'layout-room-10', 'Layout Room 10');
    await expect(backBar(page)).toBeFocused();
    await expect(backBar(page)).toBeInViewport();
    expect(await scrollPosition(page)).toBe(0);

    await page.getByRole('tab', { name: /Schedule/i }).click();
    const schedulePanel = page.locator('#classroom-detail-panel-schedule');
    await expect(schedulePanel).toBeVisible();
    await expect(page.getByText('Classroom schedule')).toBeVisible();
    await expect(backBar(page)).toBeVisible();

    const tabBox = await page.getByRole('tab', { name: /Schedule/i }).boundingBox();
    const panelBox = await schedulePanel.boundingBox();
    expect(tabBox).not.toBeNull();
    expect(panelBox).not.toBeNull();
    expect(tabBox!.y + tabBox!.height).toBeLessThanOrEqual(panelBox!.y + 4);

    await backBar(page).click();

    await expectListScreen(page);
    await expect(classroomCard(page, 'Layout Room 10')).toBeFocused();
    expect(await scrollPosition(page)).toBe(listPosition);
  });

  test('keeps compact layouts usable when the classroom list is long', async ({ page }) => {
    for (const width of [760, 900]) {
      await page.setViewportSize({ width, height: 800 });
      await navigateToClassrooms(page);
      await expectListScreen(page);

      await classroomCard(page, 'Layout Room 24').click();
      await expectDetailScreen(page, 'layout-room-24', 'Layout Room 24');

      const tabListBox = await tabList(page).boundingBox();
      expect(tabListBox).not.toBeNull();
      expect(tabListBox!.y).toBeLessThan(760);

      const tabListOverflow = await tabList(page).evaluate((list) => ({
        overflowX: window.getComputedStyle(list).overflowX,
        overflowY: window.getComputedStyle(list).overflowY,
        scrollHeight: list.scrollHeight,
        clientHeight: list.clientHeight,
      }));
      expect(tabListOverflow.overflowX).toBe('auto');
      expect(tabListOverflow.overflowY).toBe('hidden');
      expect(tabListOverflow.scrollHeight).toBeLessThanOrEqual(tabListOverflow.clientHeight + 2);

      await backBar(page).click();
      await expectListScreen(page);
    }
  });

  test('moves between the list and the detail with Back and Forward', async ({ page }) => {
    // Short enough for the detail to scroll.
    await page.setViewportSize({ width: 768, height: 600 });
    await navigateToClassrooms(page);
    await classroomCard(page, 'Layout Room 20').scrollIntoViewIfNeeded();
    const listPosition = await scrollPosition(page);
    await classroomCard(page, 'Layout Room 20').click();
    await expectDetailScreen(page, 'layout-room-20', 'Layout Room 20');

    await page.goBack();

    await expectListScreen(page);
    await expect(classroomCard(page, 'Layout Room 20')).toBeFocused();
    await expect.poll(() => scrollPosition(page)).toBe(listPosition);

    await page.goForward();

    await expectDetailScreen(page, 'layout-room-20', 'Layout Room 20');
    await expect(backBar(page)).toBeFocused();
    await expect(backBar(page)).toBeInViewport();

    // The bar leaves the entry with the list already on screen, at its scroll position.
    await backBar(page).click();
    await expectListScreen(page);
    await page.goForward();

    await expectDetailScreen(page, 'layout-room-20', 'Layout Room 20');
    await expect.poll(() => scrollPosition(page)).toBe(0);
  });

  test('keeps the detail after a reload, and its bar returns to the list', async ({ page }) => {
    await page.setViewportSize({ width: 390, height: 844 });
    await navigateToClassrooms(page);
    await classroomCard(page, 'Layout Room 03').click();
    await expectDetailScreen(page, 'layout-room-3', 'Layout Room 03');
    const historyLength = await page.evaluate(() => window.history.length);

    await page.reload();

    await expectDetailScreen(page, 'layout-room-3', 'Layout Room 03');
    await backBar(page).click();
    await expectListScreen(page);
    // Going back keeps the entry ahead; replacing it would have left the list twice.
    await page.goForward();
    await expectDetailScreen(page, 'layout-room-3', 'Layout Room 03');
    expect(await page.evaluate(() => window.history.length)).toBe(historyLength);
  });

  test('closes the dialog of the classroom when the browser goes back', async ({ page }) => {
    await page.setViewportSize({ width: 390, height: 844 });
    await navigateToClassrooms(page);
    await classroomCard(page, 'Layout Room 03').click();
    await expectDetailScreen(page, 'layout-room-3', 'Layout Room 03');
    await page.getByRole('tab', { name: /Schedule/i }).click();
    await page.getByRole('button', { name: /^(Weekly|Semanal)$/ }).click();
    await expect(page.getByRole('dialog')).toBeVisible();

    await page.goBack();

    await expectListScreen(page);
    await expect(page.getByRole('dialog')).toHaveCount(0);
    await expect(classroomCard(page, 'Layout Room 03')).toBeFocused();
  });

  test('ends on the list for a classroom that does not exist', async ({ page }) => {
    for (const width of [390, 1280]) {
      await page.setViewportSize({ width, height: 800 });
      await page.goto('./classrooms/no-such-room');

      await expect(page).toHaveURL(/\/classrooms$/);
      await expect(classroomCard(page, 'Layout Room 01')).toBeVisible();
      await expect(page.getByRole('alert')).toHaveCount(0);
      await expect(tabList(page)).toBeVisible({ visible: width >= 1280 });
    }
  });
});
