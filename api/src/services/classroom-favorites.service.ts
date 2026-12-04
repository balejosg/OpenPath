import * as favoritesStorage from '../lib/classroom-favorites-storage.js';
import { ensureUserCanAccessClassroom } from './classroom-access.service.js';
import type { ClassroomResult, ClassroomUser } from './classroom-service-shared.js';

export interface FavoriteClassroomsResult {
  classroomIds: string[];
}

export async function listFavoriteClassrooms(
  user: ClassroomUser
): Promise<FavoriteClassroomsResult> {
  return { classroomIds: await favoritesStorage.listFavoriteClassroomIds(user.sub) };
}

/**
 * Marks or unmarks a classroom as a favorite of the calling user. Marking requires
 * view access to the classroom; unmarking is always allowed so a user can clean up
 * a favorite for a classroom they no longer reach.
 */
export async function setFavoriteClassroom(
  user: ClassroomUser,
  input: { classroomId: string; favorite: boolean }
): Promise<ClassroomResult<FavoriteClassroomsResult>> {
  if (input.favorite) {
    const access = await ensureUserCanAccessClassroom(user, input.classroomId);
    if (!access.ok) {
      return { ok: false, error: access.error };
    }
    await favoritesStorage.addFavoriteClassroom(user.sub, input.classroomId);
  } else {
    await favoritesStorage.removeFavoriteClassroom(user.sub, input.classroomId);
  }

  return { ok: true, data: await listFavoriteClassrooms(user) };
}
