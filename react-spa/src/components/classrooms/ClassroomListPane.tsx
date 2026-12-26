import React from 'react';
import { Plus, Search, Laptop, AlertCircle, Loader2, Star, Lock } from 'lucide-react';

import type { Classroom } from '../../types';
import {
  GroupLabel,
  inferGroupSource,
  resolveGroupLike,
  type GroupLike,
} from '../groups/GroupLabel';
import { useT } from '../../i18n/product-i18n';
import { cn } from '../../lib/utils';

interface ClassroomListPaneProps {
  admin: boolean;
  searchQuery: string;
  onSearchChange: (value: string) => void;
  onOpenNewModal: () => void;
  isInitialLoading: boolean;
  loadError: string | null;
  filteredClassrooms: Classroom[];
  selectedClassroomId: string | null;
  onSelectClassroom: (id: string) => void;
  isFavoriteClassroom: (id: string) => boolean;
  onToggleFavoriteClassroom: (id: string) => void;
  groupById: ReadonlyMap<string, GroupLike>;
  onRetry: () => void;
  /** Below `xl` the list is a screen of its own; this hides it while the detail shows. */
  hiddenBelowXl?: boolean;
}

const ClassroomListPane: React.FC<ClassroomListPaneProps> = ({
  admin,
  searchQuery,
  onSearchChange,
  onOpenNewModal,
  isInitialLoading,
  loadError,
  filteredClassrooms,
  selectedClassroomId,
  onSelectClassroom,
  isFavoriteClassroom,
  onToggleFavoriteClassroom,
  groupById,
  onRetry,
  hiddenBelowXl = false,
}) => {
  const t = useT();
  return (
    <div
      className={cn(
        'w-full min-h-0 shrink-0 flex-col gap-4 xl:w-80 xl:min-h-0',
        hiddenBelowXl ? 'hidden xl:flex' : 'flex'
      )}
    >
      <div className="flex justify-between items-center px-1">
        <h2 data-classroom-list-heading tabIndex={-1} className="text-lg font-bold text-slate-800">
          {t('classrooms.list.title')}
        </h2>
        {admin && (
          <button
            onClick={onOpenNewModal}
            className="bg-blue-600 hover:bg-blue-700 text-white px-3 py-1.5 rounded-lg text-sm flex items-center gap-2 transition-colors shadow-sm font-medium touch:min-h-11"
            data-testid="classrooms-new-button"
          >
            <Plus size={16} /> {t('classrooms.list.new')}
          </button>
        )}
      </div>

      <div className="relative">
        <Search size={16} className="absolute left-3 top-3 text-slate-400" />
        <input
          type="text"
          data-classroom-search
          placeholder={t('classrooms.list.searchPlaceholder')}
          value={searchQuery}
          onChange={(e) => onSearchChange(e.target.value)}
          className="w-full bg-white border border-slate-200 rounded-lg py-2.5 pl-9 pr-4 text-sm text-slate-900 focus:border-blue-500 focus:ring-1 focus:ring-blue-500 outline-none shadow-sm transition-all"
        />
      </div>

      <div className="min-h-0 flex-1 space-y-3 custom-scrollbar xl:overflow-y-auto xl:pr-2">
        {isInitialLoading ? (
          <div className="flex items-center justify-center py-12">
            <Loader2 className="w-6 h-6 animate-spin text-slate-400" />
            <span className="ml-2 text-slate-500 text-sm">{t('classrooms.list.loading')}</span>
          </div>
        ) : loadError ? (
          <div className="text-center py-8">
            <AlertCircle className="w-6 h-6 text-red-400 mx-auto" />
            <span className="text-red-500 text-sm mt-2 block">{loadError}</span>
            <button
              onClick={onRetry}
              className="text-blue-600 hover:text-blue-800 text-sm mt-2 touch:min-h-8"
            >
              {t('common.retry')}
            </button>
          </div>
        ) : filteredClassrooms.length === 0 ? (
          <div className="text-center py-8 text-slate-500 text-sm">
            {t('classrooms.list.empty')}
          </div>
        ) : (
          filteredClassrooms.map((room) => {
            const inferredSource = inferGroupSource({
              currentGroupSource: room.currentGroupSource ?? null,
              activeGroupId: room.activeGroup,
              currentGroupId: room.currentGroupId,
              defaultGroupId: room.defaultGroupId,
            });
            const currentGroup = resolveGroupLike({
              groupId: room.currentGroupId,
              groupById,
              displayName: room.currentGroupDisplayName,
            });
            const favorite = isFavoriteClassroom(room.id);
            const favoriteLabel = t(
              favorite ? 'classrooms.list.unmarkFavorite' : 'classrooms.list.markFavorite',
              { name: room.name }
            );

            return (
              <div
                key={room.id}
                data-classroom-id={room.id}
                role="button"
                tabIndex={0}
                aria-label={room.name}
                aria-pressed={selectedClassroomId === room.id}
                onClick={() => onSelectClassroom(room.id)}
                onKeyDown={(event) => {
                  // Keys pressed on the buttons inside the card belong to those buttons.
                  if (event.target !== event.currentTarget) return;
                  if (event.key !== 'Enter' && event.key !== ' ') return;
                  event.preventDefault();
                  onSelectClassroom(room.id);
                }}
                className={`p-4 rounded-lg border transition-all ${
                  selectedClassroomId === room.id
                    ? 'cursor-default bg-blue-50 border-blue-200 ring-1 ring-blue-200 shadow-sm'
                    : 'cursor-pointer bg-white border-slate-200 hover:border-blue-200 hover:shadow-sm'
                }`}
              >
                <div className="flex justify-between items-start mb-2">
                  <div className="flex min-w-0 flex-wrap items-center gap-2">
                    <h3
                      className={`font-semibold text-sm ${
                        selectedClassroomId === room.id ? 'text-blue-800' : 'text-slate-800'
                      }`}
                    >
                      {room.name}
                    </h3>
                    {room.exclusiveAccess && (
                      <span className="inline-flex items-center gap-1 rounded-full bg-slate-100 px-2 py-0.5 text-xs font-medium text-slate-600">
                        <Lock size={10} aria-hidden="true" />
                        {t('classrooms.list.exclusive')}
                      </span>
                    )}
                  </div>
                  <div className="flex items-center gap-2">
                    {selectedClassroomId === room.id && (
                      <div className="w-2 h-2 rounded-full bg-blue-500"></div>
                    )}
                    <button
                      type="button"
                      onClick={(event) => {
                        event.stopPropagation();
                        onToggleFavoriteClassroom(room.id);
                      }}
                      aria-pressed={favorite}
                      aria-label={favoriteLabel}
                      title={favoriteLabel}
                      data-testid={`classroom-favorite-toggle-${room.id}`}
                      className={`-m-1 p-1 rounded transition-colors ${
                        favorite
                          ? 'text-amber-500 hover:text-amber-600'
                          : 'text-slate-300 hover:text-amber-500'
                      }`}
                    >
                      <Star size={16} fill={favorite ? 'currentColor' : 'none'} />
                    </button>
                  </div>
                </div>
                <div className="flex items-center gap-4 text-xs text-slate-500">
                  <span className="flex items-center gap-1">
                    <Laptop size={12} />{' '}
                    {t('classrooms.list.computers', { count: room.computerCount })}
                  </span>
                  <GroupLabel
                    groupId={room.currentGroupId}
                    group={room.currentGroupId ? currentGroup : null}
                    source={inferredSource}
                    revealUnknownId={admin}
                    showSourceTag={inferredSource !== 'none'}
                  />
                </div>
              </div>
            );
          })
        )}
      </div>
    </div>
  );
};

export default ClassroomListPane;
