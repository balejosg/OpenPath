/**
 * Layout checks for responsive.spec.ts.
 *
 * A "visible control" is a link, form field, button, element with a widget role
 * or a non-negative tabindex that:
 *   - is rendered (not display:none or visibility:hidden) and not inside [inert],
 *   - is not for screen readers only (the sr-only pattern: an absolute, clipped
 *     1x1 px box),
 *   - is not inside an ancestor collapsed in height (zero-high, overflow hidden),
 *     which is how a closed section looks,
 *   - is not part of a fixed panel parked completely outside the screen (a closed
 *     drawer). Nobody sees those, so they are not measured; if the keyboard can
 *     still reach them, that is reported once as its own defect.
 * Opacity is deliberately not part of the definition: a control with opacity 0 is
 * still there for the layout, and check 3 reports it. A visible control left 1 px
 * or less wide or high, or inside a box squeezed to zero width, is reported as
 * squeezed to nothing.
 *
 * Only a tab list or a command/code block that really scrolls (computed
 * overflow-x auto or scroll) may hold content wider than itself; the box that
 * scrolls must still be on screen.
 */

import type { Locator, Page } from '@playwright/test';

export interface ScreenFindings {
  scroll: string[];
  outside: string[];
  squeezed: string[];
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
  squeezed: [string, string][];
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
  const out: RawFindings = {
    scroll: [],
    outside: [],
    squeezed: [],
    invisible: [],
    small: [],
    parked: [],
  };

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

  const scrolls = (value: string): boolean => value === 'auto' || value === 'scroll';
  const clips = (value: string): boolean => value === 'hidden' || value === 'clip';

  // Only tab lists and command/code blocks may scroll sideways in their own box.
  const mayScrollSideways = (el: Element): boolean =>
    scrolls(getComputedStyle(el).overflowX) &&
    (el.matches('[role="tablist"], pre, code') ||
      (el.children.length === 1 && el.firstElementChild?.matches('pre, code') === true));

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
    if (!el.checkVisibility() || style.visibility !== 'visible') continue;
    if (el.closest('[inert]')) continue;

    let screenReaderOnly = false;
    let collapsed = false;
    let squeezedBy: Element | null = null;
    let parked: Element | null = null;
    let opacity = 1;
    for (let node: Element | null = el; node; node = node.parentElement) {
      const nodeStyle = getComputedStyle(node);
      opacity *= Number(nodeStyle.opacity);
      const box = node.getBoundingClientRect();
      if (
        nodeStyle.position === 'absolute' &&
        box.width <= 1 &&
        box.height <= 1 &&
        clips(nodeStyle.overflowX) &&
        (nodeStyle.clip !== 'auto' || nodeStyle.clipPath !== 'none')
      ) {
        screenReaderOnly = true;
      }
      if (node !== el && clips(nodeStyle.overflowY) && node.clientHeight <= 1) collapsed = true;
      if (node !== el && clips(nodeStyle.overflowX) && node.clientWidth <= 1) squeezedBy ??= node;
      if (nodeStyle.position === 'fixed' && (box.right <= 1 || box.left >= width - 1)) {
        parked = node;
      }
    }
    if (screenReaderOnly || collapsed) continue;

    if (parked) {
      if ((el as HTMLElement).tabIndex >= 0 && !el.matches(':disabled')) {
        out.parked.push([
          `closed off-screen panel ${parked.tagName.toLowerCase()} keeps controls in the tab order`,
          describe(el),
        ]);
      }
      continue;
    }

    if (rect.width <= 1 || rect.height <= 1 || squeezedBy) {
      out.squeezed.push([
        describe(el),
        `${String(Math.round(rect.width))}x${String(Math.round(rect.height))}px` +
          (squeezedBy ? ` inside zero-width ${describe(squeezedBy)}` : ''),
      ]);
      continue;
    }

    // Horizontal room left by every ancestor that clips, and then by the screen.
    // Past an allowed sideways scroller, what has to fit is the scroller itself.
    let measured = rect;
    let subject = '';
    let low = -Infinity;
    let high = Infinity;
    // Who sets each limit, so the message names what really clips.
    let lowBy = 'the screen';
    let highBy = 'the screen';
    const overflows = (): boolean => measured.left < low - 1 || measured.right > high + 1;
    let position = style.position;
    let onFixedPanel = position === 'fixed';
    for (let node = el.parentElement; node && position !== 'fixed'; node = node.parentElement) {
      const nodeStyle = getComputedStyle(node);
      // Absolute boxes escape the overflow of static ancestors.
      if (position === 'absolute' && nodeStyle.position === 'static') continue;
      position = nodeStyle.position;
      onFixedPanel ||= position === 'fixed';
      if (mayScrollSideways(node)) {
        // Clipped before reaching the scroller: scrolling it does not help.
        if (overflows()) break;
        measured = node.getBoundingClientRect();
        subject = 'its sideways scroller ';
        low = -Infinity;
        high = Infinity;
        lowBy = 'the screen';
        highBy = 'the screen';
        continue;
      }
      if (nodeStyle.overflowX === 'visible' || node === document.body) continue;
      if (node === document.documentElement) continue;
      const left = node.getBoundingClientRect().left + node.clientLeft;
      const right = left + node.clientWidth;
      if (left > low) {
        low = left;
        lowBy = describe(node);
      }
      if (right < high) {
        high = right;
        highBy = describe(node);
      }
    }
    if (low < 0) {
      low = 0;
      lowBy = 'the screen';
    }
    if (high > width) {
      high = width;
      highBy = 'the screen';
    }
    if (overflows()) {
      const clippedBy = measured.right > high + 1 ? highBy : lowBy;
      out.outside.push([
        describe(el),
        `${subject}spans x=${String(Math.round(measured.left))}..${String(Math.round(measured.right))}, ` +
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
      try {
        await control.hover({ force: true, timeout: 2000 });
      } catch {
        // A control the pointer cannot reach stays hidden; the other screens go on.
        stillHidden.push(finding);
        continue;
      }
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
    squeezed: summarize(raw.squeezed),
    invisible: summarize(invisible),
    small: summarize(raw.small),
    parked: summarize(raw.parked),
  };
}
