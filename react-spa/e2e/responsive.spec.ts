/**
 * Measures every main screen at phone, tablet and desktop widths.
 *
 * Failures are soft and name the width, the screen and the element, so one run
 * lists everything that is wrong. RESPONSIVE_SCREENSHOTS=<dir> also saves one
 * screenshot per width and screen.
 */

import { expect, test, type Locator, type Page } from '@playwright/test';

import { auditScreen } from './fixtures/responsive-checks';
import {
  EVERYDAY_USERS,
  LONG_CLASSROOM_NAME,
  MACHINE_HOSTNAMES,
  mockResponsiveData,
  PENDING_DOMAIN,
  RULE_ROOTS,
  RULES_GROUP_NAME,
  LONG_COMMENT,
  UNBROKEN_NAMES,
  unbrokenRequestReads,
} from './fixtures/responsive-data';
import { ADMIN_CREDENTIALS } from './fixtures/test-utils';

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

const DISABLE_MOTION =
  '*,*::before,*::after{transition:none!important;animation-duration:0s!important;animation-delay:0s!important}';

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

async function signIn(page: Page): Promise<void> {
  await page.goto('./');
  await page.locator('input[type="email"]').fill(ADMIN_CREDENTIALS.email);
  await page.locator('input[type="password"]').fill(ADMIN_CREDENTIALS.password);
  await page.getByRole('button', { name: /^(Entrar|Sign in)$/i }).click();
  await expect(page.getByTestId('openpath-shell-main')).toBeVisible({ timeout: 15_000 });
}

/** Opens one classroom. Every visit to a classroom in this spec goes through here. */
async function openClassroom(page: Page, name: string): Promise<void> {
  await visit(page, '/classrooms');
  await press(page.getByRole('button', { name, exact: true }));
  await expect(page.getByRole('tablist', { name: /classroom detail sections/i })).toBeVisible();
}

