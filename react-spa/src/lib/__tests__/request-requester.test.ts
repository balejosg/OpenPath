import { describe, expect, it } from 'vitest';
import type { ProductT } from '../../i18n/product-i18n';
import { getRequestRequesterName } from '../request-requester';

const t = ((key: string) => key) as ProductT;

describe('getRequestRequesterName', () => {
  it('shows the computer name without the internal classroom suffix', () => {
    expect(
      getRequestRequesterName(
        { requesterEmail: 'anonymous', machineHostname: 'aula-pc07--0a1b2c3d4e5f' },
        t
      )
    ).toBe('aula-pc07');
  });

  it('keeps a computer name that has no classroom suffix', () => {
    expect(
      getRequestRequesterName({ requesterEmail: 'anonymous', machineHostname: 'lab--pc-07' }, t)
    ).toBe('lab--pc-07');
  });

  it('shows who asked when the request did not come from a computer', () => {
    expect(
      getRequestRequesterName({ requesterEmail: 'ana@example.com', machineHostname: null }, t)
    ).toBe('ana@example.com');
  });

  it.each(['anonymous', '', null])(
    'says the computer is unknown for an old request without one (requester %j)',
    (requesterEmail) => {
      expect(getRequestRequesterName({ requesterEmail, machineHostname: null }, t)).toBe(
        'domainRequests.machine.unknown'
      );
    }
  );
});
