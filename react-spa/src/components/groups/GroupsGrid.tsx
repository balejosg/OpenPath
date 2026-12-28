import {
  AlertCircle,
  ArrowRight,
  Copy,
  Folder,
  Loader2,
  Settings,
  ShieldCheck,
} from 'lucide-react';
import type { GroupCardViewModel, GroupsActiveView } from '../../hooks/useGroupsViewModel';
import { useT } from '../../i18n/product-i18n';

interface GroupsGridProps {
  activeView: GroupsActiveView;
  groups: GroupCardViewModel[];
  loading: boolean;
  error: string | null;
  admin: boolean;
  teacherCanCreateGroups: boolean;
  onRetry: () => void;
  onOpenNewModal: () => void;
  onNavigateToRules: (group: { id: string; name: string; readOnly?: boolean }) => void;
  onOpenCloneModal: (groupId: string) => void;
  hiddenByFilters?: boolean;
  onClearFilters?: () => void;
  onOpenSettings?: (group: { id: string; name: string }) => void;
}

export function GroupsGrid({
  activeView,
  groups,
  loading,
  error,
  admin,
  teacherCanCreateGroups,
  onRetry,
  onOpenNewModal,
  onNavigateToRules,
  onOpenCloneModal,
  hiddenByFilters = false,
  onClearFilters,
  onOpenSettings,
}: GroupsGridProps) {
  const t = useT();
  const canCloneManagedGroups = activeView !== 'library' && (admin || teacherCanCreateGroups);
  return (
    <div className="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-3 gap-4">
      {loading ? (
        <div className="col-span-full flex items-center justify-center py-12">
          <Loader2 className="w-6 h-6 animate-spin text-slate-400" />
          <span className="ml-2 text-slate-500">
            {activeView === 'library'
              ? t('groups.grid.loadingLibrary')
              : t('groups.grid.loadingGroups')}
          </span>
        </div>
      ) : error ? (
        <div className="col-span-full text-center py-12">
          <AlertCircle className="w-6 h-6 text-red-400 mx-auto" />
          <span className="text-red-500 text-sm mt-2 block">{error}</span>
          <button
            onClick={onRetry}
            className="text-blue-600 hover:text-blue-800 text-sm mt-2 touch:min-h-8"
          >
            {t('common.retry')}
          </button>
        </div>
      ) : hiddenByFilters ? (
        <div className="col-span-full text-center py-12 text-slate-500">
          <p>{t('groups.filters.noResults')}</p>
          <button
            type="button"
            onClick={onClearFilters}
            className="mt-2 text-sm text-blue-600 hover:text-blue-800 font-medium touch:min-h-8"
          >
            {t('groups.filters.clear')}
          </button>
        </div>
      ) : groups.length === 0 ? (
        <div className="col-span-full text-center py-12 text-slate-500">
          {activeView === 'library'
            ? t('groups.grid.emptyLibrary')
            : activeView === 'my' && admin
              ? t('groups.grid.emptyAdminMy')
              : admin
                ? t('groups.grid.emptyAdmin')
                : teacherCanCreateGroups
                  ? t('groups.grid.emptyTeacherCanCreate')
                  : t('groups.grid.emptyTeacherNoCreate')}

          {(activeView === 'my' && admin) ||
          (activeView === 'my' && !admin && teacherCanCreateGroups) ? (
            <div className="mt-4">
              <button
                onClick={onOpenNewModal}
                className="bg-blue-600 hover:bg-blue-700 text-white px-4 py-2 rounded-lg text-sm font-medium transition-colors shadow-sm touch:min-h-11"
              >
                {admin ? t('groups.grid.createFirstGroup') : t('groups.grid.createFirstPolicy')}
              </button>
            </div>
          ) : null}
        </div>
      ) : (
        groups.map((group) => {
          const openRules = () => {
            if (activeView === 'library') {
              onNavigateToRules({
                id: group.id,
                name: group.displayName,
                readOnly: true,
              });
              return;
            }
            onNavigateToRules({ id: group.id, name: group.name });
          };

          return (
            <div
              key={group.id}
              role="button"
              tabIndex={0}
              aria-label={activeView === 'library' ? group.displayName : group.name}
              onClick={openRules}
              onKeyDown={(event) => {
                // Keys pressed on the buttons inside the card belong to those buttons.
                if (event.target !== event.currentTarget) return;
                if (event.key !== 'Enter' && event.key !== ' ') return;
                event.preventDefault();
                openRules();
              }}
              className="bg-white border border-slate-200 rounded-lg p-5 hover:border-blue-300 transition-all group relative shadow-sm hover:shadow-md cursor-pointer"
            >
              <div className="flex items-start gap-4 mb-4">
                <div
                  className={`p-3 rounded-lg ${group.status === 'Active' ? 'bg-blue-50 text-blue-600' : 'bg-slate-100 text-slate-500'}`}
                >
                  <Folder size={20} />
                </div>
                <div className="min-w-0 flex-1">
                  <h3
                    className="font-semibold text-slate-900 text-sm truncate touch:whitespace-normal touch:[overflow-wrap:anywhere]"
                    title={activeView === 'library' ? group.displayName : group.name}
                  >
                    {activeView === 'library' ? group.displayName : group.name}
                  </h3>
                  <p
                    className="text-xs text-slate-500 mt-1 line-clamp-1 touch:line-clamp-none touch:[overflow-wrap:anywhere]"
                    title={activeView === 'library' ? group.name : group.description}
                  >
                    {activeView === 'library' ? group.name : group.description}
                  </p>
                  {activeView === 'all' && !group.isOwn && (
                    <p
                      className="text-xs text-slate-400 mt-1 truncate touch:whitespace-normal touch:[overflow-wrap:anywhere]"
                      title={group.ownerName ?? undefined}
                    >
                      {group.ownerName ?? t('groups.grid.ownerUnassigned')}
                    </p>
                  )}
                </div>
                {canCloneManagedGroups && (
                  <button
                    type="button"
                    onClick={(event) => {
                      event.stopPropagation();
                      onOpenCloneModal(group.id);
                    }}
                    disabled={group.status !== 'Active'}
                    className="p-1.5 rounded-md text-slate-400 enabled:hover:text-slate-700 enabled:hover:bg-slate-100 disabled:cursor-not-allowed disabled:opacity-50"
                    aria-label={t('groups.grid.cloneAria', { name: group.name })}
                    title={
                      group.status === 'Active'
                        ? t('groups.grid.cloneAria', { name: group.name })
                        : t('groups.grid.cloneInactiveTitle')
                    }
                  >
                    <Copy size={16} />
                  </button>
                )}
                {activeView !== 'library' && onOpenSettings && (
                  <button
                    type="button"
                    onClick={(event) => {
                      event.stopPropagation();
                      onOpenSettings({ id: group.id, name: group.name });
                    }}
                    className="p-1.5 rounded-md text-slate-400 hover:text-slate-700 hover:bg-slate-100"
                    aria-label={t('groups.grid.settingsAria', { name: group.name })}
                    title={t('groups.grid.settingsAria', { name: group.name })}
                  >
                    <Settings size={16} />
                  </button>
                )}
              </div>

              <div className="space-y-3">
                <div className="flex justify-between items-center text-sm py-2 border-t border-slate-100 border-b">
                  <span className="text-slate-500 flex items-center gap-2 text-xs">
                    <ShieldCheck size={14} /> {t('groups.grid.allowedDomains')}
                  </span>
                  <span className="font-medium text-slate-900">{group.domainCount}</span>
                </div>

                <div className="flex justify-between items-center pt-1">
                  <div className="flex items-center gap-2">
                    {activeView === 'all' && group.isOwn && (
                      <span className="text-xs px-2 py-0.5 rounded-full border font-medium border-blue-200 bg-blue-50 text-blue-700">
                        {t('groups.grid.yours')}
                      </span>
                    )}
                    <span
                      className={`text-xs px-2 py-0.5 rounded-full border font-medium ${group.status === 'Active' ? 'border-green-200 bg-green-50 text-green-700' : 'border-slate-200 bg-slate-100 text-slate-500'}`}
                    >
                      {group.status === 'Active'
                        ? t('common.status.active')
                        : t('common.status.inactive')}
                    </span>
                    <span
                      className={`text-xs px-2 py-0.5 rounded-full border font-medium ${group.visibility === 'instance_public' ? 'border-blue-200 bg-blue-50 text-blue-700' : 'border-slate-200 bg-slate-100 text-slate-600'}`}
                      title={
                        group.visibility === 'instance_public'
                          ? t('groups.grid.visibilityPublicTitle')
                          : t('groups.grid.visibilityPrivateTitle')
                      }
                    >
                      {group.visibility === 'instance_public'
                        ? t('groups.grid.visibilityPublic')
                        : t('groups.grid.visibilityPrivate')}
                    </span>
                  </div>

                  {activeView === 'library' ? (
                    <div className="flex items-center gap-2">
                      <button
                        type="button"
                        onClick={(event) => {
                          event.stopPropagation();
                          openRules();
                        }}
                        className="text-xs text-slate-700 hover:text-slate-900 flex items-center gap-1 font-medium touch:min-h-8"
                        title={t('groups.grid.viewRulesTitle')}
                      >
                        <ArrowRight size={12} /> {t('common.view')}
                      </button>
                      <button
                        type="button"
                        onClick={(event) => {
                          event.stopPropagation();
                          onOpenCloneModal(group.id);
                        }}
                        disabled={group.status !== 'Active'}
                        className={`text-xs flex items-center gap-1 font-medium touch:min-h-8 ${
                          group.status === 'Active'
                            ? 'text-blue-600 hover:text-blue-800'
                            : 'text-slate-400 cursor-not-allowed'
                        }`}
                        title={
                          group.status === 'Active'
                            ? t('groups.grid.cloneTitle')
                            : t('groups.grid.cloneInactiveTitle')
                        }
                      >
                        <Copy size={12} /> {t('common.clone')}
                      </button>
                    </div>
                  ) : (
                    <button
                      type="button"
                      onClick={(event) => {
                        event.stopPropagation();
                        openRules();
                      }}
                      className="text-xs text-blue-600 hover:text-blue-800 flex touch:min-h-8 items-center gap-1 font-medium transition-opacity"
                      title={t('groups.grid.manageDomains')}
                    >
                      {t('groups.grid.manageDomains')} <ArrowRight size={12} />
                    </button>
                  )}
                </div>
              </div>
            </div>
          );
        })
      )}
    </div>
  );
}
