import { and, asc, eq } from 'drizzle-orm';
import { db, userFavoriteClassrooms } from '../db/index.js';

export async function listFavoriteClassroomIds(userId: string): Promise<string[]> {
  const rows = await db
    .select({ classroomId: userFavoriteClassrooms.classroomId })
    .from(userFavoriteClassrooms)
    .where(eq(userFavoriteClassrooms.userId, userId))
    .orderBy(asc(userFavoriteClassrooms.createdAt), asc(userFavoriteClassrooms.classroomId));

  return rows.map((row) => row.classroomId);
}

export async function addFavoriteClassroom(userId: string, classroomId: string): Promise<void> {
  await db
    .insert(userFavoriteClassrooms)
    .values({ userId, classroomId })
    .onConflictDoNothing({
      target: [userFavoriteClassrooms.userId, userFavoriteClassrooms.classroomId],
    });
}

export async function removeFavoriteClassroom(userId: string, classroomId: string): Promise<void> {
  await db
    .delete(userFavoriteClassrooms)
    .where(
      and(
        eq(userFavoriteClassrooms.userId, userId),
        eq(userFavoriteClassrooms.classroomId, classroomId)
      )
    );
}
