import type { GroupVisibility } from '@openpath/shared';
import type { trpc } from '../lib/trpc';

type GroupsListOutput = Awaited<ReturnType<typeof trpc.groups.list.query>>;
export type AllowedGroup = GroupsListOutput[number];

type LibraryListOutput = Awaited<ReturnType<typeof trpc.groups.libraryList.query>>;
export type LibraryGroup = LibraryListOutput[number];

export type GroupsActiveView = 'my' | 'all' | 'library';

export interface GroupCardViewModel {
  id: string;
  name: string;
  displayName: string;
  description: string;
  domainCount: number;
  status: 'Active' | 'Inactive';
  visibility: GroupVisibility;
  isOwn: boolean;
  ownerName: string | null;
}
