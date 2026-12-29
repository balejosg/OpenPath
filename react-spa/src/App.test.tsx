import React, { useEffect, useState } from 'react';
import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import App from './App';

const testDoubles = vi.hoisted(() => ({
  classroomPropsSpy: vi.fn(),
  isAdmin: vi.fn(),
  isAuthenticated: vi.fn(),
  logout: vi.fn(),
  onAuthChange: vi.fn(),
  usePendingDomainRequests: vi.fn(),
}));

vi.mock('./hooks/usePendingDomainRequests', () => ({
  usePendingDomainRequests: (enabled: boolean): unknown =>
    testDoubles.usePendingDomainRequests(enabled),
}));

vi.mock('./lib/auth', () => ({
  isAdmin: (): unknown => testDoubles.isAdmin(),
  isAuthenticated: (): unknown => testDoubles.isAuthenticated(),
  logout: (): unknown => testDoubles.logout(),
  onAuthChange: (listener: () => void): unknown => testDoubles.onAuthChange(listener),
}));

vi.mock('./components/Header', () => ({
  default: ({
    title,
    onMenuClick,
    onOpenAppRequest,
  }: {
    title: string;
    onMenuClick: () => void;
    onOpenAppRequest?: (classroomId: string) => void;
  }) => (
    <div>
      <h1>{title}</h1>
      <button onClick={onMenuClick}>Abrir menu</button>
      <button onClick={() => onOpenAppRequest?.('classroom-2')}>Aviso de aplicacion</button>
    </div>
  ),
}));

vi.mock('./components/Sidebar', () => ({
  default: ({
    setActiveTab,
    onToggleCollapse,
    onClose,
    collapsed,
    badges,
  }: {
    setActiveTab: (tab: string) => void;
    onToggleCollapse?: () => void;
    onClose?: () => void;
    collapsed?: boolean;
    badges?: Record<string, number>;
  }) => (
    <nav data-collapsed={String(collapsed)} data-badges={JSON.stringify(badges)}>
      <button onClick={() => setActiveTab('dashboard')}>Ir dashboard</button>
      <button onClick={() => setActiveTab('classrooms')}>Ir aulas</button>
      <button onClick={() => setActiveTab('groups')}>Ir grupos</button>
      <button onClick={() => setActiveTab('users')}>Ir usuarios</button>
      <button onClick={() => setActiveTab('domains')}>Ir dominios</button>
      <button onClick={() => setActiveTab('settings')}>Ir configuracion</button>
      <button onClick={() => onToggleCollapse?.()}>Plegar barra</button>
      <button onClick={() => onClose?.()}>Cerrar cajon</button>
    </nav>
  ),
}));

vi.mock('./views/Dashboard', () => ({
  default: ({
    onNavigateToClassroom,
    onNavigateToGroups,
    onNavigateToRules,
    onNavigateToDomainRequests,
  }: {
    onNavigateToGroups?: () => void;
    onNavigateToRules?: () => void;
    onNavigateToDomainRequests?: (options?: unknown) => void;
    onNavigateToClassroom?: (
      classroom: { id: string; name: string },
      tab?: 'machines' | 'apps'
    ) => void;
  }) => (
    <>
      <div>
        Dashboard legacy props {String(onNavigateToGroups !== undefined)}{' '}
        {String(onNavigateToRules !== undefined)}
      </div>
      <button
        onClick={() =>
          onNavigateToClassroom?.({
            id: 'classroom-3',
            name: 'Informatica 3',
          })
        }
      >
        Abrir Informatica 3
      </button>
      <button
        onClick={() =>
          onNavigateToClassroom?.(
            {
              id: 'classroom-3',
              name: 'Informatica 3',
            },
            'machines'
          )
        }
      >
        Abrir equipos Informatica 3
      </button>
      <button
        onClick={() =>
          onNavigateToClassroom?.(
            {
              id: 'classroom-3',
              name: 'Informatica 3',
            },
            'apps'
          )
        }
      >
        Abrir apps Informatica 3
      </button>
      <button onClick={() => onNavigateToDomainRequests?.()}>Tarjeta solicitudes</button>
      <button onClick={() => onNavigateToDomainRequests?.({ scope: 'all' })}>
        Solicitudes todas
      </button>
      <button onClick={(event) => onNavigateToDomainRequests?.(event)}>Solicitudes evento</button>
    </>
  ),
}));

