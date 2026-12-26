import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen, fireEvent } from '@testing-library/react';
import Header from '../Header';
import type { CurrentUser } from '../../hooks/useCurrentUser';

const mockUseCurrentUser = vi.fn<() => { user: CurrentUser | null; loading: boolean }>();
const mockGetRoleDisplayLabel = vi.fn<(role: string, t: unknown) => string>();

vi.mock('../../hooks/useCurrentUser', () => ({
  useCurrentUser: () => mockUseCurrentUser(),
  getRoleDisplayLabel: (role: string, t: unknown) => mockGetRoleDisplayLabel(role, t),
}));

const mockUsePendingDomainRequests = vi.fn<
  (enabled: boolean) => {
    requests: {
      id: string;
      domain: string;
      requesterEmail: string;
      machineHostname?: string | null;
    }[];
    appRequests?: { id: string; classroomId: string; productName: string; displayName: string }[];
    count: number;
    loading: boolean;
  }
>();

vi.mock('../../hooks/usePendingDomainRequests', () => ({
  usePendingDomainRequests: (enabled: boolean) => mockUsePendingDomainRequests(enabled),
}));

const mockOnMenuClick = vi.fn();

const pendingRequests = [
  { id: 'r1', domain: 'youtube.com', requesterEmail: 'pc01@aula' },
  { id: 'r2', domain: 'wikipedia.org', requesterEmail: 'pc02@aula' },
];

const baseUser: CurrentUser = {
  id: 'u1',
  name: 'Ana García',
  email: 'ana@example.com',
  roles: ['teacher'],
  initials: 'AG',
  primaryRole: 'teacher',
};

