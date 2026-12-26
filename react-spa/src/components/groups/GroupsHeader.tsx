import { BookOpen, Folder, Layers } from 'lucide-react';
import type { ReactNode } from 'react';
import type { GroupsActiveView } from '../../hooks/useGroupsViewModel';
import { useT } from '../../i18n/product-i18n';

interface GroupsHeaderProps {
  activeView: GroupsActiveView;
  admin: boolean;
  canCreateGroups: boolean;
  myCount?: number;
  allCount?: number;
  onActiveViewChange: (view: GroupsActiveView) => void;
  onOpenNewModal: () => void;
  headerActions?: ReactNode;
}

export function GroupsHeader({
  activeView,
  admin,
  canCreateGroups,
  myCount,
  allCount,
  onActiveViewChange,
  onOpenNewModal,
  headerActions,
}: GroupsHeaderProps) {
  const t = useT();
  const canOpenNewModal =
    canCreateGroups && (activeView === 'my' || (admin && activeView === 'all'));

  return (
    <div className="flex flex-col xl:flex-row xl:justify-between xl:items-center gap-3">
      <div className="flex items-start justify-between gap-4 max-sm:flex-col">
        <div>
          <h2 className="text-xl font-bold text-slate-900">
            {activeView === 'library'
              ? t('groups.header.titleLibrary')
              : admin
                ? t('groups.header.titleAdmin')
                : t('groups.header.titleUser')}
          </h2>
          <p className="text-slate-500 text-sm">
            {activeView === 'library'
              ? t('groups.header.subtitleLibrary')
              : t('groups.header.subtitleMy')}
          </p>
        </div>

        <div className="flex items-center gap-1 bg-slate-100 rounded-lg p-1">
          <button
            onClick={() => onActiveViewChange('my')}
            aria-pressed={activeView === 'my'}
            className={`flex items-center gap-2 max-xl:whitespace-nowrap px-3 py-1.5 rounded-md text-sm font-medium transition-colors ${activeView === 'my' ? 'bg-white text-slate-900 shadow-sm' : 'text-slate-600 hover:text-slate-900'}`}
          >
            <Folder size={16} />
            <span className="hidden sm:inline">{t('groups.header.tabMy')}</span>
            {admin && myCount !== undefined && (
              <span className="text-xs text-slate-500">{myCount}</span>
            )}
          </button>
          {admin && (
            <button
              onClick={() => onActiveViewChange('all')}
              aria-pressed={activeView === 'all'}
              className={`flex items-center gap-2 max-xl:whitespace-nowrap px-3 py-1.5 rounded-md text-sm font-medium transition-colors ${activeView === 'all' ? 'bg-white text-slate-900 shadow-sm' : 'text-slate-600 hover:text-slate-900'}`}
            >
              <Layers size={16} />
              <span className="hidden sm:inline">{t('groups.header.tabAll')}</span>
              {allCount !== undefined && <span className="text-xs text-slate-500">{allCount}</span>}
            </button>
          )}
          <button
            onClick={() => onActiveViewChange('library')}
            aria-pressed={activeView === 'library'}
            className={`flex items-center gap-2 max-xl:whitespace-nowrap px-3 py-1.5 rounded-md text-sm font-medium transition-colors ${activeView === 'library' ? 'bg-white text-slate-900 shadow-sm' : 'text-slate-600 hover:text-slate-900'}`}
          >
            <BookOpen size={16} />
            <span className="hidden sm:inline">{t('groups.header.tabLibrary')}</span>
          </button>
        </div>
      </div>

      {(headerActions ?? canOpenNewModal) && (
        <div className="flex items-center gap-2 xl:justify-end">
          {headerActions}
          {canOpenNewModal && (
            <button
              onClick={onOpenNewModal}
              className="bg-blue-600 hover:bg-blue-700 text-white px-4 py-2 rounded-lg text-sm font-medium transition-colors shadow-sm touch:min-h-11"
            >
              {t('groups.header.newGroup')}
            </button>
          )}
        </div>
      )}
    </div>
  );
}