vi.mock('./views/Classrooms', () => ({
  default: ({
    initialSelectedClassroomId = null,
    onInitialSelectedClassroomIdConsumed,
    initialDetailTab,
    openClassroomId,
    onOpenClassroom,
    onCloseDetail,
  }: {
    initialSelectedClassroomId?: string | null;
    onInitialSelectedClassroomIdConsumed?: () => void;
    initialDetailTab?: { tab: string } | null;
    openClassroomId?: string | null;
    onOpenClassroom?: (classroomId: string) => void;
    onCloseDetail?: () => void;
  }) => {
    const [mountedSelection] = useState(initialSelectedClassroomId);
    const [selection, setSelection] = useState(initialSelectedClassroomId);
    // Like the view, the open classroom is the selected one.
    const asked = openClassroomId ?? initialSelectedClassroomId;
    const [detailTab, setDetailTab] = useState(initialDetailTab?.tab ?? null);
    if (asked !== null && asked !== selection) {
      setSelection(asked);
    }
    if (initialDetailTab && initialDetailTab.tab !== detailTab) {
      setDetailTab(initialDetailTab.tab);
    }

    useEffect(() => {
      if (initialSelectedClassroomId !== null) {
        onInitialSelectedClassroomIdConsumed?.();
      }
    }, [initialSelectedClassroomId, onInitialSelectedClassroomIdConsumed]);

    testDoubles.classroomPropsSpy({
      initialSelectedClassroomId,
      openClassroomId,
    });

    return (
      <div>
        <div>Classrooms {mountedSelection ?? 'none'}</div>
        <div>Screen {openClassroomId ? 'detail' : 'list'}</div>
        <div>Selected {selection ?? 'none'}</div>
        <div>Tab {detailTab ?? 'default'}</div>
        <button onClick={() => onOpenClassroom?.('classroom-1')}>Tocar aula 1</button>
        <button onClick={() => onOpenClassroom?.('classroom-2')}>Tocar aula 2</button>
        <button onClick={onCloseDetail}>Volver a la lista</button>
      </div>
    );
  },
}));

vi.mock('./views/TeacherDashboard', () => ({
  default: () => <div>Teacher dashboard</div>,
}));

vi.mock('./views/Groups', () => ({
  default: ({
    onNavigateToRules,
  }: {
    onNavigateToRules?: (group: { id: string; name: string }) => void;
  }) => (
    <div>
      <div>Groups</div>
      <button
        onClick={() =>
          onNavigateToRules?.({
            id: 'group-1',
            name: 'Grupo 1',
          })
        }
      >
        Abrir reglas grupo 1
      </button>
    </div>
  ),
}));

vi.mock('./views/Users', () => ({
  default: () => <div>Users</div>,
}));

vi.mock('./views/Login', () => ({
  default: ({
    onLogin,
    onNavigateToRegister,
    onNavigateToForgot,
  }: {
    onLogin?: () => void;
    onNavigateToRegister?: () => void;
    onNavigateToForgot?: () => void;
  }) => (
    <div>
      <div>Login</div>
      <button onClick={() => onLogin?.()}>Completar login</button>
      <button onClick={() => onNavigateToRegister?.()}>A registro</button>
      <button onClick={() => onNavigateToForgot?.()}>A recuperar</button>
    </div>
  ),
}));

vi.mock('./views/Register', () => ({
  default: ({
    onRegister,
    onNavigateToLogin,
  }: {
    onRegister?: () => void;
    onNavigateToLogin?: () => void;
  }) => (
    <div>
      <div>Register</div>
      <button onClick={() => onRegister?.()}>Completar registro</button>
      <button onClick={() => onNavigateToLogin?.()}>A login</button>
    </div>
  ),
}));

vi.mock('./views/ForgotPassword', () => ({
  default: ({
    onNavigateToLogin,
    onNavigateToReset,
  }: {
    onNavigateToLogin?: () => void;
    onNavigateToReset?: () => void;
  }) => (
    <div>
      <div>ForgotPassword</div>
      <button onClick={() => onNavigateToLogin?.()}>Recuperar a login</button>
      <button onClick={() => onNavigateToReset?.()}>A reset</button>
    </div>
  ),
}));

