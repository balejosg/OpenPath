/**
 * Measures every main screen at phone, tablet and desktop widths, as an
 * administrator (also in Spanish) and as a teacher.
 *
 * Failures are soft and name the width, the screen and the element, so one run
 * lists everything that is wrong. RESPONSIVE_SCREENSHOTS=<dir> also saves one
 * screenshot per width and screen.
 */

import { expect, test, type Locator, type Page } from '@playwright/test';

import { translateProductText } from '../src/i18n/product-i18n';
import {
  EVERYDAY_USERS,
  LONG_CLASSROOM_NAME,
  LONG_HOSTNAME,
  MACHINE_HOSTNAMES,
  mockResponsiveData,
  PENDING_DOMAIN,
  RULE_ROOTS,
  RULES_GROUP_NAME,
  LONG_COMMENT,
  UNBROKEN_NAMES,
  unbrokenRequestReads,
  emptyReads,
  TEACHER_NOW,
  TEACHER_USER,
  teacherClassInProgressReads,
  teacherReads,
} from './fixtures/responsive-data';
import { startWalk } from './fixtures/responsive-walk';
import { ADMIN_CREDENTIALS, logout } from './fixtures/test-utils';

const SCREENS = [
  { width: 360, height: 740, touch: true },
  { width: 390, height: 844, touch: true },
  { width: 768, height: 1024, touch: true },
  { width: 1024, height: 768, touch: true },
  { width: 1280, height: 800, touch: false },
];

/** Below this width the sidebar is a drawer. */
const DRAWER_BREAKPOINT = 1024;

/** From this width the weekly calendar is a grid; below it, a list of days. */
const CALENDAR_GRID_BREAKPOINT = 768;

/** What a squeezed machine name must still show, unless its full text is shorter. */
const MIN_NAME_WIDTH = 96;

type Language = 'en' | 'es';

const translator =
  (language: Language) =>
  (key: string, params?: Record<string, string | number>): string =>
    translateProductText(language, key, params);

type Translate = ReturnType<typeof translator>;

/** Matches the names that start as this text does: what follows it is data. */
const startingWith = (text: string): RegExp =>
  new RegExp(`^${text.trim().replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}`);

/** The buttons of `scope` with these names, as the primary actions of a screen. */
const buttons = (scope: Locator, ...names: string[]): Record<string, Locator> =>
  Object.fromEntries(names.map((name) => [name, scope.getByRole('button', { name, exact: true })]));

/**
 * A landmark of the screen is showing. Every screen waits for one that only it has,
 * built from the mocked data where the screen has data: otherwise another screen,
 * an empty one or a hidden one is measured and every check passes. Screens that
 * render the same rows twice (table and cards) match on whichever is displayed.
 */
const loaded = (content: Locator): Promise<void> =>
  expect(content.filter({ visible: true }).first()).toBeVisible();

/**
 * Loads the app and moves to a route the way Back/Forward does, so the spec does
 * not depend on the server answering deep links.
 */
async function visit(page: Page, path: string): Promise<void> {
  await page.goto('./');
  await loaded(page.locator('#root > *'));
  await page.evaluate((target) => {
    window.history.pushState(null, '', target);
    window.dispatchEvent(new PopStateEvent('popstate'));
  }, path);
}

/**
 * Screens are opened without pointer checks: a control that is off screen or
 * covered must not stop the screen behind it from being measured. A disabled one
 * ignores the event, so wait for it to be enabled.
 */
async function press(control: Locator): Promise<void> {
  await expect(control).toBeEnabled();
  await control.dispatchEvent('click');
}

async function signIn(page: Page, language: Language = 'en'): Promise<void> {
  await page.goto('./');
  await page.locator('input[type="email"]').fill(ADMIN_CREDENTIALS.email);
  await page.locator('input[type="password"]').fill(ADMIN_CREDENTIALS.password);
  await page
    .getByRole('button', { name: translator(language)('auth.common.signIn'), exact: true })
    .click();
  await expect(page.getByTestId('openpath-shell-main')).toBeVisible({ timeout: 15_000 });
}

/** Opens one classroom. Every visit to a classroom in this spec goes through here. */
async function openClassroom(page: Page, t: Translate, name: string): Promise<void> {
  await visit(page, '/classrooms');
  await press(page.getByRole('button', { name, exact: true }));
  await expect(page.getByRole('tablist', { name: t('classrooms.tabs.ariaLabel') })).toBeVisible();
}

async function openClassroomTab(page: Page, t: Translate, tab: string): Promise<Locator> {
  await openClassroom(page, t, LONG_CLASSROOM_NAME);
  await press(page.locator(`#classroom-detail-tab-${tab}`));
  const panel = page.locator(`#classroom-detail-panel-${tab}`);
  await expect(panel).toBeAttached();
  return panel;
}

/** The audit does not see text squeezed by its neighbours. */
async function expectReadableMachineNames(panel: Locator, where: string): Promise<void> {
  for (const hostname of MACHINE_HOSTNAMES) {
    const { shown, full } = await panel
      .getByText(hostname, { exact: true })
      .evaluate((name) => ({ shown: name.clientWidth, full: name.scrollWidth }));
    expect
      .soft(shown, `${where} width of the machine name ${hostname}`)
      .toBeGreaterThanOrEqual(Math.min(MIN_NAME_WIDTH, full));
  }
}

/**
 * Room left to each group card name, not the width of its text: a short name in
 * a wide slot is fine, while a narrow slot squeezes even a short name.
 */
async function expectReadableGroupNames(scope: Locator, where: string): Promise<void> {
  const names = await scope.locator('[role="button"] h3').evaluateAll((elements) =>
    elements.map((element) => ({
      name: element.textContent ?? '',
      width: element.clientWidth,
    }))
  );
  expect.soft(names.length, `${where}: group names to check`).toBeGreaterThan(0);
  for (const { name, width } of names) {
    expect
      .soft(width, `${where} width of the group name slot ${name}`)
      .toBeGreaterThanOrEqual(MIN_NAME_WIDTH);
  }
}

/** Touch has no hover to reveal cut text, and text may not spill out of its box. */
async function expectNothingCut(boxes: Locator, where: string): Promise<void> {
  const found = await boxes.evaluateAll((elements) =>
    elements.map((element) => ({
      text: element.textContent,
      cutBy: element.scrollWidth - element.clientWidth,
    }))
  );
  expect.soft(found.length, `${where}: boxes to check`).toBeGreaterThan(0);
  for (const { text, cutBy: by } of found) {
    expect.soft(by, `${where} "${String(text)}" is cut, px`).toBeLessThanOrEqual(0);
  }
}

