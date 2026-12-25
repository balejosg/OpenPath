import { act, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';

import { OpenPathI18nProvider } from '../../../i18n/product-i18n';
import EnrollmentPinPanel, {
  type ClassroomEnrollmentPinState,
  type EnrollmentPinClient,
} from '../EnrollmentPinPanel';

function buildClient(initial: ClassroomEnrollmentPinState) {
  let current = initial;
  const getActivePin = vi.fn(() => Promise.resolve(current));
  const generatePin = vi.fn(() => {
    current = {
      active: true,
      pin: 'BBBB-BBBB',
      expiresAt: new Date(Date.now() + 8 * 60 * 60 * 1000).toISOString(),
      useCount: 0,
    };
    return Promise.resolve(current);
  });
  const revokePin = vi.fn(() => {
    current = { active: false, pin: null, expiresAt: null, useCount: 0 };
    return Promise.resolve(current);
  });
  const client: EnrollmentPinClient = { getActivePin, generatePin, revokePin };
  return { client, spies: { getActivePin, generatePin, revokePin } };
}

function renderPanel(client: EnrollmentPinClient, variant: 'bar' | 'modal' = 'modal') {
  return render(
    <OpenPathI18nProvider locale="en">
      <EnrollmentPinPanel classroomId="classroom-1" variant={variant} client={client} />
    </OpenPathI18nProvider>
  );
}

afterEach(() => {
  vi.restoreAllMocks();
});

describe('EnrollmentPinPanel', () => {
  it('shows the active PIN with copy, regenerate, and revoke controls', async () => {
    const user = userEvent.setup();
    const writeText = vi.fn(() => Promise.resolve());
    Object.defineProperty(navigator, 'clipboard', {
      configurable: true,
      value: { writeText },
    });
    const { client, spies } = buildClient({
      active: true,
      pin: 'A7K9-3M2P',
      expiresAt: new Date(Date.now() + 8 * 60 * 60 * 1000).toISOString(),
      useCount: 2,
    });
    renderPanel(client, 'bar');

    expect(await screen.findByTestId('enrollment-pin-code')).toHaveTextContent('A7K9-3M2P');
    expect(screen.getByTestId('classroom-enrollment-pin-bar')).toBeInTheDocument();
    expect(screen.getByText(/Expires in (8:00:00|7:59:\d{2})/)).toBeInTheDocument();
    expect(screen.getByText('Used on 2 computer(s)')).toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: /^Copy$/ }));
    expect(writeText).toHaveBeenCalledWith('A7K9-3M2P');

    await user.click(screen.getByRole('button', { name: 'Regenerate' }));
    expect(spies.generatePin).not.toHaveBeenCalled();
    await user.click(screen.getByRole('button', { name: 'Cancel' }));
    expect(screen.queryByRole('button', { name: 'Yes, regenerate' })).not.toBeInTheDocument();
    await user.click(screen.getByRole('button', { name: 'Regenerate' }));
    await user.click(screen.getByRole('button', { name: 'Yes, regenerate' }));
    await waitFor(() =>
      expect(screen.getByTestId('enrollment-pin-code')).toHaveTextContent('BBBB-BBBB')
    );
    expect(spies.generatePin).toHaveBeenCalledWith('classroom-1');

    await user.click(screen.getByRole('button', { name: 'Revoke' }));
    expect(spies.revokePin).not.toHaveBeenCalled();
    await user.click(screen.getByRole('button', { name: 'Yes, revoke' }));
    await waitFor(() => expect(screen.queryByTestId('enrollment-pin-code')).toBeNull());
    expect(screen.getByTestId('classroom-enrollment-pin-bar')).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Generate PIN' })).toBeInTheDocument();
    expect(spies.revokePin).toHaveBeenCalledWith('classroom-1');
  });

  it('lets admins generate a PIN when none is active in the enrollment modal', async () => {
    const { client } = buildClient({ active: false, pin: null, expiresAt: null, useCount: 0 });
    const user = userEvent.setup();
    renderPanel(client, 'modal');

    const generate = await screen.findByRole('button', { name: /Generate PIN/i });
    await act(async () => {
      await user.click(generate);
    });
    await waitFor(() =>
      expect(screen.getByTestId('enrollment-pin-code')).toHaveTextContent('BBBB-BBBB')
    );
  });

  it('keeps every panel of a classroom in sync when one regenerates or revokes the PIN', async () => {
    const user = userEvent.setup();
    const expiresAt = new Date(Date.now() + 8 * 60 * 60 * 1000).toISOString();
    const { client } = buildClient({ active: true, pin: 'A7K9-3M2P', expiresAt, useCount: 0 });
    const other = buildClient({ active: true, pin: 'CCCC-CCCC', expiresAt, useCount: 0 });
    render(
      <OpenPathI18nProvider locale="en">
        <EnrollmentPinPanel classroomId="classroom-1" variant="bar" client={client} />
        <EnrollmentPinPanel classroomId="classroom-1" variant="modal" client={client} />
        <EnrollmentPinPanel classroomId="classroom-2" variant="bar" client={other.client} />
      </OpenPathI18nProvider>
    );
    const codes = () => screen.getAllByTestId('enrollment-pin-code').map((n) => n.textContent);
    await waitFor(() => expect(codes()).toEqual(['A7K9-3M2P', 'A7K9-3M2P', 'CCCC-CCCC']));

    // A regenerated PIN revokes the previous one: no panel of this classroom may
    // keep showing the revoked PIN, and other classrooms are untouched.
    const modal = screen.getByTestId('enrollment-pin-panel');
    await user.click(within(modal).getByRole('button', { name: 'Regenerate' }));
    await user.click(within(modal).getByRole('button', { name: 'Yes, regenerate' }));
    await waitFor(() => expect(codes()).toEqual(['BBBB-BBBB', 'BBBB-BBBB', 'CCCC-CCCC']));

    await user.click(within(modal).getByRole('button', { name: 'Revoke' }));
    await user.click(within(modal).getByRole('button', { name: 'Yes, revoke' }));
    await waitFor(() => expect(codes()).toEqual(['CCCC-CCCC']));
  });
});
