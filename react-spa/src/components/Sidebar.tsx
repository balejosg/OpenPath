import React, { useEffect, useRef } from 'react';
import {
  LayoutDashboard,
  Users,
  MonitorPlay,
  FolderTree,
  ShieldAlert,
  LogOut,
  Settings,
  Shield,
  PanelLeftClose,
  PanelLeftOpen,
} from 'lucide-react';
import { NavItem } from '../types';
import { logout, isAdmin } from '../lib/auth';
import { useBranding } from '../lib/branding';
import BrandLogo from './BrandLogo';
import { useT } from '../i18n/product-i18n';

/** Matches the `lg` breakpoint, from which the sidebar is a fixed column instead of a drawer. */
const DESKTOP_QUERY = '(min-width: 64rem)';

interface SidebarProps {
  activeTab: string;
  setActiveTab: (tab: string) => void;
  isOpen: boolean;
  /**
   * Closes the drawer shown below the desktop breakpoint. When given, opening the drawer moves
   * focus into it, and Escape or widening the window to the desktop layout closes it.
   */
  onClose?: () => void;
  collapsed?: boolean;
  onToggleCollapse?: () => void;
  allowDomainRequestsForNonAdmins?: boolean;
  /** Pending item counts shown next to a navigation entry, keyed by tab id. */
  badges?: Partial<Record<string, number>>;
}

