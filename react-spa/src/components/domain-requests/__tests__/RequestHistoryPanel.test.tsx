import type { DomainRequest } from '@openpath/api';
import { fireEvent, screen, waitFor, within } from '@testing-library/react';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { access, randomHost, request } from '../../../lib/__tests__/request-history.fixtures';
import { renderWithQueryClient } from '../../../test-utils/query';
import DomainRequests from '../../../views/DomainRequests';

const { api } = vi.hoisted(() => ({
  api: {
    list: vi.fn(),
    listGroups: vi.fn(),
    allow: vi.fn(),
    setDuration: vi.fn(),
    revoke: vi.fn(),
    restore: vi.fn(),
    clearHistory: vi.fn(),
  },
}));

vi.mock('../../../lib/auth', () => ({
  // A teacher: everything in the history is available without being an admin.
  isAdmin: () => false,
  getCurrentUser: () => ({ id: 'teacher-1' }),
}));

vi.mock('../../../lib/trpc', () => ({
  trpc: {
    requests: {
      list: { query: api.list },
      listGroups: { query: api.listGroups },
      allow: { mutate: api.allow },
      setDuration: { mutate: api.setDuration },
      revoke: { mutate: api.revoke },
      restore: { mutate: api.restore },
      clearHistory: { mutate: api.clearHistory },
    },
  },
}));

const undo = { removedRules: [], blockedHost: null };

async function openHistory(
  requests: DomainRequest[],
  onNavigateToRules?: (group: { id: string; name: string }) => void
) {
  api.list.mockImplementation((input: { status?: string }) =>
    Promise.resolve(
      input.status === 'pending' ? requests.filter((item) => item.status === 'pending') : requests
    )
  );
  renderWithQueryClient(<DomainRequests {...(onNavigateToRules ? { onNavigateToRules } : {})} />);
  fireEvent.click(screen.getByRole('tab', { name: 'History' }));
  await screen.findByTestId('request-history-list');
}

const click = (name: string) => fireEvent.click(screen.getByRole('button', { name }));
const openMenu = (domain: string, item: string) => {
  click(`More actions for ${domain}`);
  fireEvent.click(screen.getByRole('menuitem', { name: item }));
};
const confirmIn = (name: string) =>
  fireEvent.click(within(screen.getByRole('dialog')).getByRole('button', { name }));

