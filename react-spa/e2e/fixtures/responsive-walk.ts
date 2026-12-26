/**
 * One walk over the app for responsive.spec.ts: a single session that opens one
 * screen after another and measures each of them. Failures are soft and name the
 * walk, the screen and the element.
 */

import { expect, test, type Locator, type Page } from '@playwright/test';

import { auditScreen } from './responsive-checks';

/** What a primary action must measure on a touch device. */
const MIN_ACTION_HEIGHT = 44;

const DISABLE_MOTION =
  '*,*::before,*::after{transition:none!important;animation-duration:0s!important;animation-delay:0s!important}';

/** The primary actions of a screen, by the name a failure reports them with. */
export type PrimaryActions = (scope: Locator) => Record<string, Locator>;

export interface Walk {
  /**
   * Reaches a screen and measures it; a screen that cannot be reached is a
   * failure too, and so is a listed action that is not on it.
   */
  check: (
    name: string,
    open: () => Promise<Locator | undefined>,
    actions?: PrimaryActions
  ) => Promise<void>;
}

async function expectTallActions(actions: Record<string, Locator>, where: string): Promise<void> {
  for (const [name, action] of Object.entries(actions)) {
    const shown = action.filter({ visible: true });
    const heights = await shown.evaluateAll((elements) =>
      elements.map((element) => Math.round(element.getBoundingClientRect().height))
    );
    expect.soft(heights.length, `${where} primary action "${name}" not found`).toBeGreaterThan(0);
    expect
      .soft(
        heights.filter((height) => height < MIN_ACTION_HEIGHT),
        `${where} primary action "${name}" is lower than ${String(MIN_ACTION_HEIGHT)}px`
      )
      .toEqual([]);
  }
}

export async function startWalk(
  page: Page,
  options: {
    /** Names the walk in failures. */
    label: string;
    /** Starts the name of every screenshot. */
    shotPrefix: string;
    width: number;
    touch: boolean;
    language: 'en' | 'es';
  }
): Promise<Walk> {
  const { label, shotPrefix, width, touch, language } = options;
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

  await page.addInitScript(
    ({ css, locale }) => {
      localStorage.setItem('openpath.locale', locale);
      document.addEventListener('DOMContentLoaded', () => {
        const style = document.createElement('style');
        style.textContent = css;
        document.head.appendChild(style);
      });
    },
    { css: DISABLE_MOTION, locale: language }
  );

  await page.goto('./');
  if (touch) {
    const pointer = await page.evaluate(() => ({
      noHover: matchMedia('(hover: none)').matches,
      coarse: matchMedia('(pointer: coarse)').matches,
    }));
    expect(pointer, 'touch emulation is not active').toEqual({ noHover: true, coarse: true });
  }

  const reportedOnce = new Set<string>();

  return {
    check: async (name, open, actions) => {
      await test.step(name, async () => {
        const where = `${label} [${name}]`;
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
          await page.screenshot({ path: `${shots}/${shotPrefix}-${name}.png` });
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

        if (touch && actions) await expectTallActions(actions(scope), where);
      });
    },
  };
}
