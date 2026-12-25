import { act, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { ClassroomVmInternetStatus } from '@openpath/shared';

import { OpenPathI18nProvider } from '../../../i18n/product-i18n';
import { renderWithQueryClient } from '../../../test-utils/query';
import ClassroomVmInternetCard, {
  defaultClassroomVmInternetClient,
  type ClassroomVmInternetClient,
} from '../ClassroomVmInternetCard';

const trpcMocks = vi.hoisted(() => ({
  getVmInternet: vi.fn(),
  allowVmInternet: vi.fn(),
  blockVmInternet: vi.fn(),
  setVmInternetDefault: vi.fn(),
}));

vi.mock('../../../lib/trpc', () => ({
  trpc: {
    classrooms: {
      getVmInternet: { query: trpcMocks.getVmInternet },
      allowVmInternet: { mutate: trpcMocks.allowVmInternet },
      blockVmInternet: { mutate: trpcMocks.blockVmInternet },
      setVmInternetDefault: { mutate: trpcMocks.setVmInternetDefault },
    },
  },
}));

const CUT = 'Internet y USB cortados en las máquinas virtuales.';
const CUT_REQUESTED = 'Orden enviada: cortar Internet y USB en las máquinas virtuales.';
const NO_CLASS =
  'Ahora no hay clase activa: mientras tanto las máquinas virtuales tienen Internet y USB.';
const ALWAYS = 'Internet y USB siempre permitidos en esta aula.';
const USB_HELP =
  'Para usar USB, cierra VirtualBox y vuelve a abrirlo. Si no aparece, desenchufa y enchufa el dispositivo.';

type Machines = ClassroomVmInternetStatus['machines'];

function buildStatus(
  overrides: Partial<Omit<ClassroomVmInternetStatus, 'machines'>> & {
    machines?: Partial<Machines>;
  } = {}
): ClassroomVmInternetStatus {
  const { machines, ...rest } = overrides;
  return {
    classroomId: 'classroom-1',
    blockedByDefault: true,
    allowedUntil: null,
    effective: 'blocked',
    classActive: true,
    classEndAvailable: true,
    ...rest,
    machines: {
      total: 0,
      blocked: 0,
      allowed: 0,
      withoutVirtualBox: 0,
      pending: [],
      failed: [],
      unconfirmed: 0,
      ...machines,
    },
  };
}

function inOneHour(): string {
  return new Date(Date.now() + 60 * 60 * 1000).toISOString();
}

function buildClient(status: ClassroomVmInternetStatus = buildStatus()) {
  const mocks = {
    getVmInternet: vi.fn(() => Promise.resolve(status)),
    allowVmInternet: vi.fn(() => Promise.resolve(status)),
    blockVmInternet: vi.fn(() => Promise.resolve(status)),
    setVmInternetDefault: vi.fn(() => Promise.resolve(status)),
  };
  const client: ClassroomVmInternetClient = mocks;
  return { client, ...mocks };
}

function deferred<T>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>((res) => {
    resolve = res;
  });
  return { promise, resolve };
}

function card(client: ClassroomVmInternetClient, admin = false, classroomId = 'classroom-1') {
  return (
    <OpenPathI18nProvider locale="es">
      <ClassroomVmInternetCard classroomId={classroomId} admin={admin} client={client} />
    </OpenPathI18nProvider>
  );
}

function renderCard(client: ClassroomVmInternetClient, admin = false) {
  return renderWithQueryClient(card(client, admin));
}

function setVisibility(state: 'visible' | 'hidden') {
  vi.spyOn(document, 'visibilityState', 'get').mockReturnValue(state);
}

afterEach(() => {
  vi.useRealTimers();
  vi.restoreAllMocks();
  vi.clearAllMocks();
});

