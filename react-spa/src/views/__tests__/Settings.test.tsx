import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest';
import { render, screen, fireEvent, waitFor, within } from '@testing-library/react';
import { OpenPathI18nProvider } from '../../i18n/product-i18n';
import Settings from '../Settings';
import Register from '../Register';

const { mockChangePassword, mockRegister, mockReportError } = vi.hoisted(() => ({
  mockChangePassword: vi.fn(),
  mockRegister: vi.fn(),
  mockReportError: vi.fn(),
}));

vi.mock('../../lib/trpc', () => ({
  trpc: {
    auth: {
      changePassword: {
        mutate: mockChangePassword,
      },
      register: {
        mutate: mockRegister,
      },
    },
  },
}));

vi.mock('../../lib/reportError', () => ({
  reportError: mockReportError,
}));

describe('Settings View - Change Password', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    window.localStorage.clear();
    mockChangePassword.mockResolvedValue({ success: true });
    mockRegister.mockResolvedValue({ success: true });
  });

  afterEach(() => {
    vi.useRealTimers();
    window.localStorage.clear();
  });

  it('does not render deprecated operational or API token sections', () => {
    render(<Settings />);

    expect(screen.queryByText('API Keys')).not.toBeInTheDocument();
    expect(screen.queryByText('Database')).not.toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Create token' })).not.toBeInTheDocument();
    expect(screen.queryByText(/OpenPath v/i)).not.toBeInTheDocument();
  });

  it('blocks submit when required fields are missing', async () => {
    render(<Settings />);

    fireEvent.click(screen.getByRole('button', { name: 'Change password' }));
    fireEvent.click(
      within(screen.getByRole('dialog')).getByRole('button', { name: 'Change password' })
    );

    expect(await screen.findByText('All fields are required')).toBeInTheDocument();
    expect(mockChangePassword).not.toHaveBeenCalled();
  });

  it('shows API error when change password fails', async () => {
    mockChangePassword.mockRejectedValueOnce(new Error('invalid current password'));

    render(<Settings />);

    fireEvent.click(screen.getByRole('button', { name: 'Change password' }));
    fireEvent.change(screen.getByPlaceholderText('Enter your current password'), {
      target: { value: 'wrong-password' },
    });
    fireEvent.change(screen.getByPlaceholderText('Minimum 8 characters'), {
      target: { value: 'NewPassword123!' },
    });
    fireEvent.change(screen.getByPlaceholderText('Repeat the new password'), {
      target: { value: 'NewPassword123!' },
    });

    fireEvent.click(
      within(screen.getByRole('dialog')).getByRole('button', { name: 'Change password' })
    );

    expect(
      await screen.findByText('Unable to change password. Check your current password.')
    ).toBeInTheDocument();
  });

  it('calls API and shows success message', async () => {
    render(<Settings />);

    fireEvent.click(screen.getByRole('button', { name: 'Change password' }));
    fireEvent.change(screen.getByPlaceholderText('Enter your current password'), {
      target: { value: 'CurrentPassword123!' },
    });
    fireEvent.change(screen.getByPlaceholderText('Minimum 8 characters'), {
      target: { value: 'NewPassword123!' },
    });
    fireEvent.change(screen.getByPlaceholderText('Repeat the new password'), {
      target: { value: 'NewPassword123!' },
    });

    fireEvent.click(
      within(screen.getByRole('dialog')).getByRole('button', { name: 'Change password' })
    );

    await waitFor(() => {
      expect(mockChangePassword).toHaveBeenCalledWith({
        currentPassword: 'CurrentPassword123!',
        newPassword: 'NewPassword123!',
      });
    });

    expect(await screen.findByText('Password updated.')).toBeInTheDocument();
  });

  it('stores the new session returned after changing the password', async () => {
    mockChangePassword.mockResolvedValue({
      success: true,
      accessToken: 'new-access',
      refreshToken: 'new-refresh',
      sessionTransport: 'token',
      expiresIn: 3600,
      user: { id: 'u1', email: 'teacher@example.com', name: 'Teacher', roles: [] },
    });

    render(<Settings />);

    fireEvent.click(screen.getByRole('button', { name: 'Change password' }));
    fireEvent.change(screen.getByPlaceholderText('Enter your current password'), {
      target: { value: 'CurrentPassword123!' },
    });
    fireEvent.change(screen.getByPlaceholderText('Minimum 8 characters'), {
      target: { value: 'NewPassword123!' },
    });
    fireEvent.change(screen.getByPlaceholderText('Repeat the new password'), {
      target: { value: 'NewPassword123!' },
    });

    fireEvent.click(
      within(screen.getByRole('dialog')).getByRole('button', { name: 'Change password' })
    );

    expect(await screen.findByText('Password updated.')).toBeInTheDocument();
    expect(window.localStorage.getItem('openpath_access_token')).toBe('new-access');
    expect(window.localStorage.getItem('openpath_refresh_token')).toBe('new-refresh');
    expect(window.localStorage.getItem('openpath_user')).toContain('teacher@example.com');
  });

  it('keeps working when the password change response does not include a session', async () => {
    mockChangePassword.mockResolvedValue({ success: true });
    window.localStorage.setItem('openpath_access_token', 'existing-access');

    render(<Settings />);

    fireEvent.click(screen.getByRole('button', { name: 'Change password' }));
    fireEvent.change(screen.getByPlaceholderText('Enter your current password'), {
      target: { value: 'CurrentPassword123!' },
    });
    fireEvent.change(screen.getByPlaceholderText('Minimum 8 characters'), {
      target: { value: 'NewPassword123!' },
    });
    fireEvent.change(screen.getByPlaceholderText('Repeat the new password'), {
      target: { value: 'NewPassword123!' },
    });

    fireEvent.click(
      within(screen.getByRole('dialog')).getByRole('button', { name: 'Change password' })
    );

    expect(await screen.findByText('Password updated.')).toBeInTheDocument();
    expect(window.localStorage.getItem('openpath_access_token')).toBe('existing-access');
  });

  it('validates password length and confirmation before calling the API', async () => {
    render(<Settings />);

    fireEvent.click(screen.getByRole('button', { name: 'Change password' }));
    fireEvent.change(screen.getByPlaceholderText('Enter your current password'), {
      target: { value: 'CurrentPassword123!' },
    });
    fireEvent.change(screen.getByPlaceholderText('Minimum 8 characters'), {
      target: { value: 'short' },
    });
    fireEvent.change(screen.getByPlaceholderText('Repeat the new password'), {
      target: { value: 'short' },
    });

    fireEvent.click(
      within(screen.getByRole('dialog')).getByRole('button', { name: 'Change password' })
    );
    expect(
      await screen.findByText('New password must be at least 8 characters')
    ).toBeInTheDocument();
    expect(mockChangePassword).not.toHaveBeenCalled();

    fireEvent.change(screen.getByPlaceholderText('Minimum 8 characters'), {
      target: { value: 'NewPassword123!' },
    });
    fireEvent.change(screen.getByPlaceholderText('Repeat the new password'), {
      target: { value: 'MismatchPassword123!' },
    });

    fireEvent.click(
      within(screen.getByRole('dialog')).getByRole('button', { name: 'Change password' })
    );
    expect(await screen.findByText('Passwords do not match')).toBeInTheDocument();
    expect(mockChangePassword).not.toHaveBeenCalled();
  });

  it('closes and resets the modal after a successful password change', async () => {
    render(<Settings />);

    fireEvent.click(screen.getByRole('button', { name: 'Change password' }));
    fireEvent.change(screen.getByPlaceholderText('Enter your current password'), {
      target: { value: 'CurrentPassword123!' },
    });
    fireEvent.change(screen.getByPlaceholderText('Minimum 8 characters'), {
      target: { value: 'NewPassword123!' },
    });
    fireEvent.change(screen.getByPlaceholderText('Repeat the new password'), {
      target: { value: 'NewPassword123!' },
    });

    fireEvent.click(
      within(screen.getByRole('dialog')).getByRole('button', { name: 'Change password' })
    );

    expect(await screen.findByText('Password updated.')).toBeInTheDocument();

    await waitFor(
      () => {
        expect(screen.queryByText('Password updated.')).not.toBeInTheDocument();
      },
      { timeout: 2500 }
    );

    fireEvent.click(screen.getByRole('button', { name: 'Change password' }));
    expect(screen.getByPlaceholderText('Enter your current password')).toHaveValue('');
    expect(screen.getByPlaceholderText('Minimum 8 characters')).toHaveValue('');
    expect(screen.getByPlaceholderText('Repeat the new password')).toHaveValue('');
  });

  it('closes the modal and clears previous validation state when cancelled', async () => {
    render(<Settings />);

    fireEvent.click(screen.getByRole('button', { name: 'Change password' }));
    fireEvent.change(screen.getByPlaceholderText('Enter your current password'), {
      target: { value: 'CurrentPassword123!' },
    });
    fireEvent.change(screen.getByPlaceholderText('Minimum 8 characters'), {
      target: { value: 'MismatchPassword123!' },
    });
    fireEvent.change(screen.getByPlaceholderText('Repeat the new password'), {
      target: { value: 'OtherPassword123!' },
    });
    fireEvent.click(
      within(screen.getByRole('dialog')).getByRole('button', { name: 'Change password' })
    );

    expect(await screen.findByText('Passwords do not match')).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Cancel' }));
    await waitFor(() => {
      expect(screen.queryByText('Passwords do not match')).not.toBeInTheDocument();
    });

    fireEvent.click(screen.getByRole('button', { name: 'Change password' }));
    expect(screen.queryByText('Passwords do not match')).not.toBeInTheDocument();
    expect(screen.getByPlaceholderText('Enter your current password')).toHaveValue('');
  });

  it('switches and persists the display language without rendering disconnected notification toggles', async () => {
    const { unmount } = render(
      <OpenPathI18nProvider>
        <Settings />
      </OpenPathI18nProvider>
    );

    expect(screen.queryByRole('checkbox', { name: 'Security alerts' })).not.toBeInTheDocument();
    expect(screen.queryByRole('checkbox', { name: 'New domain requests' })).not.toBeInTheDocument();
    expect(screen.queryByRole('checkbox', { name: 'Weekly reports' })).not.toBeInTheDocument();

    const spanishRadio = screen.getByRole('radio', { name: 'Español' });
    expect(screen.getByRole('radio', { name: 'Automatic (browser)' })).toBeChecked();

    fireEvent.click(spanishRadio);

    expect(await screen.findByRole('heading', { name: 'Ajustes' })).toBeInTheDocument();
    expect(screen.getByRole('radio', { name: 'Español' })).toBeChecked();

    unmount();
    render(
      <OpenPathI18nProvider>
        <Settings
          notificationsSection={<div data-testid="custom-notifications">Push alerts</div>}
        />
      </OpenPathI18nProvider>
    );

    expect(screen.getByRole('heading', { name: 'Ajustes' })).toBeInTheDocument();
    expect(screen.getByRole('radio', { name: 'Español' })).toBeChecked();
    expect(screen.getByTestId('custom-notifications')).toHaveTextContent('Push alerts');
  });
});

