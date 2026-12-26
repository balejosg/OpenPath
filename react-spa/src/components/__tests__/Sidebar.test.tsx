import React, { useState } from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { act, render, screen, fireEvent, within } from '@testing-library/react';
import Sidebar from '../Sidebar';
import { logout } from '../../lib/auth';
import { BrandingProvider } from '../../lib/branding';

const mockIsAdmin = vi.fn<() => boolean>();

vi.mock('../../lib/auth', () => ({
  logout: vi.fn(),
  isAdmin: () => mockIsAdmin(),
}));

/** A host that opens the sidebar from its own button, the way a menu button does. */
const DrawerHost: React.FC<{ activeTab?: string }> = ({ activeTab = 'groups' }) => {
  const [isOpen, setIsOpen] = useState(false);
  return (
    <>
      <button type="button" onClick={() => setIsOpen(true)}>
        Menu
      </button>
      <Sidebar
        activeTab={activeTab}
        setActiveTab={vi.fn()}
        isOpen={isOpen}
        onClose={() => setIsOpen(false)}
      />
    </>
  );
};

function openFromMenu(): HTMLElement {
  const menu = screen.getByRole('button', { name: 'Menu' });
  menu.focus();
  fireEvent.click(menu);
  return menu;
}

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
    expect(aside).toHaveClass('lg:w-64', 'lg:translate-x-0', 'lg:visible');
    expect(aside).not.toHaveClass('lg:w-16');

    expect(screen.getByRole('button', { name: 'Collapse menu' })).toHaveAttribute(
      'aria-expanded',
      'true'
    );
    expect(screen.getByRole('button', { name: 'Overview' })).not.toHaveAttribute('title');
  });

  it('renders an icon rail when collapsed', () => {
    render(<Sidebar activeTab="dashboard" setActiveTab={setActiveTab} isOpen collapsed />);

    const aside = screen.getByRole('complementary');
    expect(aside).toHaveClass('lg:w-16');
    // The stored preference must not reach the drawer used below the desktop breakpoint.
    expect(aside.outerHTML).not.toMatch(/\bmd:/);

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
    expect(screen.getByTestId('sidebar-badge-domains')).toHaveClass('lg:absolute');
  });

  it('follows the visible viewport height so the bottom entries stay reachable', () => {
    render(<Sidebar activeTab="dashboard" setActiveTab={setActiveTab} isOpen />);

    const aside = screen.getByRole('complementary');
    expect(aside).toHaveClass('h-dvh');
    expect(aside).not.toHaveClass('h-screen');
  });

  it('hides the closed drawer from keyboard and screen readers below the desktop width', () => {
    const { rerender } = render(
      <Sidebar activeTab="dashboard" setActiveTab={setActiveTab} isOpen={false} />
    );

    const aside = screen.getByRole('complementary');
    expect(aside).toHaveClass('invisible', 'lg:visible', '-translate-x-full');

    rerender(<Sidebar activeTab="dashboard" setActiveTab={setActiveTab} isOpen />);
    expect(aside).not.toHaveClass('invisible');
    // Animating visibility on the way in would leave the drawer unfocusable.
    expect(aside).not.toHaveClass('transition-all');
  });

  describe('as a dismissible drawer', () => {
    afterEach(() => {
      vi.unstubAllGlobals();
    });

    it('moves focus to the current entry when it opens', () => {
      render(<DrawerHost />);

      openFromMenu();

      expect(screen.getByRole('button', { name: 'Groups' })).toHaveFocus();
    });

    // A control that transitions visibility is still hidden when focus is moved to it.
    it('animates the visibility of none of its controls', () => {
      render(<DrawerHost />);

      openFromMenu();

      for (const control of within(screen.getByRole('complementary')).getAllByRole('button')) {
        expect(control.className).not.toMatch(/(^|\s)transition(-all)?(\s|$)/);
      }
    });

    it('moves focus to the first entry when no entry is current', () => {
      render(<DrawerHost activeTab="unknown" />);

      openFromMenu();

      expect(screen.getByRole('button', { name: 'Overview' })).toHaveFocus();
    });

    it('closes on Escape and returns focus to the button that opened it', () => {
      render(<DrawerHost />);
      const menu = openFromMenu();

      fireEvent.keyDown(document, { key: 'Escape' });

      expect(screen.getByRole('complementary')).toHaveClass('invisible');
      expect(menu).toHaveFocus();
    });

    it('leaves focus where the user put it when the host re-renders', () => {
      const sidebar = () => (
        <Sidebar activeTab="dashboard" setActiveTab={setActiveTab} isOpen onClose={() => null} />
      );
      const { rerender } = render(sidebar());
      const classrooms = screen.getByRole('button', { name: 'Classrooms' });
      classrooms.focus();

      rerender(sidebar());

      expect(classrooms).toHaveFocus();
    });

    it('ignores Escape while closed', () => {
      const onClose = vi.fn();
      render(
        <Sidebar
          activeTab="dashboard"
          setActiveTab={setActiveTab}
          isOpen={false}
          onClose={onClose}
        />
      );

      fireEvent.keyDown(document, { key: 'Escape' });

      expect(onClose).not.toHaveBeenCalled();
    });

    it('does not take focus from hosts that omit onClose', () => {
      render(<Sidebar activeTab="dashboard" setActiveTab={setActiveTab} isOpen />);

      expect(document.body).toHaveFocus();
    });

    it('closes when the window grows to the desktop width', () => {
      const listeners = new Set<(event: { matches: boolean }) => void>();
      const matchMedia = vi.fn(() => ({
        addEventListener: (_: string, listener: (event: { matches: boolean }) => void) =>
          listeners.add(listener),
        removeEventListener: (_: string, listener: (event: { matches: boolean }) => void) =>
          listeners.delete(listener),
      }));
      vi.stubGlobal('matchMedia', matchMedia);
      render(<DrawerHost />);
      openFromMenu();

      expect(matchMedia).toHaveBeenCalledWith('(min-width: 64rem)');
      act(() => {
        listeners.forEach((listener) => {
          listener({ matches: true });
        });
      });

      expect(screen.getByRole('complementary')).toHaveClass('invisible');
      expect(listeners.size).toBe(0);
    });
  });
});
