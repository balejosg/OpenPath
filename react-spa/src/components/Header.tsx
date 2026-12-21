import React, { useEffect, useRef, useState } from 'react';
import { Bell, Menu, Search, ShieldCheck, Loader2 } from 'lucide-react';
import { useCurrentUser, getRoleDisplayLabel } from '../hooks/useCurrentUser';
import { usePendingDomainRequests } from '../hooks/usePendingDomainRequests';
import { useT } from '../i18n/product-i18n';
import { getRequestDisplayName } from '../lib/local-access-request';

const MAX_LISTED_PENDING_DOMAIN_REQUESTS = 5;

interface HeaderProps {
  onMenuClick: () => void;
  title: string;
  /**
   * Opens the approval flow. Called with a request id when the user picks one pending
   * request from the bell, or without one for "view all". When omitted, the bell shows
   * no pending requests (the user cannot review them).
   */
  onOpenPendingRequests?: (requestId?: string) => void;
  /**
   * Opens a classroom's Applications tab for a pending application request picked from
   * the bell. When omitted, those entries fall back to onOpenPendingRequests().
   */
  onOpenAppRequest?: (classroomId: string) => void;
}

const Header: React.FC<HeaderProps> = ({
  onMenuClick,
  title,
  onOpenPendingRequests,
  onOpenAppRequest,
}) => {
  const { user, loading: userLoading } = useCurrentUser();
  const t = useT();
  const canReviewRequests = onOpenPendingRequests !== undefined;
  const {
    requests: pendingRequests,
    appRequests: pendingAppRequests = [],
    count: pendingCount,
  } = usePendingDomainRequests(canReviewRequests);
  const [notificationsOpen, setNotificationsOpen] = useState(false);
  const notificationsRef = useRef<HTMLDivElement>(null);

  useEffect(() => {
    if (!notificationsOpen) return;

    const handlePointerDown = (event: MouseEvent) => {
      if (!notificationsRef.current?.contains(event.target as Node)) {
        setNotificationsOpen(false);
      }
    };
    const handleKeyDown = (event: KeyboardEvent) => {
      if (event.key === 'Escape') setNotificationsOpen(false);
    };

    document.addEventListener('mousedown', handlePointerDown);
    document.addEventListener('keydown', handleKeyDown);
    return () => {
      document.removeEventListener('mousedown', handlePointerDown);
      document.removeEventListener('keydown', handleKeyDown);
    };
  }, [notificationsOpen]);

  const openPendingRequests = (requestId?: string) => {
    setNotificationsOpen(false);
    onOpenPendingRequests?.(requestId);
  };

  const openAppRequest = (classroomId: string) => {
    setNotificationsOpen(false);
    if (onOpenAppRequest) {
      onOpenAppRequest(classroomId);
    } else {
      onOpenPendingRequests?.();
    }
  };

  const bellLabel =
    pendingCount > 0
      ? t('header.pendingRequests.count', { count: pendingCount })
      : t('header.pendingRequests.none');
  const listedRequests = [
    ...pendingRequests.slice(0, MAX_LISTED_PENDING_DOMAIN_REQUESTS).map((request) => ({
      key: `domain-${request.id}`,
      open: () => openPendingRequests(request.id),
      title: getRequestDisplayName(request.domain, t),
      subtitle: request.requesterEmail,
    })),
    ...pendingAppRequests.map((request) => ({
      key: `app-${request.id}`,
      open: () => openAppRequest(request.classroomId),
      title: request.productName,
      subtitle: request.displayName,
    })),
  ];

  return (
    <header className="h-16 bg-white border-b border-slate-200 sticky top-0 z-30 px-4 md:px-8 flex items-center justify-between shadow-sm">
      <div className="flex items-center gap-4">
        <button
          onClick={onMenuClick}
          aria-label={t('header.openMenu')}
          className="md:hidden p-2 text-slate-500 hover:text-slate-900 rounded-lg hover:bg-slate-100"
        >
          <Menu size={24} />
        </button>
        <div>
          <h1 className="text-xl font-semibold text-slate-800 tracking-tight">{title}</h1>
        </div>
      </div>

      <div className="flex items-center gap-6">
        {/* Search - Subtle & Functional */}
        <div className="hidden md:flex items-center bg-slate-50 border border-slate-200 rounded-lg px-3 py-1.5 focus-within:ring-2 focus-within:ring-blue-100 focus-within:border-blue-400 transition-all w-64">
          <Search size={16} className="text-slate-400" />
          <input
            type="text"
            placeholder={t('header.search')}
            className="bg-transparent border-none outline-none text-sm text-slate-700 ml-2 w-full placeholder-slate-400"
          />
        </div>

        {/* Security indicator: only claim a secure connection when the browser says so. */}
        {window.isSecureContext ? (
          <div className="hidden lg:flex items-center gap-2 px-3 py-1 bg-green-50 border border-green-200 rounded-full">
            <ShieldCheck size={14} className="text-green-600" />
            <span className="text-xs font-medium text-green-700">
              {t('header.secureConnection')}
            </span>
          </div>
        ) : null}

        <div className="h-6 w-[1px] bg-slate-200 hidden sm:block"></div>

        {/* User */}
        <div className="flex items-center gap-4">
          {canReviewRequests ? (
            <div className="relative" ref={notificationsRef}>
              <button
                type="button"
                onClick={() => setNotificationsOpen((open) => !open)}
                aria-label={bellLabel}
                aria-haspopup="true"
                aria-expanded={notificationsOpen}
                title={bellLabel}
                className="relative text-slate-400 hover:text-blue-600 transition-colors"
              >
                <Bell size={20} />
                {pendingCount > 0 && (
                  <span
                    data-testid="header-pending-requests-badge"
                    className="absolute -top-1.5 -right-2 min-w-[1.125rem] h-[1.125rem] px-1 rounded-full bg-red-500 text-white text-[10px] font-bold leading-[1.125rem] text-center"
                  >
                    {pendingCount > 99 ? '99+' : pendingCount}
                  </span>
                )}
              </button>

              {notificationsOpen && (
                <div
                  role="dialog"
                  aria-label={t('header.pendingRequests.title')}
                  className="absolute right-0 mt-3 w-80 bg-white border border-slate-200 rounded-lg shadow-lg z-40 overflow-hidden"
                >
                  <div className="px-4 py-2.5 border-b border-slate-100 text-sm font-semibold text-slate-700">
                    {t('header.pendingRequests.title')}
                  </div>
                  {listedRequests.length === 0 ? (
                    <p className="px-4 py-4 text-sm text-slate-500">
                      {t('header.pendingRequests.none')}
                    </p>
                  ) : (
                    <ul className="max-h-80 overflow-y-auto divide-y divide-slate-100">
                      {listedRequests.map((request) => (
                        <li key={request.key}>
                          <button
                            type="button"
                            onClick={request.open}
                            className="w-full text-left px-4 py-2.5 hover:bg-slate-50 focus:bg-slate-50 outline-none"
                          >
                            <p className="text-sm font-medium text-slate-800 truncate">
                              {request.title}
                            </p>
                            <p className="text-xs text-slate-500 truncate">{request.subtitle}</p>
                          </button>
                        </li>
                      ))}
                    </ul>
                  )}
                  {pendingRequests.length > 0 ? (
                    <button
                      type="button"
                      onClick={() => openPendingRequests()}
                      className="w-full px-4 py-2.5 border-t border-slate-100 text-sm font-medium text-blue-600 hover:bg-blue-50 text-center"
                    >
                      {t('header.pendingRequests.viewAll')}
                    </button>
                  ) : null}
                </div>
              )}
            </div>
          ) : (
            <span className="text-slate-300" title={t('header.notifications')}>
              <Bell size={20} />
            </span>
          )}

          <div className="flex items-center gap-3">
            {userLoading ? (
              <Loader2 size={20} className="animate-spin text-slate-400" />
            ) : (
              <>
                <div className="w-8 h-8 bg-blue-100 text-blue-700 rounded-full flex items-center justify-center text-sm font-bold border border-blue-200">
                  {user?.initials ?? '??'}
                </div>
                <div className="text-sm hidden md:block">
                  <p className="font-medium text-slate-700 leading-none">
                    {user?.name ?? t('header.userFallback')}
                  </p>
                  <p className="text-xs text-slate-500 mt-0.5">
                    {user?.primaryRole
                      ? getRoleDisplayLabel(user.primaryRole, t)
                      : t('header.noRoleFallback')}
                  </p>
                </div>
              </>
            )}
          </div>
        </div>
      </div>
    </header>
  );
};

export default Header;