async function openClassroomTab(page: Page, tab: string): Promise<Locator> {
  await openClassroom(page, LONG_CLASSROOM_NAME);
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

/** Touch has no hover to reveal cut text, so the row has to show all of it. */
async function expectUncutMachineRowText(panel: Locator, where: string): Promise<void> {
  const lines = [/Practical exam for the vocational training/, /Last seen:/, /Uninstall pending/];
  for (const text of lines) {
    const found = await panel.getByText(text).evaluateAll((elements) =>
      elements.map((element) => ({
        text: element.textContent,
        cutBy: element.scrollWidth - element.clientWidth,
        ellipsis: getComputedStyle(element).textOverflow === 'ellipsis',
      }))
    );
    expect.soft(found.length, `${where} lines matching ${String(text)}`).toBeGreaterThan(0);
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

for (const screen of SCREENS) {
  const { width, height, touch } = screen;
  const size = `${String(width)}x${String(height)} ${touch ? 'touch' : 'mouse'}`;

  test.describe(`Responsive layout ${size}`, () => {
    test.use({ viewport: { width, height }, hasTouch: touch, isMobile: touch });

    test(`fits and stays usable at ${size} @responsive`, async ({ page }) => {
      test.setTimeout(150_000);
      page.setDefaultTimeout(5_000);

      let pendingRequests = 0;
      const isRead = (url: string) => url.includes('/trpc/') && !url.includes('Subscription');
      page.on('request', (request) => {
        if (isRead(request.url())) pendingRequests += 1;
      });
      page.on('requestfinished', (request) => {
        if (isRead(request.url())) pendingRequests -= 1;
      });
      page.on('requestfailed', (request) => {
        if (isRead(request.url())) pendingRequests -= 1;
      });

      await page.addInitScript((css) => {
        document.addEventListener('DOMContentLoaded', () => {
          const style = document.createElement('style');
          style.textContent = css;
          document.head.appendChild(style);
        });
      }, DISABLE_MOTION);
      await mockResponsiveData(page);

      const reportedOnce = new Set<string>();

      /** Reaches a screen and measures it; a screen that cannot be reached is a failure too. */
      const check = async (name: string, open: () => Promise<Locator | undefined>) => {
        await test.step(name, async () => {
          const where = `${size} [${name}]`;
          let scope: Locator;
          try {
            scope = (await open()) ?? page.locator('body');
            await expect.poll(() => pendingRequests, { timeout: 5_000 }).toBeLessThanOrEqual(0);
          } catch (error) {
            const reason = error instanceof Error ? error.message.split('\n').slice(0, 6) : [];
            expect.soft('unreachable', `${where} screen not reached: ${reason.join(' ')}`).toBe('');
            return;
          }

          const shots = process.env.RESPONSIVE_SCREENSHOTS;
          if (shots) {
            await page.screenshot({ path: `${shots}/${String(width)}-${name}.png` });
          }

          const found = await auditScreen(page, scope, { width, touch });
          const parked = found.parked.filter((line) => !reportedOnce.has(line));
          parked.forEach((line) => reportedOnce.add(line));

          const results = {
            'sideways scroll': found.scroll,
            'controls outside the screen': found.outside,
            'controls squeezed to nothing': found.squeezed,
            'controls with opacity 0': found.invisible,
            'touch targets under 24x24': found.small,
            'hidden controls reachable by keyboard': parked,
          };
          for (const [title, lines] of Object.entries(results)) {
            expect.soft(lines.length, `${where} ${title}:\n  - ${lines.join('\n  - ')}\n`).toBe(0);
          }
        });
      };

      await page.goto('./');
      if (touch) {
        const pointer = await page.evaluate(() => ({
          noHover: matchMedia('(hover: none)').matches,
          coarse: matchMedia('(pointer: coarse)').matches,
        }));
        expect(pointer, 'touch emulation is not active').toEqual({ noHover: true, coarse: true });
      }

      await check('login', async () => {
        await loaded(page.getByRole('heading', { name: 'Sign in', exact: true }));
        return undefined;
      });
      await check('register', async () => {
        await visit(page, '/register');
        await loaded(page.getByRole('heading', { name: 'Institution registration' }));
        return undefined;
      });

      await signIn(page);

      await check('dashboard', async () => {
        await page.goto('./');
        await loaded(page.getByTestId('dashboard-classroom-rr-1'));
        await loaded(page.getByText('Responsive Group'));
        await expect(page.getByTestId('stat-value-skeleton')).toHaveCount(0);
        return undefined;
      });
      await check('classroom-list', async () => {
        await visit(page, '/classrooms');
        await loaded(page.getByRole('button', { name: LONG_CLASSROOM_NAME, exact: true }));
        await loaded(page.getByRole('button', { name: 'Room 24', exact: true }));
        return undefined;
      });
      await check('classroom-settings', async () => {
        const panel = await openClassroomTab(page, 'settings');
        await loaded(panel.getByRole('heading', { name: LONG_CLASSROOM_NAME }));
        await expect(panel.locator('#classroom-default-group')).toHaveValue('rg-long');
        return undefined;
      });
      await check('classroom-machines', async () => {
        const panel = await openClassroomTab(page, 'machines');
        await loaded(panel.getByText('pc-online'));
        await loaded(panel.getByText(/Practical exam for the vocational training/));
        await expectReadableMachineNames(panel, `${size} [classroom-machines]`);
        if (touch) await expectUncutMachineRowText(panel, `${size} [classroom-machines]`);
        // The screenshot is of the viewport: show the row with the longest label.
        await panel
          .getByText('pc-exempt', { exact: true })
          .evaluate((name) => name.scrollIntoView({ block: 'center' }));
        return undefined;
      });
      await check('classroom-machines-menu', async () => {
        const panel = await openClassroomTab(page, 'machines');
        await press(panel.getByRole('button', { name: /^More actions for/ }).last());
        const menu = page.getByRole('menu');
        // Takes clipping by any scrolling ancestor into account.
        await expect.soft(menu).toBeInViewport({ ratio: 0.99 });
        await expect.soft(menu.getByRole('menuitem')).toHaveCount(2);
        return menu;
      });
      await check('classroom-schedule', async () => {
        const panel = await openClassroomTab(page, 'schedule');
        // One weekly entry (calendar block or card) and the one-off list.
        await loaded(panel.locator('[data-testid^="schedule-"][data-testid$="rr-weekly-1"]'));
        await loaded(panel.getByText(/Maria Fernanda Gonzalez de la Torre/));
        const where = `${size} [classroom-schedule]`;
        const panelBox = await panel.boundingBox();
        const weeklyBox = await panel
          .getByRole('button', { name: 'Weekly', exact: true })
          .boundingBox();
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
        return undefined;
      });
      await check('classroom-apps', async () => {
        const panel = await openClassroomTab(page, 'apps');
        await loaded(panel.getByText('Scientific Graphing Calculator 2'));
        await loaded(panel.getByText('Robotics Programming Environment 2026'));
        // That card appears before its data: the failed computer is named once it arrives.
        await loaded(panel.getByTestId('classroom-vm-internet-card').getByText(/pc-08/));
        return undefined;
      });
      await check('groups', async () => {
        await visit(page, '/policies');
        await loaded(page.getByRole('button', { name: RULES_GROUP_NAME, exact: true }));
        return undefined;
      });
      await check('rules-flat', async () => {
        await openRules(page);
        return undefined;
      });
      await check('rules-selection', async () => {
        await openRules(page);
        for (let selected = 0; selected < 3; selected += 1) {
          await press(page.getByTitle('Select', { exact: true }).first());
        }
        // Only the bulk bar: the table behind it is measured in rules-flat.
        const bar = page.getByTitle('Cancel selection').locator('../..');
        await loaded(bar.getByText('3 selected', { exact: true }));
        return bar;
      });
      await check('rules-tree', async () => {
        await openRules(page);
        await press(page.getByTitle('Hierarchical view'));
        for (const root of RULE_ROOTS) {
          await press(page.getByRole('row').filter({ hasText: root }).first());
        }
        await loaded(page.getByText('lesson-01'));
        return undefined;
      });
      await check('users', async () => {
        await visit(page, '/users');
        await loaded(page.getByText(/maria\.fernanda\.gonzalez\.de\.la\.torre\.\d+@/));
        return undefined;
      });
      await check('requests-pending', async () => {
        await visit(page, '/domain-requests');
        await loaded(page.getByText(PENDING_DOMAIN));
        return undefined;
      });
      await check('requests-history', async () => {
        await visit(page, '/domain-requests');
        await press(page.getByRole('tab', { name: /History/ }));
        await loaded(page.getByTestId('history-row'));
        await loaded(page.getByText('media.encyclopedia-for-students.example'));
        return undefined;
      });
      await check('settings', async () => {
        await visit(page, '/settings');
        await loaded(page.getByRole('button', { name: 'Change password' }));
        return undefined;
      });
      await check('bell-panel', async () => {
        await visit(page, '/settings');
        await press(page.getByRole('button', { name: /pending (approval )?requests/i }));
        const panel = page.getByRole('dialog', { name: /pending (approval )?requests/i });
        await loaded(panel.getByText(PENDING_DOMAIN));
        return panel;
      });
      if (width < DRAWER_BREAKPOINT) {
        await check('navigation-drawer', async () => {
          await visit(page, '/settings');
          const menu = page.getByRole('button', { name: 'Open menu' });
          await loaded(page.getByTestId('openpath-shell-main'));
          if (!(await menu.isVisible())) {
            throw new Error('there is no "Open menu" button: the sidebar is not a drawer here');
          }
          await press(menu);
          const drawer = page.locator('aside').first();
          await expect(drawer.getByRole('button', { name: /Users and roles/ })).toBeInViewport();
          return drawer;
        });
      }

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
      await check('dialog-new-classroom', async () => {
        await visit(page, '/classrooms');
        await press(page.getByTestId('classrooms-new-button'));
        return groupDialog('New classroom');
      });
      await check('dialog-weekly-schedule', async () => {
        const panel = await openClassroomTab(page, 'schedule');
        await press(panel.getByRole('button', { name: 'Weekly', exact: true }));
        return groupDialog('New schedule');
      });
      await check('dialog-one-off-schedule', async () => {
        const panel = await openClassroomTab(page, 'schedule');
        await press(panel.getByRole('button', { name: 'One-off', exact: true }));
        return groupDialog('New one-off assignment');
      });
      await check('dialog-exemption', async () => {
        const panel = await openClassroomTab(page, 'machines');
        await press(panel.getByRole('button', { name: 'Exempt', exact: true }).first());
        return groupDialog('Exempt computer');
      });
      await check('dialog-approve-request', async () => {
        await visit(page, '/domain-requests');
        await press(
          page
            .getByRole('button', { name: 'Approve', exact: true })
            .filter({ visible: true })
            .first()
        );
        const approval = await dialog('Approve request');
        await loaded(approval.getByText(/interactive-simulations|khan\.example|a\.example/));
        return approval;
      });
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

for (const { width, height, touch } of SCREENS.filter((screen) => screen.width === 768)) {
  test.describe(`Groups header at ${String(width)}`, () => {
    test.use({ viewport: { width, height }, hasTouch: touch, isMobile: touch });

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
}