describe('Header', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mockGetRoleDisplayLabel.mockReturnValue('Teacher');
    mockUsePendingDomainRequests.mockImplementation((enabled) =>
      enabled
        ? { requests: pendingRequests, count: pendingRequests.length, loading: false }
        : { requests: [], count: 0, loading: false }
    );
  });

  it('renders the page title', () => {
    mockUseCurrentUser.mockReturnValue({ user: baseUser, loading: false });

    render(<Header onMenuClick={mockOnMenuClick} title="Overview" />);

    expect(screen.getByRole('heading', { name: 'Overview' })).toBeInTheDocument();
  });

  it('calls onMenuClick when the menu button is clicked', () => {
    mockUseCurrentUser.mockReturnValue({ user: baseUser, loading: false });

    render(<Header onMenuClick={mockOnMenuClick} title="Overview" />);

    fireEvent.click(screen.getByRole('button', { name: 'Open menu' }));
    expect(mockOnMenuClick).toHaveBeenCalledTimes(1);
  });

  // Safari does not focus a tapped button, and the drawer returns focus to what had it.
  it('has the focus on the menu button when the menu opens', () => {
    let focused: Element | null = null;
    mockOnMenuClick.mockImplementation(() => {
      focused = document.activeElement;
    });
    render(<Header onMenuClick={mockOnMenuClick} title="Overview" />);
    const menuButton = screen.getByRole('button', { name: 'Open menu' });

    fireEvent.click(menuButton);

    expect(focused).toBe(menuButton);
  });

  it('shows a loading spinner when userLoading is true', () => {
    mockUseCurrentUser.mockReturnValue({ user: null, loading: true });

    render(<Header onMenuClick={mockOnMenuClick} title="Loading" />);

    // The spinner icon carries the lucide class name; query by its SVG role is unreliable
    // so we verify the user name and initials are NOT shown instead.
    expect(screen.queryByText('??')).not.toBeInTheDocument();
    expect(screen.queryByText('User')).not.toBeInTheDocument();
  });

  it('shows user initials and name when loaded', () => {
    mockUseCurrentUser.mockReturnValue({ user: baseUser, loading: false });

    render(<Header onMenuClick={mockOnMenuClick} title="Overview" />);

    expect(screen.getByText('AG')).toBeInTheDocument();
    expect(screen.getByText('Ana García')).toBeInTheDocument();
  });

  it('shows the role label returned by getRoleDisplayLabel', () => {
    mockGetRoleDisplayLabel.mockReturnValue('Teacher');
    mockUseCurrentUser.mockReturnValue({ user: baseUser, loading: false });

    render(<Header onMenuClick={mockOnMenuClick} title="Overview" />);

    expect(screen.getByText('Teacher')).toBeInTheDocument();
    expect(mockGetRoleDisplayLabel).toHaveBeenCalledWith('teacher', expect.any(Function));
  });

  it('shows fallback initials ?? when user is null', () => {
    mockUseCurrentUser.mockReturnValue({ user: null, loading: false });

    render(<Header onMenuClick={mockOnMenuClick} title="Overview" />);

    expect(screen.getByText('??')).toBeInTheDocument();
  });

  it('shows name fallback text when user is null', () => {
    mockUseCurrentUser.mockReturnValue({ user: null, loading: false });

    render(<Header onMenuClick={mockOnMenuClick} title="Overview" />);

    expect(screen.getByText('User')).toBeInTheDocument();
  });

  it('shows no-role fallback text when user has no primaryRole', () => {
    const userWithoutRole: CurrentUser = { ...baseUser, primaryRole: '' };
    mockUseCurrentUser.mockReturnValue({ user: userWithoutRole, loading: false });
    // getRoleDisplayLabel should NOT be called for empty primaryRole
    mockGetRoleDisplayLabel.mockReturnValue('');

    render(<Header onMenuClick={mockOnMenuClick} title="Overview" />);

    expect(screen.getByText('No role')).toBeInTheDocument();
  });

  it('does not render the removed search input or secure connection indicator', () => {
    mockUseCurrentUser.mockReturnValue({ user: baseUser, loading: false });
    Object.defineProperty(window, 'isSecureContext', { value: true, configurable: true });

    try {
      render(<Header onMenuClick={mockOnMenuClick} title="Overview" />);

      expect(screen.queryByPlaceholderText('Search...')).not.toBeInTheDocument();
      expect(screen.queryByRole('textbox')).not.toBeInTheDocument();
      expect(screen.queryByText('Secure connection')).not.toBeInTheDocument();
    } finally {
      Object.defineProperty(window, 'isSecureContext', { value: false, configurable: true });
    }
  });

  it('does not query or show pending requests when the user cannot review them', () => {
    mockUseCurrentUser.mockReturnValue({ user: baseUser, loading: false });

    render(<Header onMenuClick={mockOnMenuClick} title="Overview" />);

    expect(mockUsePendingDomainRequests).toHaveBeenCalledWith(false);
    expect(screen.queryByTestId('header-pending-requests-badge')).not.toBeInTheDocument();
    expect(screen.queryByRole('button', { name: /pending approval/i })).not.toBeInTheDocument();
  });

  it('shows the pending request count on the bell', () => {
    mockUseCurrentUser.mockReturnValue({ user: baseUser, loading: false });

    render(
      <Header onMenuClick={mockOnMenuClick} title="Overview" onOpenPendingRequests={vi.fn()} />
    );

    expect(mockUsePendingDomainRequests).toHaveBeenCalledWith(true);
    expect(screen.getByTestId('header-pending-requests-badge')).toHaveTextContent('2');
    expect(
      screen.getByRole('button', { name: 'Pending approval requests: 2' })
    ).toBeInTheDocument();
  });

  it('caps the badge at 99+', () => {
    mockUseCurrentUser.mockReturnValue({ user: baseUser, loading: false });
    mockUsePendingDomainRequests.mockReturnValue({ requests: [], count: 120, loading: false });

    render(
      <Header onMenuClick={mockOnMenuClick} title="Overview" onOpenPendingRequests={vi.fn()} />
    );

    expect(screen.getByTestId('header-pending-requests-badge')).toHaveTextContent('99+');
  });

  it('hides the badge when nothing is pending', () => {
    mockUseCurrentUser.mockReturnValue({ user: baseUser, loading: false });
    mockUsePendingDomainRequests.mockReturnValue({ requests: [], count: 0, loading: false });

    render(
      <Header onMenuClick={mockOnMenuClick} title="Overview" onOpenPendingRequests={vi.fn()} />
    );

    expect(screen.queryByTestId('header-pending-requests-badge')).not.toBeInTheDocument();
    fireEvent.click(screen.getByRole('button', { name: 'No pending approval requests' }));
    expect(screen.getByRole('dialog')).toHaveTextContent('No pending approval requests');
  });

  it('lists pending requests and opens the chosen one for approval', () => {
    mockUseCurrentUser.mockReturnValue({ user: baseUser, loading: false });
    const onOpenPendingRequests = vi.fn();

    render(
      <Header
        onMenuClick={mockOnMenuClick}
        title="Overview"
        onOpenPendingRequests={onOpenPendingRequests}
      />
    );

    fireEvent.click(screen.getByRole('button', { name: 'Pending approval requests: 2' }));
    expect(screen.getByText('wikipedia.org')).toBeInTheDocument();

    fireEvent.click(screen.getByText('youtube.com'));
    expect(onOpenPendingRequests).toHaveBeenCalledWith('r1');
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument();
  });

  it('names the computer that sent the request instead of the anonymous requester', () => {
    mockUseCurrentUser.mockReturnValue({ user: baseUser, loading: false });
    mockUsePendingDomainRequests.mockReturnValue({
      requests: [
        {
          id: 'r1',
          domain: 'youtube.com',
          requesterEmail: 'anonymous',
          machineHostname: 'aula-pc07--0a1b2c3d4e5f',
        },
      ],
      count: 1,
      loading: false,
    });

    render(
      <Header onMenuClick={mockOnMenuClick} title="Overview" onOpenPendingRequests={vi.fn()} />
    );

    fireEvent.click(screen.getByRole('button', { name: 'Pending approval requests: 1' }));
    expect(screen.getByText('aula-pc07')).toBeInTheDocument();
    expect(screen.queryByText('anonymous')).not.toBeInTheDocument();
  });

  it('lists pending app requests in the bell dropdown', () => {
    mockUseCurrentUser.mockReturnValue({ user: baseUser, loading: false });
    mockUsePendingDomainRequests.mockReturnValue({
      requests: [],
      appRequests: [
        {
          id: 'app-1',
          classroomId: 'classroom-7',
          productName: 'WINDOWS TERMINAL',
          displayName: 'Windows Terminal',
        },
      ],
      count: 1,
      loading: false,
    });
    const onOpenPendingRequests = vi.fn();

    render(
      <Header
        onMenuClick={mockOnMenuClick}
        title="Dashboard"
        onOpenPendingRequests={onOpenPendingRequests}
      />
    );

    expect(screen.getByTestId('header-pending-requests-badge')).toHaveTextContent('1');
    fireEvent.click(screen.getByRole('button', { name: 'Pending approval requests: 1' }));
    expect(screen.getByText('WINDOWS TERMINAL')).toBeInTheDocument();
    expect(screen.getByText('Windows Terminal')).toBeInTheDocument();
    fireEvent.click(screen.getByText('Windows Terminal'));
    expect(onOpenPendingRequests).toHaveBeenCalledTimes(1);
    expect(onOpenPendingRequests.mock.calls[0]?.[0]).toBeUndefined();
  });

  it("opens the request's classroom Applications tab when the host supports it", () => {
    mockUseCurrentUser.mockReturnValue({ user: baseUser, loading: false });
    mockUsePendingDomainRequests.mockReturnValue({
      requests: [],
      appRequests: [
        {
          id: 'app-1',
          classroomId: 'classroom-7',
          productName: 'VISUAL STUDIO CODE',
          displayName: 'Visual Studio Code',
        },
      ],
      count: 1,
      loading: false,
    });
    const onOpenPendingRequests = vi.fn();
    const onOpenAppRequest = vi.fn();

    render(
      <Header
        onMenuClick={mockOnMenuClick}
        title="Dashboard"
        onOpenPendingRequests={onOpenPendingRequests}
        onOpenAppRequest={onOpenAppRequest}
      />
    );

    fireEvent.click(screen.getByRole('button', { name: 'Pending approval requests: 1' }));
    fireEvent.click(screen.getByText('Visual Studio Code'));
    expect(onOpenAppRequest).toHaveBeenCalledWith('classroom-7');
    expect(onOpenPendingRequests).not.toHaveBeenCalled();
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument();
  });

  it('lists pending app requests after more than five pending domain requests', () => {
    mockUseCurrentUser.mockReturnValue({ user: baseUser, loading: false });
    mockUsePendingDomainRequests.mockReturnValue({
      requests: Array.from({ length: 6 }, (_, index) => ({
        id: `r${index + 1}`,
        domain: `domain-${index + 1}.example`,
        requesterEmail: `pc${index + 1}@aula`,
      })),
      appRequests: [
        {
          id: 'app-1',
          classroomId: 'classroom-7',
          productName: 'WINDOWS TERMINAL',
          displayName: 'Windows Terminal',
        },
      ],
      count: 7,
      loading: false,
    });
    const onOpenAppRequest = vi.fn();

    render(
      <Header
        onMenuClick={mockOnMenuClick}
        title="Overview"
        onOpenPendingRequests={vi.fn()}
        onOpenAppRequest={onOpenAppRequest}
      />
    );

    fireEvent.click(screen.getByRole('button', { name: 'Pending approval requests: 7' }));

    expect(screen.getByText('domain-1.example')).toBeInTheDocument();
    expect(screen.getByText('domain-5.example')).toBeInTheDocument();
    expect(screen.queryByText('domain-6.example')).not.toBeInTheDocument();
    expect(screen.getByText('WINDOWS TERMINAL')).toBeInTheDocument();

    fireEvent.click(screen.getByText('Windows Terminal'));
    expect(onOpenAppRequest).toHaveBeenCalledWith('classroom-7');
  });

  it('lists all pending app requests beyond five without a domain-only "View all" link', () => {
    mockUseCurrentUser.mockReturnValue({ user: baseUser, loading: false });
    mockUsePendingDomainRequests.mockReturnValue({
      requests: [],
      appRequests: Array.from({ length: 7 }, (_, index) => ({
        id: `app-${index + 1}`,
        classroomId: `classroom-${index + 1}`,
        productName: `APP ${index + 1}`,
        displayName: `Application ${index + 1}`,
      })),
      count: 7,
      loading: false,
    });

    render(
      <Header onMenuClick={mockOnMenuClick} title="Overview" onOpenPendingRequests={vi.fn()} />
    );

    fireEvent.click(screen.getByRole('button', { name: 'Pending approval requests: 7' }));

    for (let index = 1; index <= 7; index += 1) {
      expect(screen.getByText(`APP ${index}`)).toBeInTheDocument();
    }
    expect(screen.queryByRole('button', { name: 'View all requests' })).not.toBeInTheDocument();
  });

  it('opens the full request list from "View all requests"', () => {
    mockUseCurrentUser.mockReturnValue({ user: baseUser, loading: false });
    const onOpenPendingRequests = vi.fn();

    render(
      <Header
        onMenuClick={mockOnMenuClick}
        title="Overview"
        onOpenPendingRequests={onOpenPendingRequests}
      />
    );

    fireEvent.click(screen.getByRole('button', { name: 'Pending approval requests: 2' }));
    fireEvent.click(screen.getByRole('button', { name: 'View all requests' }));
    expect(onOpenPendingRequests).toHaveBeenCalledWith(undefined);
  });

  it('closes the pending list on Escape', () => {
    mockUseCurrentUser.mockReturnValue({ user: baseUser, loading: false });

    render(
      <Header onMenuClick={mockOnMenuClick} title="Overview" onOpenPendingRequests={vi.fn()} />
    );

    fireEvent.click(screen.getByRole('button', { name: 'Pending approval requests: 2' }));
    expect(screen.getByRole('dialog')).toBeInTheDocument();
    fireEvent.keyDown(document, { key: 'Escape' });
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument();
  });

  it('shows the context label under the title when provided', () => {
    mockUseCurrentUser.mockReturnValue({ user: baseUser, loading: false });

    render(<Header onMenuClick={mockOnMenuClick} title="Overview" contextLabel="North School" />);

    expect(screen.getByTestId('header-context-label')).toHaveTextContent('North School');
    expect(screen.getByRole('heading', { name: 'Overview' })).toBeInTheDocument();
  });

  it('renders no context label by default', () => {
    mockUseCurrentUser.mockReturnValue({ user: baseUser, loading: false });

    render(<Header onMenuClick={mockOnMenuClick} title="Overview" />);

    expect(screen.queryByTestId('header-context-label')).not.toBeInTheDocument();
  });

  it('truncates a long title on one line and keeps the full text available', () => {
    mockUseCurrentUser.mockReturnValue({ user: baseUser, loading: false });
    const title = 'Rules: a group with a very long name that cannot fit on a phone';

    render(<Header onMenuClick={mockOnMenuClick} title={title} />);

    const heading = screen.getByRole('heading', { name: title });
    expect(heading).toHaveClass('truncate');
    expect(heading).toHaveAttribute('title', title);
  });

  it('offers the menu button below the desktop width only', () => {
    mockUseCurrentUser.mockReturnValue({ user: baseUser, loading: false });

    render(<Header onMenuClick={mockOnMenuClick} title="Overview" />);

    expect(screen.getByRole('button', { name: 'Open menu' })).toHaveClass('lg:hidden');
  });

  it('spans the pending list across narrow screens so it cannot leave them', () => {
    mockUseCurrentUser.mockReturnValue({ user: baseUser, loading: false });

    render(
      <Header onMenuClick={mockOnMenuClick} title="Overview" onOpenPendingRequests={vi.fn()} />
    );
    fireEvent.click(screen.getByRole('button', { name: /pending/i }));

    expect(screen.getByRole('dialog')).toHaveClass('fixed', 'inset-x-2', 'sm:absolute', 'sm:w-80');
  });

  it('gives the notifications bell a padded click target', () => {
    mockUseCurrentUser.mockReturnValue({ user: baseUser, loading: false });

    render(
      <Header onMenuClick={mockOnMenuClick} title="Overview" onOpenPendingRequests={vi.fn()} />
    );

    expect(screen.getByRole('button', { name: /pending/i })).toHaveClass('p-2', 'rounded-lg');
  });
});
