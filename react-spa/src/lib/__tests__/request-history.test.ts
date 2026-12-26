import { describe, expect, it } from 'vitest';
import { translateProductText, type ProductT } from '../../i18n/product-i18n';
import {
  buildHistoryRows,
  filterHistoryRows,
  getAccessBlockCause,
  getAccessLabel,
  getBroaderRules,
  getCurrentDuration,
  getRequestIds,
  getRuleDependents,
  toChunks,
} from '../request-history';
import { formatRuleExpiryTime } from '../rules';
import { access, randomHost, request } from './request-history.fixtures';

const t: ProductT = (key, params) => translateProductText('en', key, params);

describe('buildHistoryRows', () => {
  it('makes one row per domain and group, represented by the latest decision', () => {
    const domain = randomHost();
    const old = request({ domain, resolvedAt: '2026-03-01T10:00:00.000Z' });
    const latest = request({
      domain,
      status: 'rejected',
      resolvedAt: '2026-03-05T10:00:00.000Z',
    });
    const otherGroup = request({
      domain,
      groupId: 'group-2',
      resolvedAt: '2026-03-03T10:00:00.000Z',
    });
    const pending = request({ domain, status: 'pending', resolvedAt: null });

    const rows = buildHistoryRows([old, otherGroup, latest, pending]);

    expect(rows.map((row) => [row.groupId, row.latest.id])).toEqual([
      ['group-1', latest.id],
      ['group-2', otherGroup.id],
    ]);
    expect(getRequestIds(rows)).toEqual([old.id, latest.id, otherGroup.id]);
  });

  it('dates a decision without resolvedAt by its last update', () => {
    const resolved = request({ resolvedAt: '2026-03-02T10:00:00.000Z' });
    const undated = request({ resolvedAt: null, updatedAt: '2026-03-09T10:00:00.000Z' });

    expect(buildHistoryRows([resolved, undated])[0]?.latest.id).toBe(undated.id);
  });
});

describe('filterHistoryRows', () => {
  const open = request({ access: access('allowed') });
  const closed = request({ access: access('none'), machineHostname: 'pc-07--0a1b2c3d4e5f' });
  const blocked = request({ access: access('blocked', ['x.example']) });
  const unknown = request();
  const rows = buildHistoryRows([open, closed, blocked, unknown]);
  const ids = (filtered: typeof rows) => filtered.map((row) => row.latest.id).sort();

  it('counts blocked as without access and leaves unknown rows out of both', () => {
    expect(ids(filterHistoryRows(rows, '', 'with-access'))).toEqual([open.id]);
    expect(ids(filterHistoryRows(rows, '', 'without-access'))).toEqual(
      [closed.id, blocked.id].sort()
    );
    expect(filterHistoryRows(rows, '', 'all')).toHaveLength(4);
  });

  it('searches by domain and by computer name', () => {
    expect(ids(filterHistoryRows(rows, `  ${open.domain.toUpperCase()} `, 'all'))).toEqual([
      open.id,
    ]);
    expect(ids(filterHistoryRows(rows, 'pc-07', 'all'))).toEqual([closed.id]);
  });
});

describe('getAccessLabel', () => {
  it('words every state of the access', () => {
    const later = new Date();
    later.setHours(11, 25, 0, 0);
    const midnight = new Date();
    midnight.setHours(24, 0, 0, 0);

    expect(getAccessLabel(access('allowed'), t)).toBe('Allowed');
    expect(getAccessLabel(access('allowed', [], { untilClassEnds: true }), t)).toBe(
      'Allowed until class ends'
    );
    expect(getAccessLabel(access('allowed', [], { expiresAt: later.toISOString() }), t)).toBe(
      `Allowed until ${formatRuleExpiryTime(later.toISOString())}`
    );
    expect(getAccessLabel(access('allowed', [], { expiresAt: midnight.toISOString() }), t)).toBe(
      'Allowed today only'
    );
    expect(getAccessLabel(access('blocked', ['*.a.example']), t)).toBe(
      'Blocked by rule *.a.example'
    );
    expect(getAccessLabel(access('none'), t)).toBe('No access');
  });
});

describe('rules behind an access', () => {
  it('tells broader rules from rules for the domain itself', () => {
    const root = randomHost();
    const host = `mail.${root}`;

    expect(getBroaderRules([host, `*.${host}`], host)).toEqual([]);
    expect(getBroaderRules([`*.${root}`, host], host)).toEqual([`*.${root}`]);
  });

  it('lists the other open domains of the same group that rely on a rule', () => {
    const rule = 'shared.example';
    const rows = buildHistoryRows([
      request({ domain: 'a.shared.example', access: access('allowed', [rule]) }),
      request({ domain: 'b.shared.example', access: access('allowed', [rule]) }),
      request({ domain: 'c.shared.example', access: access('none') }),
      request({
        domain: 'd.shared.example',
        groupId: 'group-2',
        access: access('allowed', [rule]),
      }),
    ]);
    const row = rows.find((candidate) => candidate.domain === 'a.shared.example');

    expect(row && getRuleDependents(rows, row, [rule])).toEqual(['b.shared.example']);
  });

  it('gives the approve dialog a block cause only while blocked', () => {
    expect(getAccessBlockCause(access('blocked', ['x.example']))).toEqual({
      kind: 'blocked_by_rule',
      matchedRule: 'x.example',
    });
    expect(getAccessBlockCause(access('none'))).toBeUndefined();
    expect(getAccessBlockCause(undefined)).toBeUndefined();
  });

  it('preselects the duration in force', () => {
    const midnight = new Date();
    midnight.setHours(24, 0, 0, 0);

    expect(getCurrentDuration(access('allowed'), true)).toBe('permanent');
    expect(getCurrentDuration(access('allowed', [], { untilClassEnds: true }), true)).toBe('class');
    expect(
      getCurrentDuration(access('allowed', [], { expiresAt: midnight.toISOString() }), false)
    ).toBe('end_of_day');
    expect(
      getCurrentDuration(access('allowed', [], { expiresAt: '2026-03-01T11:25:00.000Z' }), false)
    ).toBe('1h');
  });
});

describe('toChunks', () => {
  it('splits keeping the order', () => {
    expect(toChunks([1, 2, 3, 4, 5], 2)).toEqual([[1, 2], [3, 4], [5]]);
    expect(toChunks([], 2)).toEqual([]);
  });
});
