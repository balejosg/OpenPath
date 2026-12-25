import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen, fireEvent } from '@testing-library/react';
import Sidebar from '../Sidebar';
import { logout } from '../../lib/auth';
import { BrandingProvider } from '../../lib/branding';

const mockIsAdmin = vi.fn<() => boolean>();

vi.mock('../../lib/auth', () => ({
  logout: vi.fn(),
  isAdmin: () => mockIsAdmin(),
}));

describe('Sidebar', () => {
  const setActiveTab = vi.fn();

  beforeEach(() => {
    vi.clearAllMocks();
    mockIsAdmin.mockReturnValue(true);
  });

  it('shows the product brand by default', () => {
    render(<Sidebar activeTab="dashboard" setActiveTab={setActiveTab} isOpen />);

    expect(screen.getByTestId('app-brand')).toHaveTextContent('OpenPath');
  });

  it('shows the brand configured on the server', async () => {
    vi.stubGlobal(
      'fetch',
      vi.fn(() =>
        Promise.resolve({
          ok: true,
          json: () =>
            Promise.resolve({ branding: { name: 'Example School', logoUrl: '/logo.svg' } }),
        })
      )
    );
    render(
      <BrandingProvider>
        <Sidebar activeTab="dashboard" setActiveTab={setActiveTab} isOpen />
      </BrandingProvider>
    );

    expect(await screen.findByText('Example School')).toBeVisible();
    expect(screen.getByTestId('brand-logo')).toHaveAttribute('src', '/logo.svg');
    expect(screen.queryByText('OpenPath')).not.toBeInTheDocument();
    vi.unstubAllGlobals();
  });

  it('marks selected navigation item as current page', () => {
    render(<Sidebar activeTab="dashboard" setActiveTab={setActiveTab} isOpen />);

    expect(screen.getByRole('button', { name: 'Overview' })).toHaveAttribute(
      'aria-current',
      'page'
    );
  });

  it('maps rules view to group navigation active state', () => {
    render(<Sidebar activeTab="rules" setActiveTab={setActiveTab} isOpen />);

    expect(screen.getByRole('button', { name: 'Groups' })).toHaveAttribute('aria-current', 'page');
  });

  it('marks settings button as current page when active', () => {
    render(<Sidebar activeTab="settings" setActiveTab={setActiveTab} isOpen />);

    expect(screen.getByRole('button', { name: 'Settings' })).toHaveAttribute(
      'aria-current',
      'page'
    );
  });

  it('calls setActiveTab for navigation buttons', () => {
    render(<Sidebar activeTab="dashboard" setActiveTab={setActiveTab} isOpen />);

    fireEvent.click(screen.getByRole('button', { name: 'Classrooms' }));
    expect(setActiveTab).toHaveBeenCalledWith('classrooms');
  });

  it('calls logout when close session is clicked', () => {
    render(<Sidebar activeTab="dashboard" setActiveTab={setActiveTab} isOpen />);

    fireEvent.click(screen.getByRole('button', { name: 'Sign out' }));
    expect(logout).toHaveBeenCalledTimes(1);
  });

  it('keeps domain requests hidden for non-admin users by default', () => {
    mockIsAdmin.mockReturnValue(false);

    render(<Sidebar activeTab="dashboard" setActiveTab={setActiveTab} isOpen />);

    expect(screen.queryByRole('button', { name: 'Requests' })).not.toBeInTheDocument();
  });

  it('can expose domain requests to non-admin users through an explicit prop', () => {
    mockIsAdmin.mockReturnValue(false);

    render(
      <Sidebar
        activeTab="domains"
        setActiveTab={setActiveTab}
        isOpen
        allowDomainRequestsForNonAdmins
      />
    );

    const domainsButton = screen.getByRole('button', { name: 'Requests' });
    expect(domainsButton).toHaveAttribute('aria-current', 'page');

    fireEvent.click(domainsButton);
    expect(setActiveTab).toHaveBeenCalledWith('domains');
  });

  it('renders expanded by default with full-width desktop classes', () => {
    render(<Sidebar activeTab="dashboard" setActiveTab={setActiveTab} isOpen />);

    const aside = screen.getByRole('complementary');
    expect(aside.className).toContain('md:w-64');
    expect(aside.className).not.toContain('md:w-16');

    expect(screen.getByRole('button', { name: 'Collapse menu' })).toHaveAttribute(
      'aria-expanded',
      'true'
    );
    expect(screen.getByRole('button', { name: 'Overview' })).not.toHaveAttribute('title');
  });

  it('renders an icon rail when collapsed', () => {
    render(<Sidebar activeTab="dashboard" setActiveTab={setActiveTab} isOpen collapsed />);

    const aside = screen.getByRole('complementary');
    expect(aside.className).toContain('md:w-16');

    const toggle = screen.getByRole('button', { name: 'Expand menu' });
    expect(toggle).toHaveAttribute('aria-expanded', 'false');

    expect(screen.getByRole('button', { name: 'Overview' })).toHaveAttribute('title', 'Overview');
  });

  it('invokes onToggleCollapse when the collapse control is clicked', () => {
    const onToggleCollapse = vi.fn();
    render(
      <Sidebar
        activeTab="dashboard"
        setActiveTab={setActiveTab}
        isOpen
        onToggleCollapse={onToggleCollapse}
      />
    );

    fireEvent.click(screen.getByRole('button', { name: 'Collapse menu' }));
    expect(onToggleCollapse).toHaveBeenCalledTimes(1);
  });

  it('shows numeric badges with accessible text and caps them at 99+', () => {
    render(
      <Sidebar
        activeTab="dashboard"
        setActiveTab={setActiveTab}
        isOpen
        badges={{ domains: 3, users: 120, groups: 0 }}
      />
    );

    // The count is a description: the entry keeps its plain name.
    const requests = screen.getByRole('button', { name: 'Requests' });
    expect(requests).toHaveTextContent('3');
    expect(requests).toHaveAccessibleDescription('3 pending');
    const users = screen.getByRole('button', { name: 'Users and roles' });
    expect(users).toHaveTextContent('99+');
    expect(users).toHaveAccessibleDescription('120 pending');
    expect(screen.queryByTestId('sidebar-badge-groups')).not.toBeInTheDocument();
  });

  it('keeps the badge visible when the sidebar is collapsed', () => {
    render(
      <Sidebar
        activeTab="dashboard"
        setActiveTab={setActiveTab}
        isOpen
        collapsed
        onToggleCollapse={vi.fn()}
        badges={{ domains: 3 }}
      />
    );

    expect(screen.getByTestId('sidebar-badge-domains')).toHaveTextContent('3');
    expect(screen.getByTestId('sidebar-badge-domains')).toHaveClass('md:absolute');
  });
});
