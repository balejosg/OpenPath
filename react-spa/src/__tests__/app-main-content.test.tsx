import React from 'react';
import { fireEvent, render, screen } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import AppMainContent, { getTitleForTab, getTitleForTabLocale } from '../app-main-content';

vi.mock('../views/Dashboard', () => ({
  default: (props: { onNavigateToRules?: unknown; onNavigateToGroups?: unknown }) => (
    <div>
      <div>Dashboard view</div>
      <div>
        Dashboard legacy props {String(props.onNavigateToRules !== undefined)}{' '}
        {String(props.onNavigateToGroups !== undefined)}
      </div>
    </div>
  ),
}));

vi.mock('../views/TeacherDashboard', () => ({
  default: ({ onNavigateToGroups }: { onNavigateToGroups?: () => void }) => (
    <button onClick={onNavigateToGroups}>Teacher dashboard view</button>
  ),
}));

vi.mock('../views/Classrooms', () => ({
  default: ({
    initialSelectedClassroomId,
    openClassroomId,
    onOpenClassroom,
    onCloseDetail,
  }: {
    initialSelectedClassroomId?: string | null;
    openClassroomId?: string | null;
    onOpenClassroom?: (classroomId: string) => void;
    onCloseDetail?: () => void;
  }) => (
    <div>
      <div>Classrooms view {initialSelectedClassroomId ?? 'none'}</div>
      <div>Open classroom id {String(openClassroomId)}</div>
      <button onClick={() => onOpenClassroom?.('classroom-9')}>Open classroom</button>
      <button onClick={onCloseDetail}>Close classroom</button>
    </div>
  ),
}));

vi.mock('../views/Groups', () => ({
  default: () => <div>Groups view</div>,
}));

vi.mock('../views/Users', () => ({
  default: () => <div>Users view</div>,
}));

vi.mock('../views/Settings', () => ({
  default: () => <div>Settings view</div>,
}));

vi.mock('../views/DomainRequests', () => ({
  default: ({ initialScope }: { initialScope?: 'all' }) => (
    <div>Domains view {initialScope ?? 'normal'}</div>
  ),
}));

vi.mock('../views/RulesManager', () => ({
  default: ({ groupName }: { groupName: string }) => <div>Rules view {groupName}</div>,
}));

describe('app-main-content', () => {
  const baseProps = {
    activeTab: 'dashboard',
    admin: true,
    pendingSelectedClassroomId: null as string | null,
    openClassroomId: null,
    onOpenClassroom: vi.fn(),
    onCloseClassroom: vi.fn(),
    selectedGroup: null,
    onBackFromRules: vi.fn(),
    onInitialSelectedClassroomIdConsumed: vi.fn(),
    onNavigateToClassroom: vi.fn(),
    onNavigateToRules: vi.fn(),
  };

  it('returns the expected section titles', () => {
    expect(getTitleForTab('dashboard', true, null)).toBe('Overview');
    expect(getTitleForTab('dashboard', false, null)).toBe('My dashboard');
    expect(getTitleForTab('classrooms', true, null)).toBe('Classroom management');
    expect(getTitleForTab('groups', false, null)).toBe('My groups');
    expect(getTitleForTab('rules', true, { id: 'g1', name: 'Group 1' })).toBe('Rules: Group 1');
    expect(getTitleForTab('users', false, null)).toBe('My dashboard');
    expect(getTitleForTab('domains', true, null)).toBe('Unblock requests');
    expect(getTitleForTab('settings', true, null)).toBe('Settings');
    expect(getTitleForTab('unknown', true, null)).toBe('OpenPath');
  });

  it('can resolve Spanish section titles through the product catalog', () => {
    expect(getTitleForTabLocale('dashboard', true, null, 'es')).toBe('Vista general');
    expect(getTitleForTabLocale('rules', true, { id: 'g1', name: 'Grupo 1' }, 'es')).toBe(
      'Reglas: Grupo 1'
    );
  });

  it('connects the classrooms view to the route of the host', () => {
    const onOpenClassroom = vi.fn();
    const onCloseClassroom = vi.fn();
    render(
      <AppMainContent
        {...baseProps}
        activeTab="classrooms"
        openClassroomId="classroom-4"
        onOpenClassroom={onOpenClassroom}
        onCloseClassroom={onCloseClassroom}
      />
    );

    expect(screen.getByText('Open classroom id classroom-4')).toBeInTheDocument();
    fireEvent.click(screen.getByRole('button', { name: 'Open classroom' }));
    fireEvent.click(screen.getByRole('button', { name: 'Close classroom' }));

    expect(onOpenClassroom).toHaveBeenCalledWith('classroom-9');
    expect(onCloseClassroom).toHaveBeenCalledTimes(1);
  });

  it('renders admin dashboard, classrooms, rules and settings tabs', () => {
    const { rerender } = render(<AppMainContent {...baseProps} />);
    expect(screen.getByText('Dashboard view')).toBeInTheDocument();

    rerender(
      <AppMainContent
        {...baseProps}
        activeTab="classrooms"
        pendingSelectedClassroomId="classroom-7"
      />
    );
    expect(screen.getByText('Classrooms view classroom-7')).toBeInTheDocument();

    rerender(
      <AppMainContent
        {...baseProps}
        activeTab="rules"
        selectedGroup={{ id: 'group-1', name: 'Grupo 1' }}
      />
    );
    expect(screen.getByText('Rules view Grupo 1')).toBeInTheDocument();

    rerender(<AppMainContent {...baseProps} activeTab="settings" />);
    expect(screen.getByText('Settings view')).toBeInTheDocument();
  });

  it('falls back to teacher content for restricted tabs when not admin', () => {
    const { rerender } = render(<AppMainContent {...baseProps} admin={false} activeTab="users" />);
    expect(screen.getByText('Teacher dashboard view')).toBeInTheDocument();

    rerender(<AppMainContent {...baseProps} admin={false} activeTab="domains" />);
    expect(screen.getByText('Teacher dashboard view')).toBeInTheDocument();

    rerender(<AppMainContent {...baseProps} admin={false} activeTab="dashboard" />);
    expect(screen.getByText('Teacher dashboard view')).toBeInTheDocument();
  });

  it('lets the teacher dashboard open the groups section', () => {
    const onNavigateToGroups = vi.fn();
    render(<AppMainContent {...baseProps} admin={false} onNavigateToGroups={onNavigateToGroups} />);

    fireEvent.click(screen.getByText('Teacher dashboard view'));
    expect(onNavigateToGroups).toHaveBeenCalledTimes(1);
  });

  it('falls back to groups when rules tab has no selected group', () => {
    render(<AppMainContent {...baseProps} activeTab="rules" selectedGroup={null} />);
    expect(screen.getByText('Groups view')).toBeInTheDocument();
  });

  it('does not pass the retired navigation props to the admin dashboard', () => {
    render(<AppMainContent {...baseProps} />);
    expect(screen.getByText('Dashboard view')).toBeInTheDocument();
    expect(screen.getByText('Dashboard legacy props false false')).toBeInTheDocument();
  });

  it('passes the initial requests scope to the requests view', () => {
    const { rerender } = render(<AppMainContent {...baseProps} activeTab="domains" />);
    expect(screen.getByText('Domains view normal')).toBeInTheDocument();

    rerender(
      <AppMainContent {...baseProps} activeTab="domains" domainRequestsInitialScope="all" />
    );
    expect(screen.getByText('Domains view all')).toBeInTheDocument();
  });
});