/** The rows of the one-off reservations name the teacher after a full date. */
const oneOffDates = (panel: Locator): Locator =>
  panel.locator('p').filter({ hasText: /\d{4}.*Maria Fernanda/ });

/** Touch has no hover to reveal cut text, so the row has to show all of it. */
async function expectUncutMachineRowText(
  panel: Locator,
  t: Translate,
  where: string
): Promise<void> {
  const backButton = panel.page().getByRole('button', { name: t('classrooms.detail.back') });
  await expectNothingCut(backButton.locator('xpath=following-sibling::p'), `${where} header`);
  const lines = [
    LONG_HOSTNAME,
    'Practical exam for the vocational training',
    t('classrooms.machines.lastSeen', { date: '' }).trim(),
    t('classrooms.machines.removal.pending', { date: '' }).trim(),
  ];
  for (const text of lines) {
    const found = await panel.getByText(text).evaluateAll((elements) =>
      elements.map((element) => ({
        text: element.textContent,
        cutBy: element.scrollWidth - element.clientWidth,
        ellipsis: getComputedStyle(element).textOverflow === 'ellipsis',
      }))
    );
    expect.soft(found.length, `${where} lines matching ${text}`).toBeGreaterThan(0);
    for (const { text: shown, cutBy, ellipsis } of found) {
      expect.soft(cutBy, `${where} "${String(shown)}" is cut, px`).toBeLessThanOrEqual(0);
      expect.soft(ellipsis, `${where} "${String(shown)}" ends in an ellipsis`).toBe(false);
    }
  }
}

/** Each day header shows its whole name and sits on top of its column. */
async function expectAlignedDayHeaders(panel: Locator, where: string): Promise<void> {
  const columns = await panel.evaluate((root) => {
    const cells = (selector: string) =>
      Array.from(root.querySelectorAll(`${selector} > *`)).slice(1);
    const days = cells('[data-testid="weekly-calendar-days"]');
    const bodies = cells('[data-testid="weekly-calendar-scroll"] > div');
    const bounds = root.getBoundingClientRect();
    return days.map((cell, index) => {
      const box = cell.getBoundingClientRect();
      const body = bodies[index]?.getBoundingClientRect();
      const name = cell.firstElementChild?.getBoundingClientRect();
      return {
        day: cell.firstElementChild?.textContent ?? '',
        clipped:
          !name || name.left < box.left || name.right > box.right || box.right > bounds.right,
        misalignedBy: body
          ? Math.round(Math.max(Math.abs(box.left - body.left), Math.abs(box.right - body.right)))
          : -1,
      };
    });
  });

  expect.soft(columns.length, `${where} day headers found`).toBe(5);
  for (const { day, clipped, misalignedBy } of columns) {
    expect.soft(clipped, `${where} day header ${day} is clipped`).toBe(false);
    expect.soft(misalignedBy, `${where} day header ${day} off its column, px`).toBe(0);
  }
}

async function openRules(page: Page): Promise<void> {
  await visit(page, '/policies');
  await press(page.getByRole('button', { name: RULES_GROUP_NAME, exact: true }));
  await loaded(page.getByText(RULE_ROOTS[0] ?? '', { exact: true }));
}

const ADMIN_WALKS: { screen: (typeof SCREENS)[number]; language: Language }[] = [
  ...SCREENS.map((screen) => ({ screen, language: 'en' as const })),
  ...SCREENS.filter(({ width }) => width === 360 || width === 1024).map((screen) => ({
    screen,
    language: 'es' as const,
  })),
];