describe('ClassroomVmInternetCard', () => {
  it('uses the tRPC client by default', async () => {
    await defaultClassroomVmInternetClient.getVmInternet({ classroomId: 'c' });
    await defaultClassroomVmInternetClient.allowVmInternet({ classroomId: 'c', duration: '1h' });
    await defaultClassroomVmInternetClient.blockVmInternet({ classroomId: 'c' });
    await defaultClassroomVmInternetClient.setVmInternetDefault({
      classroomId: 'c',
      blocked: false,
    });

    expect(trpcMocks.getVmInternet).toHaveBeenCalledWith({ classroomId: 'c' });
    expect(trpcMocks.allowVmInternet).toHaveBeenCalledWith({ classroomId: 'c', duration: '1h' });
    expect(trpcMocks.blockVmInternet).toHaveBeenCalledWith({ classroomId: 'c' });
    expect(trpcMocks.setVmInternetDefault).toHaveBeenCalledWith({
      classroomId: 'c',
      blocked: false,
    });
  });

  it('lets a teacher allow for a while, without offering the habitual value', async () => {
    const user = userEvent.setup();
    const { client, allowVmInternet, getVmInternet } = buildClient();
    renderCard(client);

    expect(screen.getByRole('heading', { name: 'Máquinas virtuales (VirtualBox)' })).toBeVisible();
    expect(await screen.findByText(CUT)).toBeVisible();
    expect(screen.getByText(USB_HELP)).toBeVisible();
    expect(screen.queryByText('Valor habitual del aula')).not.toBeInTheDocument();
    expect(screen.queryByRole('button', { name: '1 hora' })).not.toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Cortar ahora' })).not.toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Permitir…' }));
    const durations = screen.getByRole('group', { name: 'Permitir durante' });
    expect(
      within(durations)
        .getAllByRole('button')
        .map((button) => button.textContent)
    ).toEqual(['Hasta que acabe la clase', '1 hora', '2 horas', 'Solo hoy']);

    getVmInternet.mockResolvedValue(
      buildStatus({ allowedUntil: inOneHour(), effective: 'allowed' })
    );
    await user.click(screen.getByRole('button', { name: '1 hora' }));

    expect(allowVmInternet).toHaveBeenCalledWith({ classroomId: 'classroom-1', duration: '1h' });
    expect(await screen.findByText(/^Internet y USB permitidos hasta /)).toBeVisible();
    expect(getVmInternet).toHaveBeenCalledTimes(2);
  });

  it('lets a teacher cut a temporary permission or change its duration', async () => {
    const user = userEvent.setup();
    const { client, blockVmInternet, allowVmInternet, getVmInternet } = buildClient(
      buildStatus({ allowedUntil: inOneHour(), effective: 'allowed' })
    );
    renderCard(client);

    await user.click(await screen.findByRole('button', { name: 'Cambiar duración…' }));
    await user.click(screen.getByRole('button', { name: '2 horas' }));
    expect(allowVmInternet).toHaveBeenCalledWith({ classroomId: 'classroom-1', duration: '2h' });
    expect(screen.getByText(USB_HELP)).toBeVisible();

    getVmInternet.mockResolvedValue(buildStatus());
    await user.click(screen.getByRole('button', { name: 'Cortar ahora' }));

    expect(blockVmInternet).toHaveBeenCalledWith({ classroomId: 'classroom-1' });
    expect(await screen.findByText(CUT)).toBeVisible();
  });

  it('shows the end time of a permission, with the date when it is not today', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    vi.setSystemTime(new Date(2026, 11, 24, 10, 0, 0));
    const today = buildClient(
      buildStatus({
        allowedUntil: new Date(2026, 11, 24, 12, 5).toISOString(),
        effective: 'allowed',
      })
    );
    const first = renderCard(today.client);
    expect(await screen.findByText('Internet y USB permitidos hasta las 12:05.')).toBeVisible();
    first.unmount();

    const later = buildClient(
      buildStatus({
        allowedUntil: new Date(2026, 11, 25, 9, 30).toISOString(),
        effective: 'allowed',
      })
    );
    renderCard(later.client);
    expect(
      await screen.findByText('Internet y USB permitidos hasta el 25 dic a las 09:30.')
    ).toBeVisible();
  });

  it('stops saying it is allowed when the permission expires', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    const { client, getVmInternet } = buildClient(
      buildStatus({
        allowedUntil: new Date(Date.now() + 5000).toISOString(),
        effective: 'allowed',
      })
    );
    renderCard(client);
    expect(await screen.findByText(/^Internet y USB permitidos hasta/)).toBeVisible();
    // The server cannot be reached any more: the card must still drop the permission.
    getVmInternet.mockRejectedValue(new Error('offline'));

    await act(() => vi.advanceTimersByTimeAsync(5500));

    expect(screen.queryByText(/^Internet y USB permitidos hasta/)).not.toBeInTheDocument();
    expect(screen.getByText(CUT)).toBeVisible();
    expect(getVmInternet).toHaveBeenCalledTimes(2);
  });

  it('says machines have Internet while there is no active class, and disables class end', async () => {
    const user = userEvent.setup();
    const { client } = buildClient(
      buildStatus({
        classActive: false,
        classEndAvailable: false,
        machines: { total: 2, allowed: 2 },
      })
    );
    renderCard(client);

    expect(await screen.findByText(NO_CLASS)).toBeVisible();
    expect(screen.queryByText(CUT)).not.toBeInTheDocument();
    expect(screen.getByText('Permitido en 2 de 2 equipos.')).toBeVisible();

    await user.click(screen.getByRole('button', { name: 'Permitir…' }));
    const classEnd = screen.getByRole('button', { name: 'Hasta que acabe la clase' });
    expect(classEnd).toBeDisabled();
    expect(classEnd).toHaveAccessibleDescription(
      '«Hasta que acabe la clase» solo se puede elegir durante una clase.'
    );
    expect(screen.getByRole('button', { name: '1 hora' })).toBeEnabled();
  });

  it('only counts as cut the computers that confirmed it', async () => {
    const { client } = buildClient(
      buildStatus({
        machines: {
          total: 9,
          blocked: 3,
          allowed: 1,
          withoutVirtualBox: 2,
          pending: ['pc04--0a1b2c3d4e5f'],
          failed: ['pc05--0a1b2c3d4e5f', 'pc06--0a1b2c3d4e5f'],
          unconfirmed: 0,
        },
      })
    );
    renderCard(client);

    expect(await screen.findByText('Cortado en 3 de 7 equipos; 1 sin confirmar.')).toBeVisible();
    expect(screen.getByText('2 equipos sin VirtualBox.')).toBeVisible();
    expect(screen.getByText('Aún no confirma el corte de USB: pc04.')).toBeVisible();
    expect(screen.getByText('No se pudo cortar en: pc05, pc06.')).toHaveClass('text-red-600');
  });

  it('uses singular copy and omits empty lines', async () => {
    const { client } = buildClient(
      buildStatus({ machines: { total: 2, blocked: 1, withoutVirtualBox: 1 } })
    );
    renderCard(client);

    expect(await screen.findByText('Cortado en 1 de 1 equipo.')).toBeVisible();
    expect(screen.getByText('1 equipo sin VirtualBox.')).toBeVisible();
    expect(screen.queryByText(/sin confirmar|corte de USB|No se pudo/)).not.toBeInTheDocument();
  });

  it('counts computers still cut as unconfirmed while allowed', async () => {
    const { client } = buildClient(
      buildStatus({
        allowedUntil: inOneHour(),
        effective: 'allowed',
        machines: { total: 4, allowed: 1, blocked: 2, unconfirmed: 1 },
      })
    );
    renderCard(client);

    expect(await screen.findByText('Permitido en 1 de 4 equipos; 3 sin confirmar.')).toBeVisible();
    expect(screen.queryByText(/Cortado en/)).not.toBeInTheDocument();
  });

  it('shows no computer line for an empty classroom', async () => {
    const { client } = buildClient();
    renderCard(client);

    await screen.findByText(CUT);
    expect(screen.queryByText(/equipo/)).not.toBeInTheDocument();
  });

  it('asks an admin to confirm before allowing always', async () => {
    const user = userEvent.setup();
    const { client, setVmInternetDefault, getVmInternet } = buildClient();
    renderCard(client, true);

    const habitual = await screen.findByRole('group', { name: 'Valor habitual del aula' });
    expect(within(habitual).getByRole('button', { name: 'Cortado' })).toHaveAttribute(
      'aria-pressed',
      'true'
    );
    await user.click(within(habitual).getByRole('button', { name: 'Permitido' }));
    const dialog = screen.getByRole('dialog');
    expect(
      within(dialog).getByText(
        'Las máquinas virtuales de esta aula tendrán siempre Internet y USB, sin filtro.'
      )
    ).toBeVisible();
    expect(setVmInternetDefault).not.toHaveBeenCalled();
    await user.click(within(dialog).getByRole('button', { name: 'Cancelar' }));
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument();
    expect(setVmInternetDefault).not.toHaveBeenCalled();

    getVmInternet.mockResolvedValue(
      buildStatus({ blockedByDefault: false, effective: 'allowed', classActive: false })
    );
    await user.click(within(habitual).getByRole('button', { name: 'Permitido' }));
    await user.click(
      within(screen.getByRole('dialog')).getByRole('button', { name: 'Permitir siempre' })
    );

    expect(setVmInternetDefault).toHaveBeenCalledWith({
      classroomId: 'classroom-1',
      blocked: false,
    });
    expect(await screen.findByText(ALWAYS)).toBeVisible();
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Permitir…' })).not.toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Cortar ahora' })).not.toBeInTheDocument();

    // Going back to cut needs no confirmation.
    await user.click(screen.getByRole('button', { name: 'Cortado' }));
    expect(setVmInternetDefault).toHaveBeenLastCalledWith({
      classroomId: 'classroom-1',
      blocked: true,
    });
  });

  it('tells a teacher that the classroom always allows', async () => {
    const { client } = buildClient(buildStatus({ blockedByDefault: false, effective: 'allowed' }));
    renderCard(client);

    expect(await screen.findByText(ALWAYS)).toBeVisible();
    expect(screen.getByText(USB_HELP)).toBeVisible();
    expect(screen.queryByRole('button')).not.toBeInTheDocument();
  });

  it('says the cut was requested, not done, until every computer confirms it', async () => {
    const partial = buildClient(
      buildStatus({ machines: { total: 28, unconfirmed: 27, withoutVirtualBox: 1 } })
    );
    const { unmount } = renderCard(partial.client);
    expect(await screen.findByText(CUT_REQUESTED)).toBeVisible();
    expect(screen.getByText('Cortado en 0 de 27 equipos; 27 sin confirmar.')).toBeVisible();
    expect(screen.queryByText(CUT)).not.toBeInTheDocument();
    unmount();

    const pending = buildClient(
      buildStatus({ machines: { total: 2, blocked: 1, pending: ['aula-pc02'] } })
    );
    const second = renderCard(pending.client);
    expect(await screen.findByText(CUT_REQUESTED)).toBeVisible();
    second.unmount();

    const complete = buildClient(
      buildStatus({ machines: { total: 3, blocked: 2, withoutVirtualBox: 1 } })
    );
    renderCard(complete.client);
    expect(await screen.findByText(CUT)).toBeVisible();
  });

  it('keeps the last state and disables buttons around a failing action', async () => {
    const user = userEvent.setup();
    const { client, allowVmInternet } = buildClient();
    let reject!: (error: Error) => void;
    allowVmInternet.mockImplementationOnce(
      () =>
        new Promise((_, rej) => {
          reject = rej;
        })
    );
    renderCard(client);

    await user.click(await screen.findByRole('button', { name: 'Permitir…' }));
    await user.click(screen.getByRole('button', { name: '1 hora' }));
    expect(screen.getByRole('button', { name: '1 hora' })).toBeDisabled();
    expect(screen.getByRole('button', { name: '2 horas' })).toBeDisabled();

    await act(async () => {
      reject(new Error('boom'));
      await Promise.resolve();
    });

    expect(await screen.findByRole('alert')).toHaveTextContent(
      'No se pudo cambiar. Inténtalo de nuevo.'
    );
    expect(screen.getByText(CUT)).toBeVisible();
    expect(screen.getByRole('button', { name: '1 hora' })).toBeEnabled();
  });

  it('explains that there is no class when the server refuses class end', async () => {
    const user = userEvent.setup();
    const { client, allowVmInternet } = buildClient();
    allowVmInternet.mockRejectedValueOnce(new Error('CLASS_DURATION_UNAVAILABLE'));
    renderCard(client);

    await user.click(await screen.findByRole('button', { name: 'Permitir…' }));
    await user.click(screen.getByRole('button', { name: 'Hasta que acabe la clase' }));

    expect(await screen.findByRole('alert')).toHaveTextContent('No hay una clase en curso.');
  });

  it('offers a retry when the status cannot be loaded', async () => {
    const user = userEvent.setup();
    const { client, getVmInternet } = buildClient();
    getVmInternet.mockRejectedValueOnce(new Error('offline'));
    renderCard(client);

    expect(await screen.findByRole('alert')).toHaveTextContent(
      'No se pudo cargar el estado de las máquinas virtuales.'
    );
    expect(screen.queryByText(CUT)).not.toBeInTheDocument();
    await user.click(screen.getByRole('button', { name: 'Reintentar' }));
    expect(await screen.findByText(CUT)).toBeVisible();
    expect(screen.queryByRole('alert')).not.toBeInTheDocument();
  });

  it('refreshes every 30 s only while the document is visible', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    setVisibility('visible');
    const { client, getVmInternet } = buildClient();
    const view = renderCard(client);
    await screen.findByText(CUT);
    expect(getVmInternet).toHaveBeenCalledTimes(1);

    await act(() => vi.advanceTimersByTimeAsync(30_000));
    expect(getVmInternet).toHaveBeenCalledTimes(2);

    setVisibility('hidden');
    await act(() => vi.advanceTimersByTimeAsync(60_000));
    expect(getVmInternet).toHaveBeenCalledTimes(2);

    setVisibility('visible');
    await act(async () => {
      document.dispatchEvent(new Event('visibilitychange'));
      await Promise.resolve();
    });
    expect(getVmInternet).toHaveBeenCalledTimes(3);

    view.unmount();
    await vi.advanceTimersByTimeAsync(60_000);
    expect(getVmInternet).toHaveBeenCalledTimes(3);
  });

  it('keeps the last state, and says so, when a refresh fails', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    const { client, getVmInternet } = buildClient();
    renderCard(client);
    await screen.findByText(CUT);
    getVmInternet.mockRejectedValue(new Error('offline'));

    await act(() => vi.advanceTimersByTimeAsync(30_000));

    expect(screen.getByText(CUT)).toBeVisible();
    expect(
      screen.getByText('No se pudo actualizar. Se muestra el último estado conocido.')
    ).toBeVisible();
  });

  it('does not let a late refresh overwrite a newer answer', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
    const { client, getVmInternet } = buildClient(
      buildStatus({ allowedUntil: inOneHour(), effective: 'allowed' })
    );
    renderCard(client);
    await screen.findByRole('button', { name: 'Cortar ahora' });

    const stale = deferred<ClassroomVmInternetStatus>();
    getVmInternet.mockImplementationOnce(() => stale.promise);
    await act(() => vi.advanceTimersByTimeAsync(30_000));
    getVmInternet.mockResolvedValue(buildStatus());
    await user.click(screen.getByRole('button', { name: 'Cortar ahora' }));
    await screen.findByText(CUT);

    await act(async () => {
      stale.resolve(buildStatus({ allowedUntil: inOneHour(), effective: 'allowed' }));
      await Promise.resolve();
    });

    expect(screen.getByText(CUT)).toBeVisible();
  });

  it('shows an answer that took longer than the refresh interval', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    const { client, getVmInternet } = buildClient();
    const slow = deferred<ClassroomVmInternetStatus>();
    getVmInternet.mockImplementationOnce(() => slow.promise);
    getVmInternet.mockImplementation(() => new Promise(() => undefined));
    renderCard(client);
    await act(() => vi.advanceTimersByTimeAsync(31_000));

    await act(async () => {
      slow.resolve(buildStatus());
      await Promise.resolve();
    });

    expect(screen.getByText(CUT)).toBeVisible();
  });

  it('discards the previous classroom late answer after switching', async () => {
    const { client, getVmInternet } = buildClient();
    const late = deferred<ClassroomVmInternetStatus>();
    getVmInternet.mockImplementationOnce(() => late.promise);
    const view = renderCard(client);
    getVmInternet.mockResolvedValue(
      buildStatus({ classroomId: 'classroom-2', blockedByDefault: false, effective: 'allowed' })
    );

    view.rerender(card(client, false, 'classroom-2'));
    expect(await screen.findByText(ALWAYS)).toBeVisible();
    await act(async () => {
      late.resolve(buildStatus());
      await Promise.resolve();
    });

    expect(screen.getByText(ALWAYS)).toBeVisible();
    expect(screen.queryByText(CUT)).not.toBeInTheDocument();
    await waitFor(() => {
      expect(getVmInternet).toHaveBeenLastCalledWith({ classroomId: 'classroom-2' });
    });
  });

  it('notifies onStatusChange when VM internet status loads', async () => {
    const status = buildStatus({
      machines: { total: 4, blocked: 3, withoutVirtualBox: 1 },
    });
    const { client } = buildClient(status);
    const onStatusChange = vi.fn();

    renderWithQueryClient(
      <OpenPathI18nProvider locale="es">
        <ClassroomVmInternetCard
          classroomId="classroom-1"
          admin={false}
          client={client}
          onStatusChange={onStatusChange}
        />
      </OpenPathI18nProvider>
    );

    await screen.findByText(CUT);
    expect(onStatusChange).toHaveBeenCalledWith(status);
  });
});
