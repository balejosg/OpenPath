import { describe, expect, it } from 'vitest';
import type { ProductLocale, ProductT } from '../../i18n/product-i18n';
import { translateProductText } from '../../i18n/product-i18n';
import { formatScheduleError } from '../schedule-errors';

const makeT =
  (locale: ProductLocale): ProductT =>
  (key, params) =>
    translateProductText(locale, key, params);

const cases = [
  {
    code: 'CONFLICT',
    action: 'save',
    en: 'That time slot is already reserved',
    es: 'Ese horario ya está reservado',
  },
  {
    code: 'CONFLICT',
    action: 'delete',
    en: 'That time slot is already reserved',
    es: 'Ese horario ya está reservado',
  },
  {
    code: 'BAD_REQUEST',
    action: 'save',
    en: 'Check the day, the times and the group, and try again.',
    es: 'Revisa el día, las horas y el grupo, e inténtalo de nuevo.',
  },
  {
    code: 'FORBIDDEN',
    action: 'save',
    en: 'You do not have permission to save this schedule in this classroom with this group.',
    es: 'No tienes permiso para guardar este horario en esta aula con este grupo.',
  },
  {
    code: 'FORBIDDEN',
    action: 'delete',
    en: 'You do not have permission to delete this schedule.',
    es: 'No tienes permiso para eliminar este horario.',
  },
  {
    code: 'NOT_FOUND',
    action: 'save',
    en: 'The schedule or the classroom no longer exists. Reload the page.',
    es: 'El horario o el aula ya no existe. Recarga la página.',
  },
  {
    code: 'NOT_FOUND',
    action: 'delete',
    en: 'The schedule or the classroom no longer exists. Reload the page.',
    es: 'El horario o el aula ya no existe. Recarga la página.',
  },
  {
    code: 'BAD_REQUEST',
    action: 'delete',
    en: 'Unable to delete schedule',
    es: 'No se pudo eliminar el horario',
  },
  {
    code: 'INTERNAL_SERVER_ERROR',
    action: 'save',
    en: 'Unable to save schedule',
    es: 'No se pudo guardar el horario',
  },
  {
    code: 'INTERNAL_SERVER_ERROR',
    action: 'delete',
    en: 'Unable to delete schedule',
    es: 'No se pudo eliminar el horario',
  },
] as const;

describe('formatScheduleError', () => {
  it.each(cases)('maps $code on $action in English', ({ code, action, en }) => {
    const err = { data: { code }, message: 'technical server detail' };
    expect(formatScheduleError(err, makeT('en'), action)).toBe(en);
  });

  it.each(cases)('maps $code on $action in Spanish', ({ code, action, es }) => {
    const err = { data: { code }, message: 'technical server detail' };
    expect(formatScheduleError(err, makeT('es'), action)).toBe(es);
  });

  it.each([
    { action: 'save', en: 'Unable to save schedule', es: 'No se pudo guardar el horario' },
    { action: 'delete', en: 'Unable to delete schedule', es: 'No se pudo eliminar el horario' },
  ] as const)(
    'falls back to the general message on $action without a code',
    ({ action, en, es }) => {
      expect(formatScheduleError(new Error('technical server detail'), makeT('en'), action)).toBe(
        en
      );
      expect(formatScheduleError(new Error('technical server detail'), makeT('es'), action)).toBe(
        es
      );
    }
  );

  it.each([
    {
      code: 'NOT_FOUND',
      action: 'save',
      en: 'The schedule or the classroom no longer exists. Reload the page.',
      es: 'El horario o el aula ya no existe. Recarga la página.',
    },
    {
      code: 'FORBIDDEN',
      action: 'delete',
      en: 'You do not have permission to delete this schedule.',
      es: 'No tienes permiso para eliminar este horario.',
    },
  ] as const)('never shows the server text for $code on $action', ({ code, action, en, es }) => {
    const err = { data: { code }, message: 'Distinct server text' };
    expect(formatScheduleError(err, makeT('en'), action)).toBe(en);
    expect(formatScheduleError(err, makeT('en'), action)).not.toContain('Distinct server text');
    expect(formatScheduleError(err, makeT('es'), action)).toBe(es);
    expect(formatScheduleError(err, makeT('es'), action)).not.toContain('Distinct server text');
  });
});
