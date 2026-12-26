/**
 * Layout checks for responsive.spec.ts.
 *
 * A "visible control" is a link, form field, button, element with a widget role
 * or a non-negative tabindex that:
 *   - has a box larger than 1x1 px (so display:none and sr-only do not count),
 *   - is not visibility:hidden, inside [inert] or inside a collapsed
 *     (zero-sized, overflow hidden) ancestor,
 *   - is not part of a fixed panel parked completely outside the screen (a closed
 *     drawer). Nobody sees those, so they are not measured; if the keyboard can
 *     still reach them, that is reported once as its own defect.
 * Opacity is deliberately not part of the definition: a control with opacity 0 is
 * still there for the layout, and check 3 reports it.
 */

import type { Locator, Page } from '@playwright/test';

export interface ScreenFindings {
  scroll: string[];
  outside: string[];
  invisible: string[];
  small: string[];
  parked: string[];
}

interface AuditOptions {
  width: number;
  touch: boolean;
}

interface RawFindings {
  scroll: [string, string][];
  outside: [string, string][];
  invisible: [string, string][];
  small: [string, string][];
  parked: [string, string][];
}

const MARK = 'data-responsive-hidden';

/** Runs inside the page, so it cannot use anything outside its own body. */
function auditDom(root: Element, { width, touch, mark }: AuditOptions & { mark: string }) {
  const CONTROLS = [
    'a[href]',
    'button',
    'input:not([type="hidden"])',
    'select',
    'textarea',
    'summary',
    '[role="button"]',
    '[role="tab"]',
    '[role="menuitem"]',
    '[role="checkbox"]',
    '[role="radio"]',
    '[role="switch"]',
    '[role="option"]',
    '[tabindex]:not([tabindex="-1"])',
  ].join(',');
  const out: RawFindings = { scroll: [], outside: [], invisible: [], small: [], parked: [] };

  const describe = (el: Element): string => {
    const tag = el.tagName.toLowerCase();
    const role = el.getAttribute('role');
    const name = (
      el.getAttribute('aria-label') ??
      el.getAttribute('title') ??
      (el.textContent.trim() ||
        (el as HTMLInputElement).labels?.[0]?.textContent.trim() ||
        el.querySelector('svg')?.getAttribute('class')?.split(' ')[1] ||
        el.getAttribute('placeholder') ||
        el.getAttribute('id') ||
        el.getAttribute('type') ||
        '')
    )
      .replace(/\s+/g, ' ')
      .slice(0, 48);
    const testId = el.closest('[data-testid]')?.getAttribute('data-testid');
    const classes = (el.getAttribute('class') ?? '').split(/\s+/).slice(0, 7).join(' ');
    return `<${tag}${role ? ` role=${role}` : ''}> "${name}"${testId ? ` [${testId}]` : ''} {${classes}}`;
  };

  // Only tab lists and command/code blocks may scroll sideways in their own box.
  const mayScrollSideways = (el: Element): boolean =>
    el.matches('[role="tablist"], pre, code') ||
    (el.children.length === 1 && el.firstElementChild?.matches('pre, code') === true);

  const scrolls = (value: string): boolean => value === 'auto' || value === 'scroll';

  const everything = [root, ...root.querySelectorAll('*')];

  const pageWidth = Math.max(
    document.documentElement.scrollWidth,
    document.body.scrollWidth,
    window.innerWidth
  );
  if (pageWidth > width + 1) {
    const culprits = [...document.body.querySelectorAll('*')]
      .filter((el) => {
        const parent = el.parentElement;
        return (
          el.getBoundingClientRect().right > width + 1 &&
          parent !== null &&
          parent.getBoundingClientRect().right <= width + 1
        );
      })
      .slice(0, 4)
      .map((el) => `${describe(el)} right=${Math.round(el.getBoundingClientRect().right)}`);
    out.scroll.push([
      `page is ${String(pageWidth)}px wide on a ${String(width)}px screen`,
      culprits.join(' | '),
    ]);
  }

  for (const el of everything) {
    if (el.scrollWidth <= el.clientWidth + 1 || el.clientWidth <= 1) continue;
    if (el === document.body || el.matches('input, textarea, select')) continue;
    if (!scrolls(getComputedStyle(el).overflowX) || mayScrollSideways(el)) continue;
    out.scroll.push([
      `${describe(el)} scrolls sideways`,
      `content ${String(el.scrollWidth)}px in ${String(el.clientWidth)}px`,
    ]);
  }

  let hidden = 0;
  for (const el of everything.filter((candidate) => candidate.matches(CONTROLS))) {
    const rect = el.getBoundingClientRect();
    const style = getComputedStyle(el);
    if (rect.width <= 1 || rect.height <= 1 || style.visibility !== 'visible') continue;
    if (el.closest('[inert]')) continue;

    let collapsed = false;
    let parked: Element | null = null;
    let opacity = 1;
    for (let node: Element | null = el; node; node = node.parentElement) {
      const nodeStyle = getComputedStyle(node);
      opacity *= Number(nodeStyle.opacity);
      if (
        node !== el &&
        nodeStyle.overflow === 'hidden' &&
        (node.clientWidth <= 1 || node.clientHeight <= 1)
      ) {
        collapsed = true;
      }
      if (nodeStyle.position === 'fixed') {
        const box = node.getBoundingClientRect();
        if (box.right <= 1 || box.left >= width - 1) parked = node;
      }
    }
    if (collapsed) continue;

    if (parked) {
      if ((el as HTMLElement).tabIndex >= 0 && !el.matches(':disabled')) {
        out.parked.push([
          `closed off-screen panel ${parked.tagName.toLowerCase()} keeps controls in the tab order`,
          describe(el),
        ]);
      }
      continue;
    }

    // Horizontal room left by the screen and by every ancestor that clips.
    let low = 0;
    let high = width;
    let clippedBy = 'the screen';
    let position = style.position;
    let onFixedPanel = position === 'fixed';
    for (let node = el.parentElement; node && position !== 'fixed'; node = node.parentElement) {
      const nodeStyle = getComputedStyle(node);
      // Absolute boxes escape the overflow of static ancestors.
      if (position === 'absolute' && nodeStyle.position === 'static') continue;
      position = nodeStyle.position;
      onFixedPanel ||= position === 'fixed';
      if (mayScrollSideways(node)) {
        low = -Infinity;
        high = Infinity;
        break;
      }
      if (nodeStyle.overflowX === 'visible' || node === document.body) continue;
      if (node === document.documentElement) continue;
      const left = node.getBoundingClientRect().left + node.clientLeft;
      const right = left + node.clientWidth;
      if (left > low || right < high) clippedBy = describe(node);
      low = Math.max(low, left);
      high = Math.min(high, right);
    }
    if (rect.left < low - 1 || rect.right > high + 1) {
      out.outside.push([
        describe(el),
        `spans x=${String(Math.round(rect.left))}..${String(Math.round(rect.right))}, ` +
          `room ${String(Math.round(low))}..${String(Math.round(high))} left by ${clippedBy}` +
          // Phones widen the layout viewport to fit an overflowing page, and fixed
          // panels follow it: they may be fine once the page stops overflowing.
          (onFixedPanel && window.innerWidth > width + 1
            ? ` (fixed panel laid out ${String(window.innerWidth)}px wide because the page overflows)`
            : ''),
      ]);
    }

    if (opacity < 0.05) {
      el.setAttribute(mark, String(hidden));
      hidden += 1;
      out.invisible.push([describe(el), 'effective opacity 0']);
    }

    if (!touch) continue;
    // Links inside a sentence are sized by the text around them.
    const inSentence =
      style.display === 'inline' &&
      [...(el.parentElement?.childNodes ?? [])].some(
        (node) => node.nodeType === Node.TEXT_NODE && node.textContent?.trim()
      );
    if (inSentence) continue;
    // A checkbox or radio is also tapped through its label.
    let target = rect;
    if (el.matches('input[type="checkbox"], input[type="radio"]')) {
      const id = el.getAttribute('id');
      const label =
        el.closest('label') ??
        (id ? document.querySelector(`label[for="${CSS.escape(id)}"]`) : null);
      const box = label?.getBoundingClientRect();
      if (box && box.width * box.height > rect.width * rect.height) target = box;
    }
    if (target.width < 23.5 || target.height < 23.5) {
      out.small.push([
        describe(el),
        `${String(Math.round(target.width))}x${String(Math.round(target.height))}px`,
      ]);
    }
  }

  return out;
}

