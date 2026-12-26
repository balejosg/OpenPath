import React, { useState, useEffect, useRef } from 'react';
import Sidebar from './components/Sidebar';
import Header from './components/Header';
import { isAuthenticated, onAuthChange, isAdmin } from './lib/auth';
import AppAuthContent from './app-auth-content';
import type { ClassroomDetailTabRequest } from './components/classrooms/ClassroomDetailPane';
import AppMainContent, { getTitleForTab, type SelectedGroup } from './app-main-content';
import {
  type AuthView,
  getAuthViewFromPathname,
  getPathForAuthView,
  getPathForTab,
  getTabFromPathname,
  isAuthPath,
} from './app-navigation';
import { OpenPathI18nProvider, useT } from './i18n/product-i18n';
import { BrandingProvider, useBranding } from './lib/branding';
import { cn } from './lib/utils';
import { usePendingDomainRequests } from './hooks/usePendingDomainRequests';
import { useSidebarCollapsed } from './hooks/useSidebarCollapsed';

const AppContent: React.FC = () => {
  const initialPathname = typeof window !== 'undefined' ? window.location.pathname : '/';
  const initialIsAuth = isAuthenticated();
  const t = useT();
  const branding = useBranding();

  const [isAuth, setIsAuth] = useState(initialIsAuth);
  const [authView, setAuthView] = useState<AuthView>(() =>
    getAuthViewFromPathname(initialPathname)
  );

  const [activeTab, setActiveTab] = useState(() => getTabFromPathname(initialPathname));
  const [sidebarOpen, setSidebarOpen] = useState(false);
  const { collapsed: sidebarCollapsed, toggleCollapsed: toggleSidebarCollapsed } =
    useSidebarCollapsed();
  const pendingDomainRequests = usePendingDomainRequests(isAuth && isAdmin());
  const [pendingSelectedClassroomId, setPendingSelectedClassroomId] = useState<string | null>(null);
  const [pendingClassroomDetailTab, setPendingClassroomDetailTab] =
    useState<ClassroomDetailTabRequest | null>(null);
  const isAuthRef = useRef(isAuth);

  useEffect(() => {
    if (branding.ready) document.title = `${branding.name} Admin`;
  }, [branding.ready, branding.name]);

  useEffect(() => {
    isAuthRef.current = isAuth;
  }, [isAuth]);

  // State for rules manager navigation
  const [selectedGroup, setSelectedGroup] = useState<SelectedGroup | null>(null);

  useEffect(() => {
    return onAuthChange(() => {
      const authed = isAuthenticated();
      setIsAuth(authed);

      if (typeof window !== 'undefined') {
        const pathname = window.location.pathname;
        if (authed) {
          setActiveTab(getTabFromPathname(pathname));
        } else {
          setAuthView(getAuthViewFromPathname(pathname));
        }
      }
    });
  }, []);

  useEffect(() => {
    if (typeof window === 'undefined') return;

    const handlePopState = () => {
      const pathname = window.location.pathname;
      if (isAuthRef.current) {
        setActiveTab(getTabFromPathname(pathname));
      } else {
        setAuthView(getAuthViewFromPathname(pathname));
      }
    };

    window.addEventListener('popstate', handlePopState);
    return () => window.removeEventListener('popstate', handlePopState);
  }, []);

  useEffect(() => {
    if (typeof window === 'undefined') return;

    if (isAuth) {
      const nextPath = getPathForTab(activeTab);
      if (window.location.pathname !== nextPath) {
        window.history.pushState(null, '', nextPath);
      }
      return;
    }

    // If the user deep-linked to a non-auth URL while logged out, preserve the URL.
    // Only update the URL for explicit auth routes (or when user navigates within auth views).
    if (authView !== 'login' || isAuthPath(window.location.pathname)) {
      const nextPath = getPathForAuthView(authView);
      if (window.location.pathname !== nextPath) {
        window.history.pushState(null, '', nextPath);
      }
    }
  }, [isAuth, activeTab, authView]);

  const handleLogin = () => {
    setIsAuth(true);
    if (typeof window !== 'undefined') {
      setActiveTab(getTabFromPathname(window.location.pathname));
    }
  };
  const handleRegister = () => {
    setIsAuth(true);
    if (typeof window !== 'undefined') {
      setActiveTab(getTabFromPathname(window.location.pathname));
    }
  };

  // Handle navigation to rules manager
  const handleNavigateToRules = (group: SelectedGroup) => {
    setSelectedGroup(group);
    setActiveTab('rules');
  };

  // Handle back from rules manager
  const handleBackFromRules = () => {
    setSelectedGroup(null);
    setActiveTab('groups');
  };

  const handleNavigateToClassroom = (classroom: { id: string; name: string }) => {
    setPendingSelectedClassroomId(classroom.id);
    setPendingClassroomDetailTab(null);
    setActiveTab('classrooms');
  };

  const handleOpenAppRequest = (classroomId: string) => {
    setPendingSelectedClassroomId(classroomId);
    setPendingClassroomDetailTab({ tab: 'apps' });
    setActiveTab('classrooms');
  };

  const handlePendingSelectedClassroomIdConsumed = () => {
    setPendingSelectedClassroomId(null);
    setPendingClassroomDetailTab(null);
  };

  const handleSidebarTabChange = (tab: string) => {
    setPendingSelectedClassroomId(null);
    setPendingClassroomDetailTab(null);
    setActiveTab(tab);
    setSidebarOpen(false);
  };

  const admin = isAdmin();
  const isClassroomsView = activeTab === 'classrooms';
  const appShellClassName = cn(
    'flex min-h-screen bg-slate-50 font-sans text-slate-900',
    isClassroomsView ? 'xl:h-screen xl:overflow-hidden' : ''
  );
  const contentShellClassName = cn(
    'flex-1 min-w-0 flex flex-col min-h-screen transition-all duration-300',
    sidebarCollapsed ? 'lg:ml-16' : 'lg:ml-64',
    isClassroomsView ? 'xl:h-full xl:min-h-0 xl:overflow-hidden' : ''
  );
  const mainClassName = cn(
    'flex-1 p-6 md:p-8',
    isClassroomsView ? 'overflow-y-auto xl:min-h-0 xl:overflow-hidden' : 'overflow-y-auto'
  );
  const contentWrapperClassName = cn(
    'mx-auto max-w-7xl',
    isClassroomsView ? 'xl:h-full xl:min-h-0' : ''
  );

  if (!isAuth) {
    return (
      <AppAuthContent
        authView={authView}
        onLogin={handleLogin}
        onRegister={handleRegister}
        onSelectAuthView={setAuthView}
      />
    );
  }

  return (
    <div data-testid="openpath-shell-root" className={appShellClassName}>
      <Sidebar
        activeTab={activeTab}
        setActiveTab={handleSidebarTabChange}
        isOpen={sidebarOpen}
        onClose={() => setSidebarOpen(false)}
        collapsed={sidebarCollapsed}
        onToggleCollapse={toggleSidebarCollapsed}
        badges={{ domains: pendingDomainRequests.requests.length }}
      />

      {/* Overlay */}
      {sidebarOpen && (
        <div
          className="fixed inset-0 bg-slate-900/50 z-30 lg:hidden backdrop-blur-sm"
          onClick={() => setSidebarOpen(false)}
        />
      )}

      {/* Main Content */}
      <div data-testid="openpath-shell-content" className={contentShellClassName}>
        <Header
          onMenuClick={() => setSidebarOpen(!sidebarOpen)}
          title={getTitleForTab(activeTab, admin, selectedGroup, t, branding.name)}
          onOpenPendingRequests={admin ? () => handleSidebarTabChange('domains') : undefined}
          onOpenAppRequest={admin ? handleOpenAppRequest : undefined}
        />

        <main data-testid="openpath-shell-main" className={mainClassName}>
          <div data-testid="openpath-shell-content-wrapper" className={contentWrapperClassName}>
            <AppMainContent
              activeTab={activeTab}
              admin={admin}
              pendingSelectedClassroomId={pendingSelectedClassroomId}
              pendingClassroomDetailTab={pendingClassroomDetailTab}
              selectedGroup={selectedGroup}
              onBackFromRules={handleBackFromRules}
              onInitialSelectedClassroomIdConsumed={handlePendingSelectedClassroomIdConsumed}
              onNavigateToClassroom={handleNavigateToClassroom}
              onNavigateToRules={handleNavigateToRules}
              onNavigateToGroups={() => handleSidebarTabChange('groups')}
              onNavigateToDomainRequests={() => handleSidebarTabChange('domains')}
            />
          </div>
        </main>
      </div>
    </div>
  );
};

const App: React.FC = () => (
  <OpenPathI18nProvider>
    <BrandingProvider>
      <AppContent />
    </BrandingProvider>
  </OpenPathI18nProvider>
);

export default App;
