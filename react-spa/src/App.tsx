import React, { useCallback, useState, useEffect, useRef } from 'react';
import Sidebar from './components/Sidebar';
import Header from './components/Header';
import { isAuthenticated, onAuthChange, isAdmin } from './lib/auth';
import AppAuthContent from './app-auth-content';
import type { ClassroomDetailTabRequest } from './components/classrooms/ClassroomDetailPane';
import AppMainContent, { getTitleForTab, type SelectedGroup } from './app-main-content';
import {
  type AuthView,
  CLASSROOM_FROM_LIST_STATE,
  getAuthViewFromPathname,
  getClassroomIdFromPathname,
  getPathForAuthView,
  getPathForClassroom,
  getPathForTab,
  getTabFromPathname,
  isAuthPath,
  isFromClassroomList,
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
  // The open classroom is the one the path names.
  const [pathname, setPathname] = useState(initialPathname);
  const openClassroomId = getClassroomIdFromPathname(pathname);
  // What the bell or a dashboard notice asks the classrooms view for, once.
  const [classroomTabRequest, setClassroomTabRequest] = useState<{
    classroomId: string;
    tab: ClassroomDetailTabRequest;
  } | null>(null);
  // Scope a dashboard notice asked the requests view to open with, once.
  const [domainRequestsScope, setDomainRequestsScope] = useState<'all' | null>(null);
  const isAuthRef = useRef(isAuth);

  useEffect(() => {
    if (branding.ready) document.title = `${branding.name} Admin`;
  }, [branding.ready, branding.name]);

  useEffect(() => {
    isAuthRef.current = isAuth;
  }, [isAuth]);

  // State for rules manager navigation
  const [selectedGroup, setSelectedGroup] = useState<SelectedGroup | null>(null);

  /** Shows the screen named by a path the user arrived at. */
  const showPathname = useCallback((nextPathname: string) => {
    setActiveTab(getTabFromPathname(nextPathname));
    setPathname(nextPathname);
    setClassroomTabRequest(null);
    setDomainRequestsScope(null);
  }, []);

  useEffect(() => {
    return onAuthChange(() => {
      const authed = isAuthenticated();
      setIsAuth(authed);

      if (typeof window !== 'undefined') {
        const pathname = window.location.pathname;
        if (!authed) {
          setAuthView(getAuthViewFromPathname(pathname));
        } else if (isAuthRef.current) {
          setActiveTab(getTabFromPathname(pathname));
          setPathname(pathname);
        } else {
          showPathname(pathname);
        }
      }
    });
  }, [showPathname]);

  useEffect(() => {
    if (typeof window === 'undefined') return;

    const handlePopState = () => {
      const pathname = window.location.pathname;
      if (isAuthRef.current) {
        showPathname(pathname);
      } else {
        setAuthView(getAuthViewFromPathname(pathname));
      }
    };

    window.addEventListener('popstate', handlePopState);
    return () => window.removeEventListener('popstate', handlePopState);
  }, [showPathname]);

  useEffect(() => {
    if (typeof window === 'undefined') return;

    if (isAuth) {
      // Paths below /classrooms are written by the classroom handlers.
      if (
        activeTab === 'classrooms' &&
        getTabFromPathname(window.location.pathname) === 'classrooms'
      ) {
        return;
      }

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
      showPathname(window.location.pathname);
    }
  };
  const handleRegister = () => {
    setIsAuth(true);
    if (typeof window !== 'undefined') {
      showPathname(window.location.pathname);
    }
  };

  // Handle navigation to rules manager
  const handleNavigateToRules = (group: SelectedGroup) => {
    setDomainRequestsScope(null);
    setSelectedGroup(group);
    setActiveTab('rules');
  };

  // Handle back from rules manager
  const handleBackFromRules = () => {
    setDomainRequestsScope(null);
    setSelectedGroup(null);
    setActiveTab('groups');
  };

  const showClassroom = (classroomId: string) => {
    const nextPath = getPathForClassroom(classroomId);
    const { pathname } = window.location;

    if (getClassroomIdFromPathname(pathname) !== null) {
      window.history.replaceState(window.history.state, '', nextPath);
    } else {
      const fromList = getTabFromPathname(pathname) === 'classrooms';
      window.history.pushState(fromList ? CLASSROOM_FROM_LIST_STATE : null, '', nextPath);
    }

    setPathname(nextPath);
    setActiveTab('classrooms');
    setDomainRequestsScope(null);
  };

  const handleCloseClassroom = () => {
    // Ahead of history.back(), which only reports the new path later.
    setPathname(getPathForClassroom(null));
    if (getClassroomIdFromPathname(window.location.pathname) === null) return;

    if (isFromClassroomList(window.history.state)) {
      window.history.back();
    } else {
      window.history.replaceState(null, '', getPathForClassroom(null));
    }
  };

  const openClassroomWithTab = (classroomId: string, tab?: 'machines' | 'apps') => {
    setClassroomTabRequest(tab ? { classroomId, tab: { tab } } : null);
    showClassroom(classroomId);
  };

  const handleNavigateToClassroom = (
    classroom: { id: string; name: string },
    tab?: 'machines' | 'apps'
  ) => {
    openClassroomWithTab(classroom.id, tab);
  };

  const handleOpenAppRequest = (classroomId: string) => {
    openClassroomWithTab(classroomId, 'apps');
  };

  const handleClassroomTabRequestConsumed = () => setClassroomTabRequest(null);

  const handleSidebarTabChange = (tab: string) => {
    setClassroomTabRequest(null);
    setDomainRequestsScope(null);
    setPathname(getPathForTab(tab));
    if (tab === 'classrooms' && getClassroomIdFromPathname(window.location.pathname) !== null) {
      window.history.pushState(null, '', getPathForClassroom(null));
    }
    setActiveTab(tab);
    setSidebarOpen(false);
  };

  const handleNavigateToDomainRequests = (options?: unknown) => {
    const scope =
      options !== null &&
      typeof options === 'object' &&
      (options as { scope?: unknown }).scope === 'all'
        ? 'all'
        : null;
    handleSidebarTabChange('domains');
    setDomainRequestsScope(scope);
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
              pendingSelectedClassroomId={classroomTabRequest?.classroomId ?? null}
              pendingClassroomDetailTab={classroomTabRequest?.tab ?? null}
              openClassroomId={openClassroomId}
              onOpenClassroom={showClassroom}
              onCloseClassroom={handleCloseClassroom}
              selectedGroup={selectedGroup}
              onBackFromRules={handleBackFromRules}
              onInitialSelectedClassroomIdConsumed={handleClassroomTabRequestConsumed}
              onNavigateToClassroom={handleNavigateToClassroom}
              onNavigateToRules={handleNavigateToRules}
              onNavigateToGroups={() => handleSidebarTabChange('groups')}
              onNavigateToDomainRequests={handleNavigateToDomainRequests}
              domainRequestsInitialScope={domainRequestsScope ?? undefined}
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
