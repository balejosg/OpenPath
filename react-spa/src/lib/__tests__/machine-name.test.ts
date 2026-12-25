import { describe, expect, it } from 'vitest';

import { formatMachineName } from '../machine-name';

describe('formatMachineName', () => {
  it('drops the internal classroom hash', () => {
    expect(formatMachineName('aula-pc09--0a1b2c3d4e5f')).toBe('aula-pc09');
  });

  it.each(['PC-09', 'pc--lab', 'pc-0a1b2c3d4e5f', 'pc--0a1b2c3d4e5f-x', '--0a1b2c3d4e5f', ''])(
    'leaves %j unchanged',
    (name) => {
      expect(formatMachineName(name)).toBe(name);
    }
  );
});
