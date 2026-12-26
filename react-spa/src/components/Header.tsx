import React, { useEffect, useRef, useState } from 'react';
import { Bell, Menu, Loader2 } from 'lucide-react';
import { useCurrentUser, getRoleDisplayLabel } from '../hooks/useCurrentUser';
import { usePendingDomainRequests } from '../hooks/usePendingDomainRequests';
import { useT } from '../i18n/product-i18n';
import { getRequestDisplayName } from '../lib/local-access-request';
import { getRequestRequesterName } from '../lib/request-requester';

const MAX_LISTED_PENDING_DOMAIN_REQUESTS = 5;

interface HeaderProps {
  onMenuClick: () => void;
  title: string;
  /** Short text shown under the title to say which context the user is working in. */
  contextLabel?: string;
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
  contextLabel,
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
      subtitle: getRequestRequesterName(request, t),
    })),
    ...pendingAppRequests.map((request) => ({
      key: `app-${request.id}`,
      open: () => openAppRequest(request.classroomId),
      title: request.productName,
      subtitle: request.displayName,
    })),
  ];

  return (
    <header className="h-16 bg-white border-b border-slate-200 sticky top-0 z-30 px-4 md:px-8 flex items-center justify-between gap-4 shadow-sm">
      <div className="flex min-w-0 flex-1 items-center gap-4">
        <button
          onClick={(event) => {
            // Safari does not focus a tapped button; the drawer returns focus to it on closing.
            event.currentTarget.focus();
            onMenuClick();
          }}
          aria-label={t('header.openMenu')}
          className="shrink-0 lg:hidden p-2 text-slate-500 hover:text-slate-900 rounded-lg hover:bg-slate-100"
        >
          <Menu size={24} />
        </button>
        <div className="min-w-0">
          <h1
            title={title}
            className="truncate text-xl font-semibold text-slate-800 tracking-tight"
          >
            {title}
          </h1>
          {contextLabel ? (
            <p
              data-testid="header-context-label"
              className="max-w-[12rem] truncate text-xs text-slate-500 md:max-w-xs"
            >
              {contextLabel}
            </p>
          ) : null}
        </div>
      </div>

      <div className="flex items-center gap-6">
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
                className="relative p-2 rounded-lg text-slate-400 hover:bg-slate-100 hover:text-blue-600 transition-colors"
              >
                <Bell size={20} />
                {pendingCount > 0 && (
                  <span
                    data-testid="header-pending-requests-badge"
                    className="absolute top-0 right-0 min-w-[1.125rem] h-[1.125rem] px-1 rounded-full bg-red-500 text-white text-[10px] font-bold leading-[1.125rem] text-center"
                  >
                    {pendingCount > 99 ? '99+' : pendingCount}
                  </span>
                )}
              </button>

              {notificationsOpen && (
                <div
                  role="dialog"
                  aria-label={t('header.pendingRequests.title')}
                  className="fixed inset-x-2 top-16 sm:absolute sm:inset-x-auto sm:top-auto sm:right-0 sm:mt-3 sm:w-80 bg-white border border-slate-200 rounded-lg shadow-lg z-40 overflow-hidden"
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