for (const { screen, language } of ADMIN_WALKS) {
  const { width, height, touch } = screen;
  const spanish = language === 'es' ? ' in Spanish' : '';
  const size = `${String(width)}x${String(height)} ${touch ? 'touch' : 'mouse'}${spanish}`;
  const t = translator(language);

  test.describe(`Responsive layout ${size}`, () => {
    test.use({ viewport: { width, height }, hasTouch: touch, isMobile: touch });

    test(`fits and stays usable at ${size} @responsive`, async ({ page }) => {
      test.setTimeout(150_000);
      await mockResponsiveData(page);
      await page.route('**/api/enroll/*/ticket', (route) =>
        route.fulfill({ json: { success: true, enrollmentToken: 'responsive-ticket' } })
      );
      const { check } = await startWalk(page, {
        label: size,
        shotPrefix: `${String(width)}${language === 'es' ? '-es' : ''}`,
        width,
        touch,
        language,
      });

      const button = (scope: Locator | Page, name: string): Locator =>
        scope.getByRole('button', { name, exact: true });
      const dialog = async (title: string): Promise<Locator> => {
        const open = page.getByRole('dialog', { name: title, exact: true });
        await expect(open).toBeVisible();
        return open;
      };
      /** A dialog whose group list has been filled from the mocked groups. */
      const groupDialog = async (title: string): Promise<Locator> => {
        const open = await dialog(title);
        await expect(open.locator('option', { hasText: 'exam-mode' }).first()).toBeAttached();
        return open;
      };
      /** The primary actions of a dialog: the way out and the way on. */
      const cancelAnd =
        (...keys: string[]) =>
        (scope: Locator) =>
          buttons(scope, t('common.cancel'), ...keys.map((key) => t(key)));

      await check(
        'login',
        async () => {
          await loaded(page.getByRole('heading', { name: t('auth.login.title'), exact: true }));
          return undefined;
        },
        (scope) => buttons(scope, t('auth.common.signIn'))
      );
      await check(
        'register',
        async () => {
          await visit(page, '/register');
          await loaded(page.getByRole('heading', { name: t('auth.register.title') }));
          return undefined;
        },
        (scope) => buttons(scope, t('auth.register.createAccount'))
      );

      await signIn(page, language);

      await check(
        'dashboard',
        async () => {
          await page.goto('./');
          await loaded(page.getByTestId('dashboard-classroom-rr-1'));
          await loaded(page.getByRole('region', { name: t('dashboard.overview.attention.title') }));
          return undefined;
        },
        (scope) => ({
          [t('dashboard.overview.action.openClassroom')]: scope.getByRole('button', {
            name: startingWith(t('dashboard.overview.action.openClassroom')),
          }),
          [t('dashboard.overview.action.viewComputers')]: scope.getByRole('button', {
            name: startingWith(t('dashboard.overview.action.viewComputers')),
          }),
          [t('dashboard.overview.action.review')]: scope.getByRole('button', {
            name: startingWith(t('dashboard.overview.action.review')),
          }),
        })
      );
      await check(
        'classroom-list',
        async () => {
          await visit(page, '/classrooms');
          await loaded(button(page, LONG_CLASSROOM_NAME));
          await loaded(button(page, 'Room 24'));
          return undefined;
        },
        (scope) => buttons(scope, t('classrooms.list.new'))
      );
      await check('classroom-settings', async () => {
        const panel = await openClassroomTab(page, t, 'settings');
        await loaded(panel.getByRole('heading', { name: LONG_CLASSROOM_NAME }));
        await expect(panel.locator('#classroom-default-group')).toHaveValue('rg-long');
        return undefined;
      });
      await check(
        'classroom-machines',
        async () => {
          const panel = await openClassroomTab(page, t, 'machines');
          await loaded(panel.getByText('pc-online'));
          await loaded(panel.getByText(/Practical exam for the vocational training/));
          await expectReadableMachineNames(panel, `${size} [classroom-machines]`);
          if (touch) await expectUncutMachineRowText(panel, t, `${size} [classroom-machines]`);
          // The screenshot is of the viewport: show the row with the longest label.
          await panel
            .getByText('pc-exempt', { exact: true })
            .evaluate((name) => name.scrollIntoView({ block: 'center' }));
          return undefined;
        },
        (scope) =>
          buttons(
            scope,
            t('classrooms.machines.install'),
            t('enroll.pin.generate'),
            t('classrooms.machines.exempt'),
            t('classrooms.machines.restrict')
          )
      );
      await check('classroom-machines-menu', async () => {
        const panel = await openClassroomTab(page, t, 'machines');
        await press(
          panel
            .getByRole('button', {
              name: startingWith(t('classrooms.machines.rowMenu', { hostname: '' })),
            })
            .last()
        );
        const menu = page.getByRole('menu');
        // Takes clipping by any scrolling ancestor into account.
        await expect.soft(menu).toBeInViewport({ ratio: 0.99 });
        await expect.soft(menu.getByRole('menuitem')).toHaveCount(2);
        return menu;
      });
      await check(
        'classroom-schedule',
        async () => {
          const panel = await openClassroomTab(page, t, 'schedule');
          // One weekly entry (calendar block or card) and the one-off list.
          await loaded(panel.locator('[data-testid^="schedule-"][data-testid$="rr-weekly-1"]'));
          await loaded(panel.getByText(/Maria Fernanda Gonzalez de la Torre/));
          const where = `${size} [classroom-schedule]`;
          const panelBox = await panel.boundingBox();
          const weeklyBox = await button(panel, t('classrooms.schedule.weekly')).boundingBox();
          expect.soft(panelBox, `${where} box of the schedule card`).not.toBeNull();
          expect.soft(weeklyBox, `${where} box of the "Weekly" button`).not.toBeNull();
          if (panelBox && weeklyBox) {
            expect
              .soft(
                weeklyBox.x + weeklyBox.width,
                `${where} right edge of the "Weekly" button, against its card`
              )
              .toBeLessThanOrEqual(panelBox.x + panelBox.width);
          }
          if (width >= CALENDAR_GRID_BREAKPOINT) await expectAlignedDayHeaders(panel, where);
          if (touch) await expectNothingCut(oneOffDates(panel), `${where} one-off row`);
          return undefined;
        },
        (scope) =>
          buttons(
            scope,
            t('classrooms.schedule.weekly'),
            t('classrooms.schedule.oneOff'),
            t('classrooms.schedule.new')
          )
      );
      await check(
        'classroom-apps',
        async () => {
          const panel = await openClassroomTab(page, t, 'apps');
          await loaded(panel.getByText('Scientific Graphing Calculator 2'));
          await loaded(panel.getByText('Robotics Programming Environment 2026'));
          // That card appears before its data: the failed computer is named once it arrives.
          await loaded(panel.getByTestId('classroom-vm-internet-card').getByText(/pc-08/));
          if (touch) {
            const where = `${size} [classroom-apps]`;
            await expectNothingCut(panel.getByTestId('pending-app-request'), where);
            await expectNothingCut(panel.getByTestId('allowed-app-row'), where);
          }
          return undefined;
        },
        (scope) =>
          buttons(
            scope,
            t('classroomApps.action.approve'),
            t('classroomApps.action.reject'),
            t('classroomApps.action.remove')
          )
      );
      await check(
        'groups',
        async () => {
          await visit(page, '/policies');
          await loaded(button(page, RULES_GROUP_NAME));
          await expectReadableGroupNames(page.locator('main'), `${size} [groups]`);
          return undefined;
        },
        (scope) => buttons(scope, t('groups.header.newGroup'))
      );
      await check(
        'rules-flat',
        async () => {
          await openRules(page);
          return undefined;
        },
        (scope) => ({
          ...buttons(scope.locator('section[aria-labelledby]').first(), t('common.add')),
          Import: scope.getByTitle(t('rules.manager.importTitle')),
        })
      );
      await check('rules-selection', async () => {
        await openRules(page);
        for (let selected = 0; selected < 3; selected += 1) {
          await press(page.getByTitle(t('common.select'), { exact: true }).first());
        }
        // Only the bulk bar: the table behind it is measured in rules-flat.
        const bar = page.getByTitle(t('bulkActionBar.cancelSelection')).locator('../..');
        await loaded(bar.getByText(t('bulkActionBar.selectedCount', { count: '3' })));
        return bar;
      });
      await check('rules-tree', async () => {
        await openRules(page);
        await press(page.getByTitle(t('rules.manager.hierarchicalView')));
        for (const root of RULE_ROOTS) {
          await press(page.getByRole('row').filter({ hasText: root }).first());
        }
        await loaded(page.getByText('lesson-01'));
        return undefined;
      });
      await check(
        'users',
        async () => {
          await visit(page, '/users');
          await loaded(page.getByText(/maria\.fernanda\.gonzalez\.de\.la\.torre\.\d+@/));
          return undefined;
        },
        (scope) => buttons(scope, t('users.toolbar.newUser'))
      );
      await check(
        'requests-pending',
        async () => {
          await visit(page, '/domain-requests');
          await loaded(page.getByText(PENDING_DOMAIN));
          return undefined;
        },
        // From md the rows are a table, whose actions are dense icons.
        width < CALENDAR_GRID_BREAKPOINT
          ? (scope) =>
              buttons(
                scope.getByTestId('domain-requests-mobile'),
                t('domainRequests.table.approve'),
                t('domainRequests.table.reject')
              )
          : undefined
      );
      await check(
        'requests-selection',
        async () => {
          await visit(page, '/domain-requests');
          await press(
            page
              .getByRole('checkbox', {
                name: t('domainRequests.table.selectDomain', { domain: PENDING_DOMAIN }),
              })
              .filter({ visible: true })
          );
          await loaded(button(page, t('domainRequests.bulk.approveSelected')));
          return undefined;
        },
        (scope) =>
          buttons(
            scope,
            t('domainRequests.bulk.approveSelected'),
            t('domainRequests.bulk.rejectSelected'),
            t('domainRequests.bulk.clearSelection')
          )
      );
      const openHistory = async () => {
        await visit(page, '/domain-requests');
        await press(page.getByRole('tab', { name: t('domainRequests.tabs.history') }));
        await loaded(page.getByTestId('history-row'));
        await loaded(page.getByText('media.encyclopedia-for-students.example'));
      };
      const revoke = t('domainRequests.history.revoke.aria', {
        domain: 'media.encyclopedia-for-students.example',
      });
      await check(
        'requests-history',
        async () => {
          await openHistory();
          return undefined;
        },
        (scope) =>
          buttons(
            scope,
            revoke,
            t('domainRequests.history.allow.aria', {
              domain: 'free-online-games-and-videos.example',
            })
          )
      );
      await check(
        'settings',
        async () => {
          await visit(page, '/settings');
          await loaded(button(page, t('settings.security.changePassword')));
          return undefined;
        },
        (scope) => buttons(scope, t('settings.security.changePassword'))
      );
      await check('bell-panel', async () => {
        await visit(page, '/settings');
        const title = t('header.pendingRequests.title');
        await press(page.getByRole('button', { name: startingWith(title) }));
        const panel = page.getByRole('dialog', { name: title });
        await loaded(panel.getByText(PENDING_DOMAIN));
        return panel;
      });
      if (width < DRAWER_BREAKPOINT) {
        await check('navigation-drawer', async () => {
          await visit(page, '/settings');
          const menu = button(page, t('header.openMenu'));
          await loaded(page.getByTestId('openpath-shell-main'));
          if (!(await menu.isVisible())) {
            throw new Error('there is no "Open menu" button: the sidebar is not a drawer here');
          }
          await press(menu);
          const drawer = page.locator('aside').first();
          await expect(
            drawer.getByRole('button', { name: t('sidebar.nav.users') })
          ).toBeInViewport();
          return drawer;
        });
      }

      await check(
        'dialog-new-classroom',
        async () => {
          await visit(page, '/classrooms');
          await press(page.getByTestId('classrooms-new-button'));
          return groupDialog(t('classrooms.modal.new.title'));
        },
        cancelAnd('classrooms.modal.new.create')
      );
      await check(
        'dialog-weekly-schedule',
        async () => {
          const panel = await openClassroomTab(page, t, 'schedule');
          await press(button(panel, t('classrooms.schedule.weekly')));
          return groupDialog(t('scheduleForm.titleNew'));
        },
        cancelAnd('scheduleForm.createSchedule')
      );
      await check(
        'dialog-one-off-schedule',
        async () => {
          const panel = await openClassroomTab(page, t, 'schedule');
          await press(button(panel, t('classrooms.schedule.oneOff')));
          return groupDialog(t('oneOffScheduleForm.titleNew'));
        },
        cancelAnd('oneOffScheduleForm.createAssignment')
      );
      await check(
        'dialog-exemption',
        async () => {
          const panel = await openClassroomTab(page, t, 'machines');
          await press(button(panel, t('classrooms.machines.exempt')).first());
          return groupDialog(t('classrooms.machines.exemptMachine'));
        },
        cancelAnd('classrooms.machines.createExemption')
      );
      await check(
        'dialog-approve-request',
        async () => {
          await visit(page, '/domain-requests');
          await press(
            button(page, t('domainRequests.table.approve')).filter({ visible: true }).first()
          );
          const approval = await dialog(t('domainRequests.dialogs.approveRequestTitle'));
          await loaded(approval.getByText(/interactive-simulations|khan\.example|a\.example/));
          return approval;
        },
        cancelAnd('common.confirm')
      );

      // The rest of the dialogs have the same layout with a mouse.
      if (!touch) return;

      await check(
        'dialog-edit-user',
        async () => {
          await visit(page, '/users');
          const edit = startingWith(t('users.table.editUserAriaLabel', { name: '' }));
          await press(page.getByRole('button', { name: edit }).first());
          return dialog(t('users.editModal.title'));
        },
        cancelAnd('common.saveChanges')
      );
      await check(
        'dialog-reset-password',
        async () => {
          await visit(page, '/users');
          const reset = startingWith(t('users.table.resetPasswordAriaLabel', { name: '' }));
          await press(page.getByRole('button', { name: reset }).first());
          return dialog(t('users.resetDialog.confirmTitle'));
        },
        cancelAnd('users.resetDialog.confirmLabel')
      );
      await check(
        'dialog-new-user',
        async () => {
          await visit(page, '/users');
          await press(button(page, t('users.toolbar.newUser')));
          return dialog(t('users.createModal.title'));
        },
        cancelAnd('users.createModal.createButton')
      );
      await check(
        'dialog-remove-machine',
        async () => {
          const panel = await openClassroomTab(page, t, 'machines');
          const rowMenu = startingWith(t('classrooms.machines.rowMenu', { hostname: '' }));
          await press(panel.getByRole('button', { name: rowMenu }).first());
          await press(
            page.getByRole('menuitem', { name: t('classrooms.machines.removal.remove') })
          );
          return dialog(t('classrooms.machines.removal.title'));
        },
        cancelAnd('common.confirm')
      );
      await check(
        'dialog-enroll',
        async () => {
          const panel = await openClassroomTab(page, t, 'machines');
          await press(button(panel, t('classrooms.machines.install')));
          return dialog(t('enroll.modal.title'));
        },
        // The cross in the corner has the same name and no text.
        (scope) => ({
          [t('common.close')]: button(scope, t('common.close')).filter({
            hasText: t('common.close'),
          }),
          Download: scope.getByRole('link', {
            name: t('enroll.modal.windowsInstaller.linkAction'),
          }),
        })
      );
      await check(
        'dialog-import-rules',
        async () => {
          await openRules(page);
          await press(page.getByTitle(t('rules.manager.importTitle')));
          return dialog(t('bulkImport.title'));
        },
        cancelAnd('common.import')
      );
      await check(
        'dialog-group-settings',
        async () => {
          await visit(page, '/policies');
          const settings = startingWith(t('groups.grid.settingsAria', { name: '' }));
          await press(page.getByRole('button', { name: settings }).first());
          const drawer = page
            .getByRole('dialog')
            .filter({ has: button(page, t('common.saveChanges')) });
          await expect(drawer).toBeVisible();
          return drawer;
        },
        cancelAnd('common.saveChanges', 'groups.delete.button')
      );
      await check(
        'dialog-new-group',
        async () => {
          await visit(page, '/policies');
          await press(button(page, t('groups.header.newGroup')));
          return dialog(t('groups.createModal.title'));
        },
        cancelAnd('groups.createModal.createButton')
      );
      // My groups, all groups, library. On a phone these tabs show only icons.
      const groupViews = page.locator('button[aria-pressed]');
      await check(
        'dialog-clone-group',
        async () => {
          await visit(page, '/policies');
          await press(groupViews.nth(2));
          await press(button(page, t('common.clone')).first());
          return dialog(t('groups.cloneModal.title', { name: 'Responsive Group' }));
        },
        cancelAnd('common.clone')
      );
      await check(
        'dialog-revoke-access',
        async () => {
          await openHistory();
          await press(button(page, revoke));
          return dialog(
            t('domainRequests.history.revoke.title', {
              domain: 'media.encyclopedia-for-students.example',
            })
          );
        },
        cancelAnd('domainRequests.history.revoke.action')
      );
      await check(
        'dialog-change-password',
        async () => {
          await visit(page, '/settings');
          await press(button(page, t('settings.security.changePassword')));
          return dialog(t('settings.password.title'));
        },
        cancelAnd('settings.password.title')
      );

      // Last: from here on there are no groups.
      await mockResponsiveData(page, emptyReads);
      await check(
        'groups-empty',
        async () => {
          await visit(page, '/policies');
          await press(groupViews.first());
          await loaded(button(page, t('groups.grid.createFirstGroup')));
          return undefined;
        },
        (scope) => buttons(scope, t('groups.grid.createFirstGroup'))
      );
    });
  });
}