/** One line per distinct element, with a count when rows repeat it. */
function summarize(findings: [string, string][]): string[] {
  const seen = new Map<string, { detail: string; count: number }>();
  for (const [element, detail] of findings) {
    const entry = seen.get(element);
    if (entry) entry.count += 1;
    else seen.set(element, { detail, count: 1 });
  }
  return [...seen].map(
    ([element, { detail, count }]) =>
      `${element}${count > 1 ? ` (x${String(count)})` : ''}: ${detail}`
  );
}

export async function auditScreen(
  page: Page,
  scope: Locator,
  options: AuditOptions
): Promise<ScreenFindings> {
  const raw = await scope.evaluate(auditDom, { ...options, mark: MARK });

  // With a mouse, an action revealed by hovering it is reachable: only report
  // what stays invisible under the pointer. Touch screens have no hover.
  let invisible = raw.invisible;
  if (!options.touch && invisible.length > 0) {
    const stillHidden: [string, string][] = [];
    for (const [index, finding] of invisible.entries()) {
      const control = page.locator(`[${MARK}="${String(index)}"]`);
      await control.hover({ force: true, timeout: 2000 });
      const opacity = await control.evaluate((el) => {
        let value = 1;
        for (let node: Element | null = el; node; node = node.parentElement) {
          value *= Number(getComputedStyle(node).opacity);
        }
        return value;
      });
      if (opacity < 0.05) stillHidden.push(finding);
    }
    await page.mouse.move(0, 0);
    invisible = stillHidden;
  }
  await page.evaluate((mark) => {
    document.querySelectorAll(`[${mark}]`).forEach((el) => {
      el.removeAttribute(mark);
    });
  }, MARK);

  return {
    scroll: summarize(raw.scroll),
    outside: summarize(raw.outside),
    invisible: summarize(invisible),
    small: summarize(raw.small),
    parked: summarize(raw.parked),
  };
}