vi.mock('./views/ResetPassword', () => ({
  default: ({
    onNavigateToLogin,
    onNavigateToForgot,
  }: {
    onNavigateToLogin?: () => void;
    onNavigateToForgot?: () => void;
  }) => (
    <div>
      <div>ResetPassword</div>
      <button onClick={() => onNavigateToLogin?.()}>Reset a login</button>
      <button onClick={() => onNavigateToForgot?.()}>Reset a forgot</button>
    </div>
  ),
}));

vi.mock('./views/Settings', () => ({
  default: () => <div>Settings view</div>,
}));

vi.mock('./views/DomainRequests', () => ({
  default: ({ initialScope }: { initialScope?: 'all' }) => (
    <div>
      <div>DomainRequests</div>
      <div>Scope {initialScope ?? 'normal'}</div>
    </div>
  ),
}));

vi.mock('./views/RulesManager', () => ({
  default: () => <div>RulesManager</div>,
}));

describe('App', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    window.history.pushState(null, '', '/');
    testDoubles.isAdmin.mockReturnValue(true);
    testDoubles.isAuthenticated.mockReturnValue(true);
    testDoubles.onAuthChange.mockReturnValue(() => undefined);
    testDoubles.usePendingDomainRequests.mockReturnValue({
      requests: [],
      appRequests: [],
      count: 0,
      loading: false,
    });
    window.localStorage.clear();
  });

  it('navigates from the dashboard to requests and does not pass retired dashboard props', () => {
    render(<App />);

    expect(screen.getByText('Dashboard legacy props false false')).toBeInTheDocument();

    fireEvent.click(screen.getByText('Tarjeta solicitudes'));
    expect(screen.getByText('DomainRequests')).toBeInTheDocument();
    expect(screen.getByText('Scope normal')).toBeInTheDocument();
  });

  it('opens a classroom from the dashboard with machines, apps or no tab and can ask again', async () => {
    render(<App />);

    fireEvent.click(screen.getByText('Abrir equipos Informatica 3'));
    await waitFor(() => {
      expect(window.location.pathname).toBe('/classrooms/classroom-3');
      expect(screen.getByText('Tab machines')).toBeInTheDocument();
    });

    fireEvent.click(screen.getByText('Ir dashboard'));
    fireEvent.click(screen.getByText('Abrir apps Informatica 3'));
    await waitFor(() => {
      expect(screen.getByText('Tab apps')).toBeInTheDocument();
    });

    fireEvent.click(screen.getByText('Ir dashboard'));
    fireEvent.click(screen.getByText('Abrir apps Informatica 3'));
    await waitFor(() => {
      expect(screen.getByText('Tab apps')).toBeInTheDocument();
    });

    fireEvent.click(screen.getByText('Ir dashboard'));
    fireEvent.click(screen.getByText('Abrir Informatica 3'));
    await waitFor(() => {
      expect(window.location.pathname).toBe('/classrooms/classroom-3');
      expect(screen.getByText('Tab default')).toBeInTheDocument();
    });
  });

  it('opens requests on All from the dashboard and comes back to normal from the sidebar', async () => {
    render(<App />);

    fireEvent.click(screen.getByText('Solicitudes todas'));
    await waitFor(() => {
      expect(window.location.pathname).toBe('/domain-requests');
      expect(screen.getByText('Scope all')).toBeInTheDocument();
    });

    fireEvent.click(screen.getByText('Ir dashboard'));
    fireEvent.click(screen.getByText('Ir dominios'));
    await waitFor(() => {
      expect(screen.getByText('Scope normal')).toBeInTheDocument();
    });
  });

  it('only honours the exact all scope and forgets it when a classroom opens', async () => {
    render(<App />);

    fireEvent.click(screen.getByText('Solicitudes evento'));
    await waitFor(() => {
      expect(screen.getByText('Scope normal')).toBeInTheDocument();
    });

    fireEvent.click(screen.getByText('Ir dashboard'));
    fireEvent.click(screen.getByText('Solicitudes todas'));
    await waitFor(() => {
      expect(screen.getByText('Scope all')).toBeInTheDocument();
    });

    fireEvent.click(screen.getByText('Aviso de aplicacion'));
    await waitFor(() => {
      expect(window.location.pathname).toBe('/classrooms/classroom-2');
      expect(screen.getByText('Tab apps')).toBeInTheDocument();
    });

    fireEvent.click(screen.getByText('Ir dominios'));
    await waitFor(() => {
      expect(screen.getByText('Scope normal')).toBeInTheDocument();
    });
  });

  it('passes the pending domain request count to the sidebar', () => {
    testDoubles.usePendingDomainRequests.mockReturnValue({
      requests: [{ id: 'r1' }, { id: 'r2' }],
      appRequests: [{ id: 'a1' }],
      count: 3,
      loading: false,
    });

    render(<App />);

    expect(screen.getByRole('navigation')).toHaveAttribute('data-badges', '{"domains":2}');
    expect(testDoubles.usePendingDomainRequests).toHaveBeenCalledWith(true);
  });

  it('does not query pending requests for non-admins', () => {
    testDoubles.isAdmin.mockReturnValue(false);

    render(<App />);

    expect(testDoubles.usePendingDomainRequests).not.toHaveBeenCalledWith(true);
  });

  it('remembers the collapsed sidebar across reloads', () => {
    const { unmount } = render(<App />);
    fireEvent.click(screen.getByText('Plegar barra'));
    unmount();

    render(<App />);

    expect(screen.getByRole('navigation')).toHaveAttribute('data-collapsed', 'true');
  });

  it('keeps working when storage is unavailable', () => {
    const getItem = vi.spyOn(window.localStorage, 'getItem').mockImplementation(() => {
      throw new Error('denied');
    });
    const setItem = vi.spyOn(window.localStorage, 'setItem').mockImplementation(() => {
      throw new Error('denied');
    });

    render(<App />);
    fireEvent.click(screen.getByText('Plegar barra'));

    expect(screen.getByRole('navigation')).toHaveAttribute('data-collapsed', 'true');
    getItem.mockRestore();
    setItem.mockRestore();
  });

  it('opens the classrooms view with the classroom selected from the dashboard and updates the route', async () => {
    render(<App />);

    fireEvent.click(screen.getByText('Abrir Informatica 3'));

    await waitFor(() => {
      expect(screen.getByText('Classroom management')).toBeInTheDocument();
      expect(screen.getByText('Selected classroom-3')).toBeInTheDocument();
      expect(window.location.pathname).toBe('/classrooms/classroom-3');
      expect(screen.getByText('Screen detail')).toBeInTheDocument();
    });

    expect(testDoubles.classroomPropsSpy).toHaveBeenCalledWith({
      initialSelectedClassroomId: null,
      openClassroomId: 'classroom-3',
    });
  });

  it('clears the one-shot classroom selection after it is consumed', async () => {
    render(<App />);

    fireEvent.click(screen.getByText('Abrir Informatica 3'));

    await waitFor(() => {
      expect(screen.getByText('Selected classroom-3')).toBeInTheDocument();
    });

    fireEvent.click(screen.getByText('Ir dashboard'));

    await waitFor(() => {
      expect(screen.getByText('Abrir Informatica 3')).toBeInTheDocument();
      expect(window.location.pathname).toBe('/');
    });

    fireEvent.click(screen.getByText('Ir aulas'));

    await waitFor(() => {
      expect(screen.getByText('Selected none')).toBeInTheDocument();
      expect(window.location.pathname).toBe('/classrooms');
    });
  });

  describe('classroom routes', () => {
    const renderAt = (path: string, state: unknown = null) => {
      window.history.pushState(state, '', path);
      return render(<App />);
    };
    const goBack = async (path: string) => {
      window.history.back();
      await waitFor(() => {
        expect(window.location.pathname).toBe(path);
      });
    };

    it('opens the detail named by the path on load', async () => {
      renderAt('/classrooms/classroom-2');

      expect(await screen.findByText('Selected classroom-2')).toBeInTheDocument();
      expect(screen.getByText('Screen detail')).toBeInTheDocument();
      expect(window.location.pathname).toBe('/classrooms/classroom-2');
    });

    it('keeps the detail path while logged out and opens it after signing in', async () => {
      testDoubles.isAuthenticated.mockReturnValue(false);
      renderAt('/classrooms/classroom-2');
      expect(window.location.pathname).toBe('/classrooms/classroom-2');

      fireEvent.click(screen.getByText('Completar login'));

      expect(await screen.findByText('Selected classroom-2')).toBeInTheDocument();
      expect(screen.getByText('Screen detail')).toBeInTheDocument();
      expect(window.location.pathname).toBe('/classrooms/classroom-2');
    });

    it('treats a malformed id as the list', () => {
      renderAt('/classrooms/%E0%A4%A');

      expect(screen.getByText('Screen list')).toBeInTheDocument();
      expect(screen.getByText('Selected none')).toBeInTheDocument();
    });

    it('pushes an entry from the list, replaces it between classrooms and goes back', async () => {
      renderAt('/classrooms');
      const entries = window.history.length;

      fireEvent.click(screen.getByText('Tocar aula 1'));
      expect(window.location.pathname).toBe('/classrooms/classroom-1');
      expect(screen.getByText('Screen detail')).toBeInTheDocument();
      expect(window.history.length).toBe(entries + 1);

      fireEvent.click(screen.getByText('Tocar aula 2'));
      expect(window.location.pathname).toBe('/classrooms/classroom-2');
      expect(window.history.length).toBe(entries + 1);

      const back = vi.spyOn(window.history, 'back');
      fireEvent.click(screen.getByText('Volver a la lista'));
      expect(screen.getByText('Screen list')).toBeInTheDocument();
      expect(back).toHaveBeenCalledTimes(1);
      await waitFor(() => {
        expect(window.location.pathname).toBe('/classrooms');
      });
      back.mockRestore();
    });

    it('follows Back and Forward between the list and the detail', async () => {
      renderAt('/classrooms');
      fireEvent.click(screen.getByText('Tocar aula 2'));

      await goBack('/classrooms');
      expect(await screen.findByText('Screen list')).toBeInTheDocument();

      window.history.forward();
      expect(await screen.findByText('Screen detail')).toBeInTheDocument();
      expect(screen.getByText('Selected classroom-2')).toBeInTheDocument();
      expect(window.location.pathname).toBe('/classrooms/classroom-2');
    });

    it('replaces a deep link with the list when closing it', () => {
      renderAt('/classrooms/classroom-2');
      const entries = window.history.length;
      const back = vi.spyOn(window.history, 'back');

      fireEvent.click(screen.getByText('Volver a la lista'));

      expect(back).not.toHaveBeenCalled();
      expect(window.location.pathname).toBe('/classrooms');
      expect(window.history.length).toBe(entries);
      expect(screen.getByText('Screen list')).toBeInTheDocument();
      back.mockRestore();
    });

    it('goes back from a reloaded detail that was opened from the list', () => {
      renderAt('/classrooms/classroom-2', { classroomFromList: true });
      const back = vi.spyOn(window.history, 'back').mockImplementation(() => undefined);

      fireEvent.click(screen.getByText('Volver a la lista'));

      expect(back).toHaveBeenCalledTimes(1);
      back.mockRestore();
    });

    it('leaves the list path alone when the view closes a detail that is not open', () => {
      renderAt('/classrooms');
      const back = vi.spyOn(window.history, 'back');
      const replace = vi.spyOn(window.history, 'replaceState');

      fireEvent.click(screen.getByText('Volver a la lista'));

      expect(back).not.toHaveBeenCalled();
      expect(replace).not.toHaveBeenCalled();
      back.mockRestore();
      replace.mockRestore();
    });

    it('replaces a detail reached from another section with the list', async () => {
      renderAt('/classrooms');
      fireEvent.click(screen.getByText('Ir dashboard'));
      fireEvent.click(screen.getByText('Abrir Informatica 3'));
      expect(await screen.findByText('Screen detail')).toBeInTheDocument();
      const entries = window.history.length;
      const back = vi.spyOn(window.history, 'back');

      fireEvent.click(screen.getByText('Volver a la lista'));

      expect(back).not.toHaveBeenCalled();
      expect(window.location.pathname).toBe('/classrooms');
      expect(window.history.length).toBe(entries);
      expect(screen.getByText('Screen list')).toBeInTheDocument();
      back.mockRestore();
    });

    it('shows the list when Classrooms is pressed with a detail open', () => {
      renderAt('/classrooms/classroom-2');

      fireEvent.click(screen.getByText('Ir aulas'));

      expect(window.location.pathname).toBe('/classrooms');
      expect(screen.getByText('Screen list')).toBeInTheDocument();
    });

    it('opens the applications tab of the classroom named by a request', () => {
      renderAt('/classrooms');
      const back = vi.spyOn(window.history, 'back').mockImplementation(() => undefined);

      fireEvent.click(screen.getByText('Aviso de aplicacion'));

      expect(window.location.pathname).toBe('/classrooms/classroom-2');
      expect(screen.getByText('Screen detail')).toBeInTheDocument();
      expect(screen.getByText('Selected classroom-2')).toBeInTheDocument();
      expect(screen.getByText('Tab apps')).toBeInTheDocument();
      fireEvent.click(screen.getByText('Volver a la lista'));
      expect(back).toHaveBeenCalledTimes(1);
      back.mockRestore();
    });

    it('replaces the open classroom with the one of a request', () => {
      renderAt('/classrooms/classroom-1');
      const entries = window.history.length;

      fireEvent.click(screen.getByText('Aviso de aplicacion'));

      expect(window.location.pathname).toBe('/classrooms/classroom-2');
      expect(screen.getByText('Selected classroom-2')).toBeInTheDocument();
      expect(window.history.length).toBe(entries);
    });
  });

  it('applies desktop viewport containment only to the classrooms shell', async () => {
    render(<App />);

    fireEvent.click(screen.getByText('Ir aulas'));

    await waitFor(() => {
      expect(screen.getByText('Classrooms none')).toBeInTheDocument();
    });

    expect(screen.getByTestId('openpath-shell-root')).toHaveClass('xl:h-screen');
    expect(screen.getByTestId('openpath-shell-root')).toHaveClass('xl:overflow-hidden');
    expect(screen.getByTestId('openpath-shell-content')).toHaveClass('xl:h-full');
    expect(screen.getByTestId('openpath-shell-content')).toHaveClass('xl:min-h-0');
    expect(screen.getByTestId('openpath-shell-content')).toHaveClass('xl:overflow-hidden');
    expect(screen.getByTestId('openpath-shell-main')).toHaveClass('overflow-y-auto');
    expect(screen.getByTestId('openpath-shell-main')).toHaveClass('xl:min-h-0');
    expect(screen.getByTestId('openpath-shell-main')).toHaveClass('xl:overflow-hidden');
    expect(screen.getByTestId('openpath-shell-content-wrapper')).toHaveClass('xl:h-full');
    expect(screen.getByTestId('openpath-shell-content-wrapper')).toHaveClass('xl:min-h-0');

    fireEvent.click(screen.getByText('Ir configuracion'));

    await waitFor(() => {
      expect(screen.getByText('Settings view')).toBeInTheDocument();
    });

    expect(screen.getByTestId('openpath-shell-root')).not.toHaveClass('xl:h-screen');
    expect(screen.getByTestId('openpath-shell-root')).not.toHaveClass('xl:overflow-hidden');
    expect(screen.getByTestId('openpath-shell-content')).not.toHaveClass('xl:h-screen');
    expect(screen.getByTestId('openpath-shell-content')).not.toHaveClass('xl:overflow-hidden');
    expect(screen.getByTestId('openpath-shell-main')).toHaveClass('overflow-y-auto');
  });

  it('renders auth views from unauthenticated routes and allows moving between them', () => {
    testDoubles.isAuthenticated.mockReturnValue(false);
    window.history.pushState(null, '', '/register');

    render(<App />);

    expect(screen.getByText('Register')).toBeInTheDocument();

    fireEvent.click(screen.getByText('A login'));
    expect(screen.getByText('Login')).toBeInTheDocument();

    fireEvent.click(screen.getByText('A recuperar'));
    expect(screen.getByText('ForgotPassword')).toBeInTheDocument();

    fireEvent.click(screen.getByText('A reset'));
    expect(screen.getByText('ResetPassword')).toBeInTheDocument();

    fireEvent.click(screen.getByText('Reset a login'));
    expect(screen.getByText('Login')).toBeInTheDocument();
  });

  it('enters the authenticated app after completing login or registration', async () => {
    testDoubles.isAuthenticated.mockReturnValue(false);
    window.history.pushState(null, '', '/login');

    const { unmount } = render(<App />);

    fireEvent.click(screen.getByText('Completar login'));

    await waitFor(() => {
      expect(screen.getByText('Overview')).toBeInTheDocument();
      expect(window.location.pathname).toBe('/');
    });

    unmount();

    testDoubles.isAuthenticated.mockReturnValue(false);
    window.history.pushState(null, '', '/register');

    render(<App />);
    fireEvent.click(screen.getByText('Completar registro'));

    await waitFor(() => {
      expect(screen.getByText('Overview')).toBeInTheDocument();
      expect(window.location.pathname).toBe('/');
    });
  });

  it('updates titles for admin sections, rules manager, and settings', () => {
    render(<App />);

    fireEvent.click(screen.getByText('Ir grupos'));
    expect(screen.getByRole('heading', { name: 'Groups' })).toBeInTheDocument();

    fireEvent.click(screen.getByText('Abrir reglas grupo 1'));
    expect(screen.getByText('Rules: Grupo 1')).toBeInTheDocument();
    expect(screen.getByText('RulesManager')).toBeInTheDocument();

    fireEvent.click(screen.getByText('Ir usuarios'));
    expect(screen.getByText('User administration')).toBeInTheDocument();
    expect(screen.getByText('Users')).toBeInTheDocument();

    fireEvent.click(screen.getByText('Ir dominios'));
    expect(screen.getByText('Unblock requests')).toBeInTheDocument();
    expect(screen.getByText('DomainRequests')).toBeInTheDocument();

    fireEvent.click(screen.getByText('Ir configuracion'));
    expect(screen.getByRole('heading', { name: 'Settings' })).toBeInTheDocument();
    expect(screen.getByText('Settings view')).toBeInTheDocument();
  });

  it('collapses the desktop content offset when the sidebar collapse control is toggled', async () => {
    render(<App />);

    const content = screen.getByTestId('openpath-shell-content');
    expect(content).toHaveClass('lg:ml-64');
    expect(content).not.toHaveClass('lg:ml-16');

    fireEvent.click(screen.getByText('Plegar barra'));

    await waitFor(() => {
      const next = screen.getByTestId('openpath-shell-content');
      expect(next).toHaveClass('lg:ml-16');
      expect(next).not.toHaveClass('lg:ml-64');
    });
  });

  it('lets the content column shrink so wide children scroll in their own box', () => {
    render(<App />);

    expect(screen.getByTestId('openpath-shell-content')).toHaveClass('min-w-0');
  });

  it.each(['Cerrar cajon', 'Ir grupos'])('closes the mobile drawer from "%s"', (control) => {
    const { container } = render(<App />);
    const overlay = () => container.querySelector('div.fixed.inset-0.bg-slate-900\\/50');

    fireEvent.click(screen.getByText('Abrir menu'));
    expect(overlay()).toHaveClass('lg:hidden');

    fireEvent.click(screen.getByText(control));
    expect(overlay()).toBeNull();
  });

  it('falls back to teacher views for protected admin tabs and toggles the mobile overlay', async () => {
    testDoubles.isAdmin.mockReturnValue(false);
    const { container } = render(<App />);

    expect(screen.getByText('My dashboard')).toBeInTheDocument();
    expect(screen.getByText('Teacher dashboard')).toBeInTheDocument();

    fireEvent.click(screen.getByText('Ir usuarios'));
    expect(screen.getByText('My dashboard')).toBeInTheDocument();
    expect(screen.getByText('Teacher dashboard')).toBeInTheDocument();

    fireEvent.click(screen.getByText('Ir dominios'));
    expect(screen.getByText('My dashboard')).toBeInTheDocument();
    expect(screen.getByText('Teacher dashboard')).toBeInTheDocument();

    fireEvent.click(screen.getByText('Abrir menu'));
    const overlay = container.querySelector('div.fixed.inset-0.bg-slate-900\\/50');
    expect(overlay).not.toBeNull();
    if (!overlay) {
      throw new Error('Expected mobile overlay to be rendered');
    }

    fireEvent.click(overlay);

    await waitFor(() => {
      expect(container.querySelector('div.fixed.inset-0.bg-slate-900\\/50')).toBeNull();
    });
  });
});
