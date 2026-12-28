import type { ProductT } from '../i18n/product-i18n';
import { resolveTrpcErrorMessage } from './error-utils';

export type ScheduleErrorAction = 'save' | 'delete';

export function formatScheduleError(
  err: unknown,
  t: ProductT,
  action: ScheduleErrorAction
): string {
  return resolveTrpcErrorMessage(err, {
    conflict: t('classroomSchedules.error.conflictSlot'),
    badRequest: action === 'save' ? t('classroomSchedules.error.invalid') : undefined,
    forbidden:
      action === 'save'
        ? t('classroomSchedules.error.saveForbidden')
        : t('classroomSchedules.error.deleteForbidden'),
    notFound: t('classroomSchedules.error.notFound'),
    fallback:
      action === 'save'
        ? t('classroomSchedules.error.unableToSave')
        : t('classroomSchedules.error.unableToDelete'),
  });
}