for (const { width, height, touch } of SCREENS.filter((screen) =>
  [360, 768, 1024].includes(screen.width)
)) {
  const size = `${String(width)}x${String(height)} touch as a teacher`;
  const t = translator('en');

  test.describe(`Responsive layout ${size}`, () => {
    test.use({ viewport: { width, height }, hasTouch: touch, isMobile: touch });

    test(`fits and stays usable at ${size} @responsive`, async ({ page }) => {
      test.setTimeout(150_000);
      // In the middle of a class of the mocked week.
      await page.clock.setFixedTime(TEACHER_NOW);
      await mockResponsiveData(page, teacherReads);
      const { check } = await startWalk(page, {
        label: size,
        shotPrefix: `${String(width)}-teacher`,
        width,
        touch,
        language: 'en',
      });
      await signIn(page);
      // The app takes the role from the stored session.
      await page.evaluate(
        (user) => localStorage.setItem('openpath_user', JSON.stringify(user)),
        TEACHER_USER
      );

      const button = (scope: Locator | Page, name: string): Locator =>
        scope.getByRole('button', { name, exact: true });
      const openDashboard = async () => {
        await page.goto('./');
        await loaded(page.getByRole('heading', { name: t('teacher.dashboard.hero.greeting') }));
        await loaded(page.getByText(t('teacher.today.title')));
        await loaded(button(page, t('teacher.today.viewDetails')));
      };
      const todayActions = [
        t('teacher.today.goToClassroom'),
        t('teacher.today.viewRules'),
        t('teacher.today.viewDetails'),
      ];

      await check(
        'dashboard',
        async () => {
          await openDashboard();
          await loaded(button(page, t('teacher.today.takeControl')));
          return undefined;
        },
        (scope) =>
          buttons(
            scope,
            ...todayActions,
            t('teacher.today.takeControl'),
            t('teacher.control.releaseClassroom'),
            t('teacher.calendar.bookWeekly'),
            t('teacher.calendar.bookOneOff'),
            t('teacher.calendar.previousWeek'),
            t('teacher.calendar.today'),
            t('teacher.calendar.nextWeek')
          )
      );
      await check(
        'dialog-schedule-detail',
        async () => {
          await openDashboard();
          await press(button(page, t('teacher.today.viewDetails')));
          const detail = page.getByRole('dialog', { name: t('teacher.detail.title') });
          await expect(detail).toBeVisible();
          return detail;
        },
        (scope) =>
          buttons(
            scope,
            t('teacher.today.goToClassroom'),
            t('teacher.today.viewRules'),
            t('teacher.today.takeControl'),
            t('teacher.detail.editSchedule'),
            t('teacher.detail.deleteSchedule')
          )
      );

      // A class is in progress in one classroom; another was taken by hand.
      await mockResponsiveData(page, teacherClassInProgressReads);

      await check(
        'dashboard-class',
        async () => {
          await openDashboard();
          await loaded(button(page, t('teacher.today.freeBrowsing')));
          const name = page.getByRole('heading', {
            name: LONG_CLASSROOM_NAME,
            level: 4,
            exact: true,
          });
          expect
            .soft(await cutBy(name), `${size} [dashboard-class] classroom name cut, px`)
            .toBeLessThanOrEqual(0);
          return undefined;
        },
        (scope) => ({
          ...buttons(scope, ...todayActions, t('teacher.today.freeBrowsing')),
          'End class of a classroom': button(
            scope.getByRole('heading', { name: 'Room 02', level: 4 }).locator('../..'),
            t('teacher.activeClassrooms.endClass')
          ),
        })
      );
      await check('classroom-list', async () => {
        await visit(page, '/classrooms');
        await loaded(button(page, LONG_CLASSROOM_NAME));
        await expect(page.getByTestId('classrooms-new-button')).toHaveCount(0);
        return undefined;
      });
      await check(
        'classroom-machines',
        async () => {
          const panel = await openClassroomTab(page, t, 'machines');
          await loaded(panel.locator('#grp-rr-1-m1'));
          await expectReadableMachineNames(panel, `${size} [classroom-machines]`);
          await expectUncutMachineRowText(panel, t, `${size} [classroom-machines]`);
          return undefined;
        },
        (scope) =>
          buttons(scope, t('classrooms.machines.applyGroup'), t('classrooms.machines.restrict'))
      );
      await check(
        'classroom-machines-selection',
        async () => {
          const panel = await openClassroomTab(page, t, 'machines');
          await loaded(panel.locator('#grp-rr-1-m1'));
          await press(panel.getByRole('checkbox').first());
          await loaded(panel.locator('#bulk-exemption-group'));
          await panel
            .locator('#bulk-exemption-group')
            .evaluate((select) => select.scrollIntoView({ block: 'center' }));
          return undefined;
        },
        (scope) =>
          buttons(
            scope,
            t('classrooms.machines.applySelected', { count: 7 }),
            t('classrooms.machines.clearSelection')
          )
      );
      await check(
        'classroom-schedule',
        async () => {
          const panel = await openClassroomTab(page, t, 'schedule');
          await loaded(panel.locator('[data-testid^="schedule-"][data-testid$="rr-weekly-1"]'));
          await loaded(oneOffDates(panel).first());
          await expectNothingCut(oneOffDates(panel), `${size} [classroom-schedule] one-off row`);
          return undefined;
        },
        (scope) => buttons(scope, t('classrooms.schedule.weekly'), t('classrooms.schedule.oneOff'))
      );
      await check(
        'groups',
        async () => {
          await visit(page, '/policies');
          await loaded(button(page, RULES_GROUP_NAME));
          await expectReadableGroupNames(page.locator('main'), `${size} [groups]`);
          return undefined;
        },
        (scope) => buttons(scope, t('groups.header.newGroup'))
      );
      await check(
        'rules',
        async () => {
          await openRules(page);
          return undefined;
        },
        (scope) => ({
          ...buttons(scope.locator('section[aria-labelledby]').first(), t('common.add')),
          Import: scope.getByTitle(t('rules.manager.importTitle')),
        })
      );
    });
  });
}

