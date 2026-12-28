import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { fireEvent, render, screen, waitFor } from '@testing-library/react';

import { PRODUCT_LOCALE_STORAGE_KEY } from '../../i18n/product-i18n';
import Register from '../Register';

const makeTrpcError = (message: string, code: string) =>
  Object.assign(new Error(message), { data: { code } });

function fillRegisterForm(): void {
  const [nameInput, emailInput, passwordInput, confirmInput] = Array.from(
    document.querySelectorAll<HTMLInputElement>('input')
  );
  fireEvent.change(nameInput, { target: { value: 'Admin User' } });
  fireEvent.change(emailInput, { target: { value: 'admin@example.edu' } });
  fireEvent.change(passwordInput, { target: { value: 'SecurePassword123!' } });
  fireEvent.change(confirmInput, { target: { value: 'SecurePassword123!' } });
}

const { mockRegister, mockReportError } = vi.hoisted(() => ({
  mockRegister: vi.fn(),
  mockReportError: vi.fn(),
}));

vi.mock('../../lib/trpc', () => ({
  trpc: {
    auth: {
      register: {
        mutate: mockRegister,
      },
    },
  },
}));

vi.mock('../../lib/reportError', () => ({
  reportError: mockReportError,
}));

describe('Register View', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mockRegister.mockResolvedValue({ success: true });
  });

  afterEach(() => {
    localStorage.removeItem(PRODUCT_LOCALE_STORAGE_KEY);
  });

  it('normalizes the registration payload and redirects after success', async () => {
    const onRegister = vi.fn();

    render(<Register onRegister={onRegister} onNavigateToLogin={vi.fn()} />);

    fireEvent.change(screen.getByPlaceholderText('Your full name'), {
      target: { value: '  Ada Lovelace  ' },
    });
    fireEvent.change(screen.getByPlaceholderText('admin@school.edu'), {
      target: { value: '  ADMIN@Example.EDU  ' },
    });
    fireEvent.change(screen.getByPlaceholderText('Minimum 8 characters'), {
      target: { value: 'SecurePassword123!' },
    });
    fireEvent.change(screen.getByPlaceholderText('••••••••'), {
      target: { value: 'SecurePassword123!' },
    });

    fireEvent.click(screen.getByRole('button', { name: /create account/i }));

    await waitFor(() => {
      expect(mockRegister).toHaveBeenCalledWith({
        name: 'Ada Lovelace',
        email: 'admin@example.edu',
        password: 'SecurePassword123!',
      });
    });

    expect(await screen.findByText(/Account created successfully/i)).toBeInTheDocument();

    await waitFor(
      () => {
        expect(onRegister).toHaveBeenCalledTimes(1);
      },
      { timeout: 2000 }
    );
  });

  it('surfaces registration failures, reports them, and lets the user navigate back to login', async () => {
    const onNavigateToLogin = vi.fn();
    mockRegister.mockRejectedValueOnce(makeTrpcError('Correo ya registrado', 'CONFLICT'));

    render(<Register onRegister={vi.fn()} onNavigateToLogin={onNavigateToLogin} />);

    fireEvent.change(screen.getByPlaceholderText('Your full name'), {
      target: { value: 'Admin User' },
    });
    fireEvent.change(screen.getByPlaceholderText('admin@school.edu'), {
      target: { value: 'admin@example.edu' },
    });
    fireEvent.change(screen.getByPlaceholderText('Minimum 8 characters'), {
      target: { value: 'SecurePassword123!' },
    });
    fireEvent.change(screen.getByPlaceholderText('••••••••'), {
      target: { value: 'SecurePassword123!' },
    });

    fireEvent.click(screen.getByRole('button', { name: /create account/i }));

    expect(
      await screen.findByText(
        'An account with this email already exists. Sign in or recover your password.'
      )
    ).toBeInTheDocument();
    expect(screen.queryByText('Correo ya registrado')).not.toBeInTheDocument();
    expect(mockReportError).toHaveBeenCalledWith('Failed to register user:', expect.any(Error));

    fireEvent.click(screen.getByRole('button', { name: 'Sign in' }));
    expect(onNavigateToLogin).toHaveBeenCalledTimes(1);
  });

  it.each([
    {
      code: 'CONFLICT',
      expected: 'Ya existe una cuenta con este correo. Inicia sesión o recupera la contraseña.',
    },
    {
      code: 'BAD_REQUEST',
      expected: 'Revisa el nombre, el correo y la contraseña, e inténtalo de nuevo.',
    },
    {
      code: 'INTERNAL_SERVER_ERROR',
      expected: 'No se pudo registrar la cuenta',
    },
  ])(
    'shows the Spanish registration message for $code and hides the server text',
    async ({ code, expected }) => {
      localStorage.setItem(PRODUCT_LOCALE_STORAGE_KEY, 'es');
      mockRegister.mockRejectedValueOnce(makeTrpcError('Server register detail', code));

      render(<Register onRegister={vi.fn()} onNavigateToLogin={vi.fn()} />);
      fillRegisterForm();
      fireEvent.click(screen.getByRole('button', { name: 'Crear cuenta' }));

      expect(await screen.findByText(expected)).toBeInTheDocument();
      expect(screen.queryByText('Server register detail')).not.toBeInTheDocument();
    }
  );

  it.each([
    {
      code: 'CONFLICT',
      expected: 'An account with this email already exists. Sign in or recover your password.',
    },
    {
      code: 'BAD_REQUEST',
      expected: 'Check the name, the email and the password, and try again.',
    },
    {
      code: 'INTERNAL_SERVER_ERROR',
      expected: 'Unable to register account',
    },
  ])(
    'shows the English registration message for $code and hides the server text',
    async ({ code, expected }) => {
      mockRegister.mockRejectedValueOnce(makeTrpcError('Server register detail', code));

      render(<Register onRegister={vi.fn()} onNavigateToLogin={vi.fn()} />);
      fillRegisterForm();
      fireEvent.click(screen.getByRole('button', { name: /create account/i }));

      expect(await screen.findByText(expected)).toBeInTheDocument();
      expect(screen.queryByText('Server register detail')).not.toBeInTheDocument();
    }
  );
});
