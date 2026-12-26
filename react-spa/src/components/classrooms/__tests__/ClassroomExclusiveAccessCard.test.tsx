import { act, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { beforeEach, describe, expect, it, vi } from 'vitest';

import { OpenPathI18nProvider } from '../../../i18n/product-i18n';
import { renderWithQueryClient } from '../../../test-utils/query';
import ClassroomExclusiveAccessCard from '../ClassroomExclusiveAccessCard';

const trpcMocks = vi.hoisted(() => ({
  listUsers: vi.fn(),
  preview: vi.fn(),
  setTeacher: vi.fn(),
}));

vi.mock('../../../lib/trpc', () => ({
  trpc: {
    users: { list: { query: trpcMocks.listUsers } },
    classrooms: {
      previewExclusiveTeacher: { query: trpcMocks.preview },
      setExclusiveTeacher: { mutate: trpcMocks.setTeacher },
    },
  },
}));

function apiUser(id: string, name: string, roles = ['teacher'], isActive = true) {
  return { id, name, email: `${id}@school.test`, isActive, roles: roles.map((role) => ({ role })) };
}

const weekly = {
  id: 'schedule-1',
  teacherId: 'teacher-bea',
  teacherName: 'Bea',
  recurrence: 'weekly',
  dayOfWeek: 1,
  startTime: '09:00:00',
  endTime: '10:00:00',
  startAt: null,
  endAt: null,
};

const oneOff = {
  ...weekly,
  id: 'schedule-2',
  recurrence: 'one_off',
  dayOfWeek: null,
  startTime: null,
  endTime: null,
  startAt: new Date(2027, 2, 5, 11, 0).toISOString(),
  endAt: new Date(2027, 2, 5, 12, 30).toISOString(),
};

type Props = React.ComponentProps<typeof ClassroomExclusiveAccessCard>;

function renderCard(overrides: Partial<Props> = {}) {
  const props: Props = {
    classroomId: 'classroom-1',
    exclusiveAccess: false,
    exclusiveTeacherId: null,
    onChanged: vi.fn(),
    ...overrides,
  };
  const card = (next: Props) => (
    <OpenPathI18nProvider locale="es">
      <ClassroomExclusiveAccessCard {...next} />
    </OpenPathI18nProvider>
  );
  const view = renderWithQueryClient(card(props));
  return {
    ...view,
    props,
    update: (next: Partial<Props>) => view.rerender(card({ ...props, ...next })),
  };
}

const accessSelect = () => screen.findByRole('combobox', { name: 'Acceso al aula' });

async function choose(optionName: string) {
  const user = userEvent.setup();
  await user.selectOptions(await accessSelect(), optionName);
  return user;
}

describe('ClassroomExclusiveAccessCard', () => {
  beforeEach(() => {
    vi.resetAllMocks();
    trpcMocks.listUsers.mockResolvedValue([
      apiUser('teacher-bea', 'Bea'),
      apiUser('teacher-ana', 'Ana'),
      apiUser('teacher-leo-1', 'Leo'),
      apiUser('teacher-leo-2', 'Leo'),
      apiUser('admin', 'Root', ['admin', 'teacher']),
      apiUser('gone', 'Gone', ['teacher'], false),
      apiUser('student', 'Stu', ['student']),
    ]);
    trpcMocks.preview.mockResolvedValue({ reservations: [] });
    trpcMocks.setTeacher.mockResolvedValue({});
  });

  it('offers only active teachers who are not administrators, sorted and distinguishable', async () => {
    renderCard();

    const options = within(await accessSelect()).getAllByRole('option');

    expect(options.map((option) => option.textContent)).toEqual([
      'Compartida con todo el profesorado',
      'Ana',
      'Bea',
      'Leo (teacher-leo-1@school.test)',
      'Leo (teacher-leo-2@school.test)',
    ]);
  });

  it('assigns a teacher after confirmation when nothing has to be deleted', async () => {
    const { props } = renderCard();
    const user = await choose('Ana');
    const dialog = await screen.findByRole('dialog');

    expect(dialog).toHaveTextContent('Solo Ana y los administradores');
    expect(trpcMocks.setTeacher).not.toHaveBeenCalled();
    await user.click(within(dialog).getByRole('button', { name: 'Asignar' }));

    expect(trpcMocks.setTeacher).toHaveBeenCalledWith({
      classroomId: 'classroom-1',
      teacherId: 'teacher-ana',
      confirmedReservationIds: [],
    });
    await waitFor(() => expect(screen.queryByRole('dialog')).not.toBeInTheDocument());
    expect(props.onChanged).toHaveBeenCalledOnce();
  });

  it('lists the reservations to delete and confirms exactly those', async () => {
    trpcMocks.preview.mockResolvedValue({ reservations: [weekly, oneOff] });
    renderCard();
    const user = await choose('Ana');
    const dialog = await screen.findByRole('dialog');

    expect(within(dialog).getByText('Bea')).toBeInTheDocument();
    expect(within(dialog).getByText('Lunes, 09:00–10:00')).toBeInTheDocument();
    expect(within(dialog).getByText('05/03/2027, 11:00–12:30')).toBeInTheDocument();
    await user.click(within(dialog).getByRole('button', { name: 'Eliminar 2 reservas y asignar' }));

    expect(trpcMocks.setTeacher).toHaveBeenCalledWith({
      classroomId: 'classroom-1',
      teacherId: 'teacher-ana',
      confirmedReservationIds: ['schedule-1', 'schedule-2'],
    });
  });

  it('changes nothing when the dialog is cancelled', async () => {
    trpcMocks.preview.mockResolvedValue({ reservations: [weekly] });
    renderCard();
    const user = await choose('Ana');
    const dialog = await screen.findByRole('dialog');
    expect(
      within(dialog).getByRole('button', { name: 'Eliminar 1 reserva y asignar' })
    ).toBeInTheDocument();

    await user.click(within(dialog).getByRole('button', { name: 'Cancelar' }));

    expect(screen.queryByRole('dialog')).not.toBeInTheDocument();
    expect(trpcMocks.setTeacher).not.toHaveBeenCalled();
    expect(await accessSelect()).toHaveValue('');
  });

  it('shows the new list when a reservation appeared meanwhile', async () => {
    trpcMocks.preview
      .mockResolvedValueOnce({ reservations: [weekly] })
      .mockResolvedValueOnce({ reservations: [weekly, oneOff] });
    trpcMocks.setTeacher.mockRejectedValueOnce(
      new Error('EXCLUSIVE_ACCESS_UNCONFIRMED_RESERVATIONS')
    );
    renderCard();
    const user = await choose('Ana');
    await user.click(await screen.findByRole('button', { name: 'Eliminar 1 reserva y asignar' }));

    expect(await screen.findByRole('alert')).toHaveTextContent('Las reservas han cambiado');
    await user.click(screen.getByRole('button', { name: 'Eliminar 2 reservas y asignar' }));

    expect(trpcMocks.setTeacher).toHaveBeenLastCalledWith({
      classroomId: 'classroom-1',
      teacherId: 'teacher-ana',
      confirmedReservationIds: ['schedule-1', 'schedule-2'],
    });
  });

  it('shares the classroom again after confirmation', async () => {
    renderCard({ exclusiveAccess: true, exclusiveTeacherId: 'teacher-ana' });
    expect(await accessSelect()).toHaveValue('teacher-ana');
    expect(screen.getByText(/solo pueden verla y gestionarla Ana/)).toBeInTheDocument();

    const user = await choose('Compartida con todo el profesorado');
    const dialog = await screen.findByRole('dialog');
    expect(dialog).toHaveTextContent('Las reservas eliminadas no se recuperan');
    await user.click(within(dialog).getByRole('button', { name: 'Compartir' }));

    expect(trpcMocks.preview).not.toHaveBeenCalled();
    expect(trpcMocks.setTeacher).toHaveBeenCalledWith({
      classroomId: 'classroom-1',
      teacherId: null,
      confirmedReservationIds: [],
    });
  });

  it.each([null, 'gone'])(
    'keeps a classroom closed to administrators when its teacher is %s',
    async (exclusiveTeacherId) => {
      renderCard({ exclusiveAccess: true, exclusiveTeacherId });

      expect(await accessSelect()).toHaveValue('admins-only');
      expect(screen.getByRole('option', { name: 'Solo administradores' })).toBeDisabled();
      expect(screen.getByText(/ya no está disponible/)).toBeInTheDocument();
    }
  );

  it.each([
    ['EXCLUSIVE_ACCESS_NOT_A_TEACHER', 'ya no es docente'],
    ['boom', 'No se pudo cambiar el acceso'],
  ])('reports a failed change (%s)', async (message, text) => {
    trpcMocks.setTeacher.mockRejectedValue(new Error(message));
    const { props } = renderCard();
    const user = await choose('Ana');
    await user.click(await screen.findByRole('button', { name: 'Asignar' }));

    expect(await screen.findByRole('alert')).toHaveTextContent(text);
    expect(props.onChanged).not.toHaveBeenCalled();
  });

  it('reports a failed preview without opening the dialog', async () => {
    trpcMocks.preview.mockRejectedValue(new Error('boom'));
    renderCard();
    await choose('Ana');

    expect(await screen.findByRole('alert')).toHaveTextContent('No se pudo cambiar el acceso');
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument();
  });

  it('offers a retry when the teachers cannot be loaded', async () => {
    trpcMocks.listUsers.mockRejectedValueOnce(new Error('boom'));
    renderCard();

    expect(await screen.findByRole('alert')).toHaveTextContent('No se pudo cargar el profesorado');
    await userEvent.click(screen.getByRole('button', { name: 'Reintentar' }));

    expect(await accessSelect()).toBeEnabled();
  });

  it('ignores a preview that arrives after switching classroom', async () => {
    let answer: (value: unknown) => void = () => undefined;
    trpcMocks.preview.mockReturnValue(new Promise((resolve) => (answer = resolve)));
    const { update } = renderCard();
    await choose('Ana');
    expect(await accessSelect()).toBeDisabled();

    update({ classroomId: 'classroom-2' });
    await act(async () => {
      answer({ reservations: [weekly] });
      await Promise.resolve();
    });

    expect(screen.queryByRole('dialog')).not.toBeInTheDocument();
    expect(await accessSelect()).toBeEnabled();
  });

  it('closes an open dialog when the classroom changes', async () => {
    const { update } = renderCard();
    await choose('Ana');
    await screen.findByRole('dialog');

    update({ classroomId: 'classroom-2' });

    expect(screen.queryByRole('dialog')).not.toBeInTheDocument();
  });
});