test.describe('Rules on a phone', () => {
  test.use({ viewport: { width: 360, height: 740 }, hasTouch: true, isMobile: true });

  test('can read a whole rule comment @responsive', async ({ page }) => {
    await mockResponsiveData(page);
    await signIn(page);
    await openRules(page);
    const comment = page.getByText(LONG_COMMENT).first();

    await expect(comment).toBeVisible();
    expect(
      await comment.evaluate((element) => element.scrollWidth - element.clientWidth),
      'comment width cut off, px'
    ).toBeLessThanOrEqual(0);
  });
});

/** The rows of the table on the page as screen readers get them: the text of each cell, in order. */
const accessibleRows = async (page: Page): Promise<string[][]> => {
  const session = await page.context().newCDPSession(page);
  const { nodes } = await session.send('Accessibility.getFullAXTree');
  await session.detach();
  type AxNode = (typeof nodes)[number];
  const byId = new Map(nodes.map((node) => [node.nodeId, node]));
  const childrenOf = (node: AxNode): AxNode[] =>
    (node.childIds ?? []).flatMap((id) => byId.get(id) ?? []);
  const textOf = (node: AxNode): string =>
    node.role?.value === 'StaticText'
      ? String(node.name?.value)
      : childrenOf(node).map(textOf).join('');
  const cellsOf = (node: AxNode): AxNode[] =>
    childrenOf(node).flatMap((child) =>
      !child.ignored && ['cell', 'columnheader'].includes(String(child.role?.value))
        ? [child]
        : cellsOf(child)
    );

  return nodes
    .filter((node) => !node.ignored && node.role?.value === 'row')
    .map((row) => cellsOf(row).map((cell) => textOf(cell) || String(cell.name?.value ?? '')));
};