describe('Register View', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mockRegister.mockResolvedValue({ success: true });
  });

  afterEach(() => {
    vi.useRealTimers();
    window.localStorage.clear();
  });

  it('does not expose Google signup affordances', () => {
    const onRegister = vi.fn();
    const onNavigateToLogin = vi.fn();

    render(<Register onRegister={onRegister} onNavigateToLogin={onNavigateToLogin} />);

    expect(screen.getByText('Institution registration')).toBeInTheDocument();
    expect(screen.queryByText(/google/i)).not.toBeInTheDocument();
    expect(screen.queryByText('Or continue with')).not.toBeInTheDocument();
  });

  it('shows short-password validation and blocks submission', async () => {
    const onRegister = vi.fn();

    render(<Register onRegister={onRegister} onNavigateToLogin={vi.fn()} />);

    fireEvent.change(screen.getByPlaceholderText('Your full name'), {
      target: { value: 'Admin User' },
    });
    fireEvent.change(screen.getByPlaceholderText('admin@school.edu'), {
      target: { value: 'admin@example.edu' },
    });
    fireEvent.change(screen.getByPlaceholderText('Minimum 8 characters'), {
      target: { value: 'short' },
    });
    fireEvent.change(screen.getByPlaceholderText('••••••••'), {
      target: { value: 'short' },
    });

    const form = screen.getByRole('button', { name: /create account/i }).closest('form');
    if (!(form instanceof HTMLFormElement)) {
      throw new Error('Expected register form to be rendered');
    }
    fireEvent.submit(form);

    expect(await screen.findByText('Password must be at least 8 characters')).toBeInTheDocument();
    expect(screen.getByText('Minimum 8 characters')).toBeInTheDocument();
    expect(mockRegister).not.toHaveBeenCalled();
  });

  it('shows mismatch validation and prevents submission', async () => {
    render(<Register onRegister={vi.fn()} onNavigateToLogin={vi.fn()} />);

    fireEvent.change(screen.getByPlaceholderText('Your full name'), {
      target: { value: 'Admin User' },
    });
    fireEvent.change(screen.getByPlaceholderText('admin@school.edu'), {
      target: { value: 'admin@example.edu' },
    });
    fireEvent.change(screen.getByPlaceholderText('Minimum 8 characters'), {
      target: { value: 'Password123!' },
    });
    fireEvent.change(screen.getByPlaceholderText('••••••••'), {
      target: { value: 'Mismatch123!' },
    });

    const form = screen.getByRole('button', { name: /create account/i }).closest('form');
    if (!(form instanceof HTMLFormElement)) {
      throw new Error('Expected register form to be rendered');
    }
    fireEvent.submit(form);

    expect(await screen.findAllByText('Passwords do not match')).toHaveLength(2);
    expect(mockRegister).not.toHaveBeenCalled();
  });

  it('submits a normalized payload and redirects after success', async () => {
    const onRegister = vi.fn();

    render(<Register onRegister={onRegister} onNavigateToLogin={vi.fn()} />);

    fireEvent.change(screen.getByPlaceholderText('Your full name'), {
      target: { value: '  Ada Lovelace  ' },
    });
    fireEvent.change(screen.getByPlaceholderText('admin@school.edu'), {
      target: { value: '  ADMIN@Example.EDU  ' },
    });
    fireEvent.change(screen.getByRole('combobox'), {
      target: { value: 'systems_admin' },
    });
    fireEvent.change(screen.getByPlaceholderText('Minimum 8 characters'), {
      target: { value: 'Password123!' },
    });
    fireEvent.change(screen.getByPlaceholderText('••••••••'), {
      target: { value: 'Password123!' },
    });

    fireEvent.click(screen.getByRole('button', { name: /create account/i }));

    await waitFor(() => {
      expect(mockRegister).toHaveBeenCalledWith({
        name: 'Ada Lovelace',
        email: 'admin@example.edu',
        password: 'Password123!',
      });
    });
    expect(
      await screen.findByText(/Account created successfully\. Redirecting to the dashboard\.\.\./i)
    ).toBeInTheDocument();

    await waitFor(
      () => {
        expect(onRegister).toHaveBeenCalledTimes(1);
      },
      { timeout: 2000 }
    );
  });

  it('surfaces registration API failures and reports them', async () => {
    const onRegister = vi.fn();
    mockRegister.mockRejectedValueOnce(
      Object.assign(new Error('Correo ya registrado'), { data: { code: 'CONFLICT' } })
    );

    render(<Register onRegister={onRegister} onNavigateToLogin={vi.fn()} />);

    fireEvent.change(screen.getByPlaceholderText('Your full name'), {
      target: { value: 'Admin User' },
    });
    fireEvent.change(screen.getByPlaceholderText('admin@school.edu'), {
      target: { value: 'admin@example.edu' },
    });
    fireEvent.change(screen.getByPlaceholderText('Minimum 8 characters'), {
      target: { value: 'Password123!' },
    });
    fireEvent.change(screen.getByPlaceholderText('••••••••'), {
      target: { value: 'Password123!' },
    });

    fireEvent.click(screen.getByRole('button', { name: /create account/i }));

    expect(
      await screen.findByText(
        'An account with this email already exists. Sign in or recover your password.'
      )
    ).toBeInTheDocument();
    expect(screen.queryByText('Correo ya registrado')).not.toBeInTheDocument();
    expect(mockReportError).toHaveBeenCalledWith('Failed to register user:', expect.any(Error));
    expect(onRegister).not.toHaveBeenCalled();
  });

  it('navigates back to the login screen when requested', () => {
    const onNavigateToLogin = vi.fn();

    render(<Register onRegister={vi.fn()} onNavigateToLogin={onNavigateToLogin} />);

    fireEvent.click(screen.getByRole('button', { name: 'Sign in' }));

    expect(onNavigateToLogin).toHaveBeenCalledTimes(1);
  });
});
