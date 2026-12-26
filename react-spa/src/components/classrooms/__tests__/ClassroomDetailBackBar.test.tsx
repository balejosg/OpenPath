import { createRef } from 'react';
import { fireEvent, render, screen } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import { OpenPathI18nProvider } from '../../../i18n/product-i18n';
import ClassroomDetailBackBar from '../ClassroomDetailBackBar';

const LONG_NAME = 'Laboratorio de informatica de la segunda planta, edificio norte';

describe('ClassroomDetailBackBar', () => {
  it('goes back to the list from a button named after it', () => {
    const onBack = vi.fn();
    render(<ClassroomDetailBackBar classroomName="Lab 1" onBack={onBack} />);

    fireEvent.click(screen.getByRole('button', { name: 'Classrooms' }));

    expect(onBack).toHaveBeenCalledTimes(1);
    expect(screen.getByRole('button', { name: 'Classrooms' })).toHaveAttribute('type', 'button');
  });

  it('reads "Aulas" in Spanish', () => {
    render(
      <OpenPathI18nProvider locale="es">
        <ClassroomDetailBackBar classroomName="Lab 1" onBack={vi.fn()} />
      </OpenPathI18nProvider>
    );

    expect(screen.getByRole('button', { name: 'Aulas' })).toBeInTheDocument();
  });

  it('cuts a long name with a mouse, with the full text in the title, and wraps it on touch', () => {
    render(<ClassroomDetailBackBar classroomName={LONG_NAME} onBack={vi.fn()} />);

    const name = screen.getByTitle(LONG_NAME);
    expect(name).toHaveTextContent(LONG_NAME);
    expect(name).toHaveClass('truncate', 'min-w-0', 'touch:whitespace-normal', 'touch:text-clip');
  });

  it('is only shown below the side by side width and is a full touch target', () => {
    const buttonRef = createRef<HTMLButtonElement>();
    const { container } = render(
      <ClassroomDetailBackBar classroomName="Lab 1" onBack={vi.fn()} buttonRef={buttonRef} />
    );

    expect(container.firstElementChild).toHaveClass('xl:hidden');
    expect(buttonRef.current).toBe(screen.getByRole('button', { name: 'Classrooms' }));
    expect(buttonRef.current).toHaveClass('touch:min-h-11');
  });
});