/** A screen reader names the column of a cell by its position among the cells of the row. */
const expectUnderColumn = async (page: Page, value: string, column: string): Promise<void> => {
  await expect(page.getByText(value, { exact: true }).first()).toBeVisible();
  const [header = [], ...rows] = await accessibleRows(page);
  // The tree marks its rules with an arrow; headers may be written in capitals.
  const texts = (cells: string[]) => cells.map((cell) => cell.replace('↳', ''));
  const row = rows.map(texts).find((cells) => cells.includes(value)) ?? [];

  expect(row, `cells of the row of ${value}`).toHaveLength(header.length);
  expect(header[row.indexOf(value)]?.toLowerCase(), `column of ${value}`).toBe(
    column.toLowerCase()
  );
};

test.describe('Column names on a phone', () => {
  test.use({ viewport: { width: 360, height: 740 }, hasTouch: true, isMobile: true });

  test('follow the cells of each card @responsive', async ({ page }) => {
    await mockResponsiveData(page, { 'users.list': () => EVERYDAY_USERS });
    await signIn(page);

    await openRules(page);
    await expectUnderColumn(page, 'ads.example.org', 'Value');
    await page.getByTitle('Hierarchical view').tap();
    await page.getByRole('button', { name: 'Rules of example.org' }).tap();
    await expectUnderColumn(page, 'ads.example.org', 'Domain / rule');

    await visit(page, '/users');
    await expectUnderColumn(page, EVERYDAY_USERS[0].email, 'Email');
  });
});

// Motion stays on here: a control that is still animating its visibility cannot take focus.
test.describe('Navigation drawer', () => {
  test.use({ viewport: { width: 360, height: 740 }, hasTouch: true, isMobile: true });

  test('takes focus as it opens @responsive', async ({ page }) => {
    await mockResponsiveData(page);
    await signIn(page);

    await page.getByRole('button', { name: 'Open menu' }).tap();

    await expect(page.locator('aside [aria-current="page"]')).toBeFocused();
  });
});

test.describe('The empty classroom screen on a wide touch screen', () => {
  test.use({ viewport: { width: 1280, height: 800 }, hasTouch: true, isMobile: true });

  test('offers a 44px button to create one @responsive', async ({ page }) => {
    await mockResponsiveData(page, emptyReads);
    await signIn(page);
    await visit(page, '/classrooms');
    const create = page.getByRole('button', { name: 'Create classroom', exact: true });

    expect(await boxHeight(create)).toBeGreaterThanOrEqual(44);
  });
});

test.describe('Signing out in a spec', () => {
  test('fails where there is no way to sign out @responsive', async ({ page }) => {
    await page.goto('./');
    await loaded(page.getByRole('button', { name: 'Sign in', exact: true }));

    await expect(logout(page)).rejects.toThrow(/sign out/);
  });
});

/** Font size of fields added to the page as they would be written in a component. */
const fontSizes = (page: Page): Promise<string[]> =>
  page.evaluate(() =>
    [
      '<input class="text-sm">',
      '<select class="text-xs"></select>',
      '<textarea class="text-sm"></textarea>',
      '<input class="text-xl">',
      '<input type="checkbox" class="text-sm">',
    ].map((markup) => {
      const host = document.body.appendChild(document.createElement('div'));
      host.innerHTML = markup;
      const size = getComputedStyle(host.firstElementChild as Element).fontSize;
      host.remove();
      return size;
    })
  );

const boxHeight = async (control: Locator): Promise<number> =>
  Math.round((await control.boundingBox())?.height ?? 0);

