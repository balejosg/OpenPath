import type { FC } from 'react';
import Dashboard from './views/Dashboard';
import TeacherDashboard from './views/TeacherDashboard';
import Classrooms from './views/Classrooms';
import Groups from './views/Groups';
import UsersView from './views/Users';
import Settings from './views/Settings';
import DomainRequests from './views/DomainRequests';
import RulesManager from './views/RulesManager';
import type { ClassroomDetailTabRequest } from './components/classrooms/ClassroomDetailPane';
import { DEFAULT_BRANDING } from './lib/branding';
import { translateProductText, type ProductLocale, type ProductT } from './i18n/product-i18n';

export interface SelectedGroup {
  id: string;
  name: string;
  readOnly?: boolean;
}

interface AppMainContentProps {
  activeTab: string;
  admin: boolean;
  pendingSelectedClassroomId: string | null;
  pendingClassroomDetailTab?: ClassroomDetailTabRequest | null;
  openClassroomId: string | null;
  onOpenClassroom: (classroomId: string) => void;
  onCloseClassroom: () => void;
  selectedGroup: SelectedGroup | null;
  onBackFromRules: () => void;
  onInitialSelectedClassroomIdConsumed: () => void;
  onNavigateToClassroom: (
    classroom: { id: string; name: string },
    tab?: 'machines' | 'apps'
  ) => void;
  onNavigateToRules: (group: SelectedGroup) => void;
  onNavigateToGroups?: () => void;
  onNavigateToDomainRequests?: (options?: { scope: 'all' }) => void;
  domainRequestsInitialScope?: 'all';
}

export function getTitleForTab(
  activeTab: string,
  admin: boolean,
  selectedGroup: SelectedGroup | null,
  t: ProductT = (key, params) => translateProductText('en', key, params),
  brandName: string = DEFAULT_BRANDING.name
): string {
  switch (activeTab) {
    case 'dashboard':
      return admin ? t('app.title.dashboard.admin') : t('app.title.dashboard.user');
    case 'classrooms':
      return admin ? t('app.title.classrooms.admin') : t('app.title.classrooms.user');
    case 'groups':
      return admin ? t('app.title.groups.admin') : t('app.title.groups.user');
    case 'rules':
      return selectedGroup
        ? t('app.title.rules.group', { groupName: selectedGroup.name })
        : t('app.title.rules.default');
    case 'users':
      return admin ? t('app.title.users.admin') : t('app.title.dashboard.user');
    case 'domains':
      return admin ? t('app.title.domainRequests.admin') : t('app.title.dashboard.user');
    case 'settings':
      return t('app.title.settings');
    default:
      return brandName;
  }
}

export function getTitleForTabLocale(
  activeTab: string,
  admin: boolean,
  selectedGroup: SelectedGroup | null,
  locale: ProductLocale
): string {
  return getTitleForTab(activeTab, admin, selectedGroup, (key, params) =>
    translateProductText(locale, key, params)
  );
}

const AppMainContent: FC<AppMainContentProps> = ({
  activeTab,
  admin,
  pendingSelectedClassroomId,
  pendingClassroomDetailTab = null,
  openClassroomId,
  onOpenClassroom,
  onCloseClassroom,
  selectedGroup,
  onBackFromRules,
  onInitialSelectedClassroomIdConsumed,
  onNavigateToClassroom,
  onNavigateToRules,
  onNavigateToGroups,
  onNavigateToDomainRequests,
  domainRequestsInitialScope,
}) => {
  switch (activeTab) {
    case 'dashboard':
      return admin ? (
        <Dashboard
          onNavigateToClassroom={onNavigateToClassroom}
          onNavigateToDomainRequests={onNavigateToDomainRequests}
        />
      ) : (
        <TeacherDashboard
          onNavigateToRules={onNavigateToRules}
          onNavigateToClassroom={onNavigateToClassroom}
          onNavigateToGroups={onNavigateToGroups}
        />
      );
    case 'classrooms':
      return (
        <Classrooms
          initialSelectedClassroomId={pendingSelectedClassroomId}
          onInitialSelectedClassroomIdConsumed={onInitialSelectedClassroomIdConsumed}
          initialDetailTab={pendingClassroomDetailTab}
          openClassroomId={openClassroomId}
          onOpenClassroom={onOpenClassroom}
          onCloseDetail={onCloseClassroom}
        />
      );
    case 'groups':
      return <Groups onNavigateToRules={onNavigateToRules} />;
    case 'rules':
      return selectedGroup ? (
        <RulesManager
          groupId={selectedGroup.id}
          groupName={selectedGroup.name}
          readOnly={selectedGroup.readOnly}
          onBack={onBackFromRules}
        />
      ) : (
        <Groups onNavigateToRules={onNavigateToRules} />
      );
    case 'users':
      return admin ? (
        <UsersView />
      ) : (
        <TeacherDashboard
          onNavigateToRules={onNavigateToRules}
          onNavigateToClassroom={onNavigateToClassroom}
          onNavigateToGroups={onNavigateToGroups}
        />
      );
    case 'settings':
      return <Settings />;
    case 'domains':
      return admin ? (
        <DomainRequests
          key={domainRequestsInitialScope ?? 'normal'}
          onNavigateToRules={onNavigateToRules}
          initialScope={domainRequestsInitialScope}
        />
      ) : (
        <TeacherDashboard
          onNavigateToRules={onNavigateToRules}
          onNavigateToClassroom={onNavigateToClassroom}
          onNavigateToGroups={onNavigateToGroups}
        />
      );
    default:
      return admin ? (
        <Dashboard
          onNavigateToClassroom={onNavigateToClassroom}
          onNavigateToDomainRequests={onNavigateToDomainRequests}
        />
      ) : (
        <TeacherDashboard
          onNavigateToRules={onNavigateToRules}
          onNavigateToClassroom={onNavigateToClassroom}
          onNavigateToGroups={onNavigateToGroups}
        />
      );
  }
};

export default AppMainContent;