describe('unblock request history', () => {
  beforeEach(() => {
    vi.resetAllMocks();
    api.listGroups.mockResolvedValue([{ id: 'g1', path: 'group-1', name: 'Grupo 1' }]);
    api.allow.mockResolvedValue({ success: true });
    api.setDuration.mockResolvedValue({ success: true });
    api.revoke.mockResolvedValue({ undo });
    api.restore.mockResolvedValue({ restored: true });
    api.clearHistory.mockImplementation((input: { ids: string[] }) =>
      Promise.resolve({ deleted: input.ids.length })
    );
  });

  it('removes an exact rule at once and can undo it', async () => {
    const domain = randomHost();
    const target = request({ domain, access: access('allowed', [`*.${domain}`]) });
    await openHistory([target]);

    click(`Remove access to ${domain}`);

    expect(await screen.findByText(`Access to ${domain} removed`)).toBeInTheDocument();
    expect(api.revoke).toHaveBeenCalledWith({ id: target.id, mode: 'remove_rules' });
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument();

    click('Undo');

    expect(await screen.findByText(`Access to ${domain} restored`)).toBeInTheDocument();
    expect(api.restore).toHaveBeenCalledWith({ id: target.id, undo });
  });

  it('says when an undo could not restore the access, also from the other tab', async () => {
    const domain = randomHost();
    api.restore.mockResolvedValue({ restored: false });
    await openHistory([request({ domain, access: access('allowed', [domain]) })]);

    click(`Remove access to ${domain}`);
    await screen.findByText(`Access to ${domain} removed`);
    fireEvent.click(screen.getByRole('tab', { name: /Pending/ }));
    click('Undo');

    expect(
      await screen.findByText('The access could not be restored because it had expired or changed.')
    ).toBeInTheDocument();
  });

  it('preselects blocking only the host when other domains depend on the rule', async () => {
    const root = randomHost();
    const rule = access('allowed', [root]);
    const target = request({ domain: `mail.${root}`, access: rule });
    await openHistory([target, request({ domain: `docs.${root}`, access: rule })]);

    click(`Remove access to mail.${root}`);

    const dialog = within(await screen.findByRole('dialog'));
    expect(dialog.getByText(`Also depending on it: docs.${root}.`)).toBeInTheDocument();
    expect(dialog.getByRole('radio', { name: `Block only mail.${root}` })).toBeChecked();
    expect(api.revoke).not.toHaveBeenCalled();

    confirmIn('Remove access');

    expect(await screen.findByText(`Access to mail.${root} removed`)).toBeInTheDocument();
    expect(api.revoke).toHaveBeenCalledWith({ id: target.id, mode: 'block_host' });
    expect(screen.getByRole('button', { name: 'Undo' })).toBeInTheDocument();
  });

  it('preselects removing a broader rule nothing else uses, and keeps the dialog on failure', async () => {
    const root = randomHost();
    const target = request({ domain: `mail.${root}`, access: access('allowed', [root]) });
    api.revoke.mockRejectedValue(new Error('nope'));
    await openHistory([target]);

    click(`Remove access to mail.${root}`);

    expect(screen.getByRole('radio', { name: `Remove the rule ${root}` })).toBeChecked();
    confirmIn('Remove access');

    expect(await screen.findByText(`Could not remove access to mail.${root}`)).toBeInTheDocument();
    expect(api.revoke).toHaveBeenCalledWith({ id: target.id, mode: 'remove_rules' });
    expect(screen.getByRole('dialog')).toBeInTheDocument();
  });

  it('allows a rejected request again with the approve dialog', async () => {
    const domain = randomHost();
    const target = request({
      domain,
      status: 'rejected',
      access: access('none'),
      classDurationAvailable: true,
    });
    await openHistory([target]);

    click(`Allow ${domain}`);
    confirmIn('Confirm');

    expect(await screen.findByText(`Access to ${domain} allowed`)).toBeInTheDocument();
    expect(api.allow).toHaveBeenCalledWith({
      id: target.id,
      scope: 'family',
      unblock: false,
      duration: 'class',
    });
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument();
  });

  it('requires lifting the block that applies now to allow a blocked domain', async () => {
    const domain = randomHost();
    const target = request({
      domain,
      access: access('blocked', [domain]),
      // What blocked it when it was requested no longer matters.
      blockCause: { kind: 'already_allowed', matchedRule: 'stale.example' },
    });
    await openHistory([target]);

    click(`Allow ${domain}`);
    const dialog = within(screen.getByRole('dialog'));
    expect(dialog.queryByText(/stale.example/)).not.toBeInTheDocument();
    expect(dialog.getByRole('button', { name: 'Confirm' })).toBeDisabled();

    fireEvent.click(dialog.getByRole('checkbox'));
    confirmIn('Confirm');

    await waitFor(() => {
      expect(api.allow).toHaveBeenCalledWith({
        id: target.id,
        scope: 'family',
        unblock: true,
        duration: 'permanent',
      });
    });
  });

  it('changes the duration of an access in force', async () => {
    const domain = randomHost();
    const target = request({ domain, access: access('allowed', [domain]) });
    await openHistory([target]);

    openMenu(domain, 'Change duration…');
    expect(screen.getByRole('radio', { name: /permanent/i })).toBeChecked();
    fireEvent.click(screen.getByRole('radio', { name: /2 hours/i }));
    confirmIn('Confirm');

    expect(await screen.findByText(`Duration of ${domain} changed`)).toBeInTheDocument();
    expect(api.setDuration).toHaveBeenCalledWith({ id: target.id, duration: '2h' });
  });

  it('clears every request of one row, never a pending one', async () => {
    const domain = randomHost();
    const first = request({ domain });
    const second = request({ domain, status: 'rejected' });
    await openHistory([first, second, request({ domain, status: 'pending' }), request()]);

    openMenu(domain, 'Delete from history');
    expect(screen.getByRole('dialog')).toHaveTextContent('2 history records will be deleted.');
    confirmIn('Delete');

    expect(await screen.findByText('History records deleted: 2')).toBeInTheDocument();
    expect(api.clearHistory.mock.calls).toEqual([[{ ids: [first.id, second.id] }]]);
  });

  it('clears the selected rows', async () => {
    const kept = request();
    const chosen = request();
    await openHistory([kept, chosen]);

    fireEvent.click(screen.getByRole('checkbox', { name: `Select ${chosen.domain}` }));
    click('Delete selection…');
    confirmIn('Delete');

    await waitFor(() => {
      expect(api.clearHistory.mock.calls).toEqual([[{ ids: [chosen.id] }]]);
    });
  });

  it('clears what matches the filters, beyond the current page', async () => {
    const open = request({ access: access('allowed') });
    const closed = Array.from({ length: 25 }, () => request({ access: access('none') }));
    await openHistory([open, ...closed, request({ status: 'pending' })]);

    fireEvent.change(screen.getByRole('combobox', { name: 'Filter by access' }), {
      target: { value: 'without-access' },
    });
    expect(screen.getAllByTestId('history-row')).toHaveLength(20);
    click('Delete the 25 filtered…');
    confirmIn('Delete');

    await waitFor(() => {
      expect(api.clearHistory).toHaveBeenCalledTimes(1);
    });
    const [[{ ids }]] = api.clearHistory.mock.calls as [[{ ids: string[] }]];
    expect([...ids].sort()).toEqual(closed.map((item) => item.id).sort());
  });

  it('offers to clear the filters when nothing matches', async () => {
    const target = request();
    await openHistory([target]);

    fireEvent.change(screen.getByPlaceholderText('Search by domain or computer...'), {
      target: { value: 'nothing-like-this' },
    });
    expect(screen.getByText('No history matches these filters')).toBeInTheDocument();
    click('Clear filters');

    expect(screen.getByText(target.domain)).toBeInTheDocument();
  });

  it("opens a group's rules when the host app can navigate there", async () => {
    const onNavigateToRules = vi.fn();
    const target = request();
    await openHistory([target], onNavigateToRules);
    await screen.findByText('Grupo 1', { selector: 'span' });

    openMenu(target.domain, 'View group rules');

    expect(onNavigateToRules).toHaveBeenCalledWith({ id: 'g1', name: 'Grupo 1' });
  });
});