test.describe('Controls on a touch device', () => {
  // Wider than any phone: touch is told by the pointer, not by the width.
  test.use({ viewport: { width: 1024, height: 768 }, hasTouch: true, isMobile: true });

  test('uses 16px fields and 44px buttons @responsive', async ({ page }) => {
    await mockResponsiveData(page);
    await signIn(page);
    await openRules(page);
    const button = page.getByTitle('Import multiple rules');

    expect(await fontSizes(page)).toEqual(['16px', '16px', '16px', '20px', '14px']);
    expect(await boxHeight(button)).toBeGreaterThanOrEqual(44);
  });
});

const pastItsBox = (table: Locator): Promise<number> =>
  table.evaluate((element) => element.scrollWidth - (element.parentElement?.clientWidth ?? 0));

test.describe('Users with a mouse', () => {
  test.use({ viewport: { width: 1280, height: 800 } });

  test('keeps names and addresses of everyday length on one line @responsive', async ({ page }) => {
    await mockResponsiveData(page, { 'users.list': () => EVERYDAY_USERS });
    await signIn(page);
    await visit(page, '/users');

    // The longest of them is long enough to take two lines.
    const names = EVERYDAY_USERS.map(({ name }) => name).filter((name) => name.length < 20);
    for (const text of [...names, ...EVERYDAY_USERS.map(({ email }) => email)]) {
      expect(
        await boxHeight(page.getByText(text, { exact: true })),
        `lines of ${text}, px`
      ).toBeLessThanOrEqual(24);
    }
    expect(await pastItsBox(page.getByTestId('users-table')), 'table past its box, px').toBe(0);
  });

  test('fits long names and addresses in the table @responsive', async ({ page }) => {
    await mockResponsiveData(page);
    await signIn(page);
    await visit(page, '/users');
    await loaded(page.getByText(/maria\.fernanda\.gonzalez\.de\.la\.torre\.\d+@/));

    expect(await pastItsBox(page.getByTestId('users-table')), 'table past its box, px').toBe(0);
  });
});

test.describe('Controls with a mouse', () => {
  test.use({ viewport: { width: 1280, height: 800 } });

  test('keep their size @responsive', async ({ page }) => {
    await mockResponsiveData(page);
    await signIn(page);
    await openRules(page);
    const button = page.getByTitle('Import multiple rules');

    expect(await fontSizes(page)).toEqual(['14px', '12px', '14px', '20px', '14px']);
    expect(await boxHeight(button)).toBeLessThan(44);
  });

  test('show row actions on keyboard focus @responsive', async ({ page }) => {
    await mockResponsiveData(page);
    await signIn(page);
    await openRules(page);
    const edit = page.getByTestId('edit-button').first();
    const actions = edit.locator('..');
    await expect(actions).toHaveCSS('opacity', '0');

    // Tab from the control before the first row action.
    await edit.focus();
    await page.keyboard.press('Shift+Tab');
    await page.keyboard.press('Tab');

    await expect(edit).toBeFocused();
    await expect(actions).toHaveCSS('opacity', '1');
  });
});

/** Width the text of a field's placeholder lacks to be read whole. */
const placeholderCutBy = (field: Locator): Promise<number> =>
  field.evaluate((input: HTMLInputElement) => {
    const style = getComputedStyle(input);
    const context = document.createElement('canvas').getContext('2d');
    if (!context) throw new Error('no canvas');
    context.font = style.font;
    const room = input.clientWidth - parseFloat(style.paddingLeft) - parseFloat(style.paddingRight);
    return Math.ceil(context.measureText(input.placeholder).width - room);
  });

const cutBy = (text: Locator): Promise<number> =>
  text.evaluate((element) => element.scrollWidth - element.clientWidth);

for (const { width, height, touch } of SCREENS.filter((screen) => screen.width >= 768)) {
  test.describe(`Requests with unbroken names at ${String(width)}`, () => {
    test.use({ viewport: { width, height }, hasTouch: touch, isMobile: touch });

    test('keep the actions in view @responsive', async ({ page }) => {
      await mockResponsiveData(page, unbrokenRequestReads);
      await signIn(page);
      await visit(page, '/domain-requests');
      const table = page.getByTestId('domain-requests-desktop').locator('table');
      await loaded(table.getByText(UNBROKEN_NAMES.domain));

      expect(await pastItsBox(table), 'table past its box, px').toBeLessThanOrEqual(0);
      for (const name of ['Approve', 'Reject', 'Delete']) {
        await expect(table.getByTitle(name, { exact: true }).first()).toBeInViewport({ ratio: 1 });
      }
      await expect(
        table.getByText(UNBROKEN_NAMES.hostname, { exact: true }).filter({ visible: true })
      ).toHaveCount(3);

      await press(page.getByRole('tab', { name: /History/ }));
      await loaded(page.getByTestId('history-row'));
      expect(
        await page
          .getByTestId('request-history-list')
          .evaluate((list) => list.scrollWidth - list.clientWidth),
        'history past its box, px'
      ).toBeLessThanOrEqual(0);
    });
  });
}

test.describe('Requests filters on a tablet', () => {
  test.use({ viewport: { width: 768, height: 1024 }, hasTouch: true, isMobile: true });

  test('keep a usable search field @responsive', async ({ page }) => {
    await mockResponsiveData(page);
    await signIn(page);
    await visit(page, '/domain-requests');
    const search = page.locator('input[name="domain-requests-search"]');
    await loaded(page.getByText(PENDING_DOMAIN));

    const field = await search.boundingBox();
    const icon = await search.locator('..').locator('svg').boundingBox();
    if (!field || !icon) throw new Error('the search field or its icon is not shown');
    expect(field.width, 'width of the search field').toBeGreaterThanOrEqual(256);
    expect(icon.y + icon.height, 'bottom of the magnifier').toBeLessThanOrEqual(
      field.y + field.height
    );
  });
});

for (const language of ['en', 'es']) {
  test.describe(`Text on a phone in ${language}`, () => {
    test.use({
      viewport: { width: 360, height: 740 },
      hasTouch: true,
      isMobile: true,
    });

    test('shows whole placeholders @responsive', async ({ page }) => {
      await mockResponsiveData(page);
      await signIn(page);
      await page.evaluate((locale) => localStorage.setItem('openpath.locale', locale), language);

      await visit(page, '/domain-requests');
      await loaded(page.getByText(PENDING_DOMAIN));
      expect(
        await placeholderCutBy(page.locator('input[name="domain-requests-search"]')),
        'requests search, px cut'
      ).toBeLessThanOrEqual(0);

      await visit(page, '/policies');
      await loaded(page.getByRole('button', { name: RULES_GROUP_NAME, exact: true }));
      expect(
        await placeholderCutBy(page.locator('input[type="search"]')),
        'groups search, px cut'
      ).toBeLessThanOrEqual(0);

      await press(page.getByRole('button', { name: RULES_GROUP_NAME, exact: true }));
      await loaded(page.getByText(RULE_ROOTS[0] ?? '', { exact: true }));
      const addSection = page.locator('section[aria-labelledby]').first();
      const intents = addSection.getByRole('group').getByRole('button');
      for (const intent of [0, 1]) {
        await intents.nth(intent).tap();
        expect(
          await placeholderCutBy(addSection.locator('input')),
          `add-rule field, intent ${String(intent)}, px cut`
        ).toBeLessThanOrEqual(0);
      }
    });
  });
}