const Sidebar: React.FC<SidebarProps> = ({
  activeTab,
  setActiveTab,
  isOpen,
  onClose,
  collapsed = false,
  onToggleCollapse,
  allowDomainRequestsForNonAdmins = false,
  badges,
}) => {
  const normalizedActiveTab = activeTab === 'rules' ? 'groups' : activeTab;
  const admin = isAdmin();
  const showDomainRequests = admin || allowDomainRequestsForNonAdmins;
  const t = useT();
  const branding = useBranding();
  const drawerRef = useRef<HTMLElement>(null);
  const navRef = useRef<HTMLDivElement>(null);
  const onCloseRef = useRef(onClose);
  const dismissible = onClose !== undefined;

  useEffect(() => {
    onCloseRef.current = onClose;
  }, [onClose]);

  useEffect(() => {
    if (!isOpen || !dismissible) return;

    const opener = document.activeElement instanceof HTMLElement ? document.activeElement : null;
    const entry =
      drawerRef.current?.querySelector<HTMLElement>('[aria-current="page"]') ??
      navRef.current?.querySelector('button');
    entry?.focus({ preventScroll: true });

    const handleKeyDown = (event: KeyboardEvent) => {
      if (event.key !== 'Escape') return;
      onCloseRef.current?.();
      opener?.focus();
    };
    // Not every DOM environment that renders this component implements matchMedia.
    const desktop =
      typeof window.matchMedia === 'function' ? window.matchMedia(DESKTOP_QUERY) : null;
    const handleBreakpoint = (event: MediaQueryListEvent) => {
      if (event.matches) onCloseRef.current?.();
    };

    document.addEventListener('keydown', handleKeyDown);
    desktop?.addEventListener('change', handleBreakpoint);
    return () => {
      document.removeEventListener('keydown', handleKeyDown);
      desktop?.removeEventListener('change', handleBreakpoint);
    };
  }, [isOpen, dismissible]);

  const navItems: NavItem[] = [
    {
      id: 'dashboard',
      label: admin ? t('sidebar.nav.dashboard.admin') : t('sidebar.nav.dashboard.user'),
      icon: <LayoutDashboard size={20} />,
    },
    {
      id: 'classrooms',
      label: admin ? t('sidebar.nav.classrooms.admin') : t('sidebar.nav.classrooms.user'),
      icon: <MonitorPlay size={20} />,
    },
    {
      id: 'groups',
      label: admin ? t('sidebar.nav.groups.admin') : t('sidebar.nav.groups.user'),
      icon: <FolderTree size={20} />,
    },
    ...(admin ? [{ id: 'users', label: t('sidebar.nav.users'), icon: <Users size={20} /> }] : []),
    ...(showDomainRequests
      ? [{ id: 'domains', label: t('sidebar.nav.domainRequests'), icon: <ShieldAlert size={20} /> }]
      : []),
  ];

  return (
    <aside
      ref={drawerRef}
      // Visibility is not animated while opening: a hidden element cannot take focus.
      className={`fixed top-0 left-0 z-40 h-dvh duration-300 ease-out ${
        isOpen
          ? 'translate-x-0 transition-[translate,width]'
          : 'invisible -translate-x-full transition-all'
      } lg:visible lg:translate-x-0 w-64 ${
        collapsed ? 'lg:w-16' : 'lg:w-64'
      } bg-slate-900 text-white flex flex-col border-r border-slate-800 shadow-xl`}
    >
      {/* Branding + collapse toggle */}
      <div
        className={`h-16 flex items-center px-6 lg:px-4 bg-slate-950 border-b border-slate-800 ${
          collapsed ? 'lg:justify-center' : 'justify-between'
        }`}
      >
        <div
          data-testid="app-brand"
          className={`flex min-w-0 items-center gap-2 ${collapsed ? 'lg:hidden' : ''}`}
        >
          <BrandLogo
            className="h-7 w-7 shrink-0 object-contain"
            fallback={<Shield className="text-blue-500" size={24} strokeWidth={2.5} />}
          />
          <span
            className={`truncate text-base font-semibold text-slate-100 ${
              branding.ready ? '' : 'invisible'
            }`}
          >
            {branding.name}
          </span>
        </div>
        <button
          type="button"
          onClick={() => onToggleCollapse?.()}
          aria-label={collapsed ? t('sidebar.toggle.expand') : t('sidebar.toggle.collapse')}
          aria-expanded={!collapsed}
          className="hidden lg:flex items-center justify-center p-1.5 rounded-lg text-slate-400 hover:bg-slate-800 hover:text-slate-200 transition-colors"
        >
          {collapsed ? <PanelLeftOpen size={20} /> : <PanelLeftClose size={20} />}
        </button>
      </div>

      {/* Navigation */}
      <div ref={navRef} className="flex-1 py-6 px-3 space-y-1 overflow-y-auto">
        {navItems.map((item) => {
          const badge = badges?.[item.id] ?? 0;
          const badgeDescriptionId = `sidebar-badge-description-${item.id}`;
          return (
            <button
              key={item.id}
              onClick={() => setActiveTab(item.id)}
              aria-current={normalizedActiveTab === item.id ? 'page' : undefined}
              title={collapsed ? item.label : undefined}
              aria-describedby={badge > 0 ? badgeDescriptionId : undefined}
              // Listed properties only: animating the inherited visibility would refuse focus.
              className={`relative w-full flex items-center gap-3 px-3 py-2.5 rounded-lg transition-[color,background-color,box-shadow] duration-200 group ${
                collapsed ? 'lg:justify-center' : ''
              } ${
                normalizedActiveTab === item.id
                  ? 'bg-blue-600 text-white shadow-md shadow-blue-900/20'
                  : 'text-slate-400 hover:bg-slate-800 hover:text-slate-200'
              }`}
            >
              <span
                className={
                  normalizedActiveTab === item.id
                    ? 'text-white'
                    : 'text-slate-400 group-hover:text-slate-200'
                }
              >
                {item.icon}
              </span>
              <span className={`font-medium text-sm ${collapsed ? 'lg:hidden' : ''}`}>
                {item.label}
              </span>
              {badge > 0 ? (
                <>
                  <span
                    data-testid={`sidebar-badge-${item.id}`}
                    aria-hidden="true"
                    className={`ml-auto inline-flex min-w-5 items-center justify-center rounded-full bg-amber-500 px-1.5 text-[11px] font-semibold leading-5 text-slate-950 ${
                      collapsed
                        ? 'lg:absolute lg:right-0.5 lg:top-0.5 lg:ml-0 lg:min-w-4 lg:px-1 lg:text-[10px] lg:leading-4'
                        : ''
                    }`}
                  >
                    {badge > 99 ? '99+' : badge}
                  </span>
                  {/* Hidden from the name, still read as the button's description. */}
                  <span id={badgeDescriptionId} className="sr-only" aria-hidden="true">
                    {t('sidebar.badge.pending', { count: badge })}
                  </span>
                </>
              ) : null}
            </button>
          );
        })}
      </div>

      {/* User Profile / Bottom */}
      <div className="p-4 bg-slate-950 border-t border-slate-800">
        <button
          onClick={() => setActiveTab('settings')}
          aria-current={normalizedActiveTab === 'settings' ? 'page' : undefined}
          title={collapsed ? t('sidebar.nav.settings') : undefined}
          className={`flex items-center gap-3 px-3 py-2 w-full transition-colors rounded-lg mb-1 ${
            collapsed ? 'lg:justify-center' : ''
          } ${
            normalizedActiveTab === 'settings'
              ? 'text-white bg-slate-800'
              : 'text-slate-400 hover:text-white hover:bg-slate-800'
          }`}
        >
          <Settings size={18} />
          <span className={`text-sm ${collapsed ? 'lg:hidden' : ''}`}>
            {t('sidebar.nav.settings')}
          </span>
        </button>
        <button
          onClick={() => {
            logout();
          }}
          title={collapsed ? t('sidebar.nav.logout') : undefined}
          className={`flex items-center gap-3 px-3 py-2 w-full text-red-400 hover:text-red-300 transition-colors rounded-lg hover:bg-red-950/30 ${
            collapsed ? 'lg:justify-center' : ''
          }`}
        >
          <LogOut size={18} />
          <span className={`text-sm ${collapsed ? 'lg:hidden' : ''}`}>
            {t('sidebar.nav.logout')}
          </span>
        </button>
      </div>
    </aside>
  );
};

export default Sidebar;