/** The wording of the fields whose placeholder says less, to fit a phone. */
const FIELD_NAMES = {
  en: {
    requests: 'Search by domain or computer...',
    groups: 'Search by name, description or owner…',
    addAllow: 'Add domain or URL to allow...',
    addBlock: 'Add subdomain or path to block...',
  },
  es: {
    requests: 'Buscar por dominio o equipo...',
    groups: 'Buscar por nombre, descripción o propietario…',
    addAllow: 'Añadir dominio o URL a permitir...',
    addBlock: 'Añadir subdominio o ruta a bloquear...',
  },
};

for (const language of ['en', 'es'] as const) {
  test.describe(`Field names in ${language}`, () => {
    test('are the whole wording @responsive', async ({ page }) => {
      await mockResponsiveData(page);
      await signIn(page);
      await page.evaluate((locale) => localStorage.setItem('openpath.locale', locale), language);
      const names = FIELD_NAMES[language];

      await visit(page, '/domain-requests');
      await expect(page.locator('input[name="domain-requests-search"]')).toHaveAccessibleName(
        names.requests
      );
      await expect(page.locator('input[name="domain-requests-search"]')).toHaveAttribute(
        'title',
        names.requests
      );

      await visit(page, '/policies');
      await expect(page.locator('input[type="search"]')).toHaveAttribute('title', names.groups);

      await press(page.getByRole('button', { name: RULES_GROUP_NAME, exact: true }));
      const addSection = page.locator('section[aria-labelledby]').first();
      const intents = addSection.getByRole('group').getByRole('button');
      for (const [intent, name] of [names.addAllow, names.addBlock].entries()) {
        await intents.nth(intent).click();
        await expect(addSection.locator('input')).toHaveAccessibleName(name);
        await expect(addSection.locator('input')).toHaveAttribute('title', name);
      }
    });
  });
}

for (const { width, height, touch } of SCREENS.filter(
  (screen) => screen.width === 768 || screen.width === 1280
)) {
  test.describe(`Requests columns at ${String(width)}`, () => {
    test.use({ viewport: { width, height }, hasTouch: touch, isMobile: touch });

    test('show the computer and the date where they fit @responsive', async ({ page }) => {
      await mockResponsiveData(page);
      await signIn(page);
      await visit(page, '/domain-requests');
      const table = page.getByTestId('domain-requests-desktop').locator('table');
      await loaded(table.getByText(PENDING_DOMAIN));

      for (const column of [/^Computer$/, /^Date$/]) {
        const header = table.locator('th').filter({ hasText: column });
        await expect(header).toBeAttached();
        await expect(header).toBeVisible({ visible: width === 1280 });
      }
    });
  });
}

test.describe('Long names on a phone', () => {
  test.use({ viewport: { width: 360, height: 740 }, hasTouch: true, isMobile: true });

  test('are read whole on the dashboard and the groups @responsive', async ({ page }) => {
    await mockResponsiveData(page);
    await signIn(page);

    const row = page.getByTestId('dashboard-classroom-rr-1');
    expect(await cutBy(row.getByText(LONG_CLASSROOM_NAME)), 'classroom name, px').toBe(0);
    expect((await row.getByText(LONG_CLASSROOM_NAME).boundingBox())?.width).toBeGreaterThan(96);

    await visit(page, '/policies');
    const card = page.getByRole('button', { name: 'vocational-web-development', exact: true });
    expect(await cutBy(card.getByRole('heading')), 'group name, px').toBe(0);
    expect(
      await card
        .getByText(/^Advanced Vocational/)
        .evaluate((element) => element.scrollHeight - element.clientHeight),
      'group description, px'
    ).toBeLessThanOrEqual(0);
  });
});

test.describe('Group screens on a phone', () => {
  test.use({ viewport: { width: 360, height: 740 }, hasTouch: true, isMobile: true });

  test('name the view buttons that only show an icon @responsive', async ({ page }) => {
    await mockResponsiveData(page);
    await signIn(page);
    await visit(page, '/policies');

    for (const name of [/^My groups/, /^All groups/, /^Library$/]) {
      const view = page.locator('main').getByRole('button', { name });
      await expect(view).toBeVisible();
      expect((await view.boundingBox())?.width, `${name.source}, width`).toBeLessThan(90);
    }
  });
});

test.describe('Groups header on a tablet', () => {
  test.use({ viewport: { width: 768, height: 1024 }, hasTouch: true, isMobile: true });

  test('keeps each button on one line @responsive', async ({ page }) => {
    await mockResponsiveData(page);
    await signIn(page);
    await visit(page, '/policies');

    for (const name of [/New group/, /My groups/, /All groups/]) {
      const button = page.getByRole('button', { name }).first();
      expect(await boxHeight(button), `${name.source}, height`).toBeLessThanOrEqual(48);
    }
  });
});

test.describe('Groups header beside the sidebar', () => {
  // The narrowest width with the desktop layout: the open sidebar takes a quarter of it.
  test.use({ viewport: { width: 1280, height: 800 } });

  for (const language of ['en', 'es'] as const) {
    test(`keeps each button on one line in ${language} @responsive`, async ({ page }) => {
      const t = translator(language);
      await mockResponsiveData(page);
      await page.addInitScript(
        (locale) => localStorage.setItem('openpath.locale', locale),
        language
      );
      await signIn(page, language);
      await visit(page, '/policies');

      const names = ['tabMy', 'tabAll', 'tabLibrary', 'newGroup'].map((key) =>
        t(`groups.header.${key}`)
      );
      for (const name of names) {
        const button = page.getByRole('button', { name: startingWith(name) });
        await loaded(button);
        expect(await boxHeight(button), `${name}, height`).toBeLessThanOrEqual(48);
      }
      const main = page.locator('main');
      expect(await main.evaluate((element) => element.scrollWidth - element.clientWidth)).toBe(0);
    });
  }
});
