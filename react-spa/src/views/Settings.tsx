import React, { useRef, useState } from 'react';
import { Settings as SettingsIcon, Globe, Shield, Info, AlertCircle, Loader2 } from 'lucide-react';
import { setAuthSession } from '../lib/auth-storage';
import { trpc } from '../lib/trpc';
import { reportError } from '../lib/reportError';
import { Modal } from '../components/ui/Modal';
import { useOpenPathI18n, type ProductLocalePreference } from '../i18n/product-i18n';

interface SettingsProps {
  notificationsSection?: React.ReactNode;
}

const Settings: React.FC<SettingsProps> = ({ notificationsSection }) => {
  const { localePreference, setLocalePreference, t } = useOpenPathI18n();
  const [showPasswordModal, setShowPasswordModal] = useState(false);
  const [currentPassword, setCurrentPassword] = useState('');
  const [newPassword, setNewPassword] = useState('');
  const [confirmPassword, setConfirmPassword] = useState('');
  const [passwordError, setPasswordError] = useState('');
  const [passwordSuccess, setPasswordSuccess] = useState(false);
  const [isChangingPassword, setIsChangingPassword] = useState(false);
  const passwordResetTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);

  const clearPasswordResetTimer = () => {
    if (!passwordResetTimerRef.current) return;
    clearTimeout(passwordResetTimerRef.current);
    passwordResetTimerRef.current = null;
  };

  const closePasswordModal = () => {
    clearPasswordResetTimer();
    setShowPasswordModal(false);
  };

  const openPasswordModal = () => {
    clearPasswordResetTimer();
    setCurrentPassword('');
    setNewPassword('');
    setConfirmPassword('');
    setPasswordError('');
    setPasswordSuccess(false);
    setShowPasswordModal(true);
  };

  const handleChangePassword = async () => {
    clearPasswordResetTimer();
    setPasswordError('');

    if (!currentPassword || !newPassword || !confirmPassword) {
      setPasswordError(t('settings.password.required'));
      return;
    }

    if (newPassword.length < 8) {
      setPasswordError(t('settings.password.minLength'));
      return;
    }

    if (newPassword !== confirmPassword) {
      setPasswordError(t('settings.password.mismatch'));
      return;
    }

    try {
      setIsChangingPassword(true);
      const result = await (
        trpc as unknown as {
          auth: {
            changePassword: {
              mutate: (input: { currentPassword: string; newPassword: string }) => Promise<{
                accessToken?: unknown;
                refreshToken?: unknown;
                sessionTransport?: unknown;
                user?: unknown;
              } | null>;
            };
          };
        }
      ).auth.changePassword.mutate({
        currentPassword,
        newPassword,
      });

      if (
        result &&
        typeof result.accessToken === 'string' &&
        typeof result.refreshToken === 'string'
      ) {
        setAuthSession(
          result.accessToken,
          result.refreshToken,
          result.user,
          result.sessionTransport === 'cookie' ? 'cookie' : 'token'
        );
      }

      setPasswordSuccess(true);
      passwordResetTimerRef.current = setTimeout(() => {
        setShowPasswordModal(false);
        setCurrentPassword('');
        setNewPassword('');
        setConfirmPassword('');
        setPasswordSuccess(false);
        passwordResetTimerRef.current = null;
      }, 1500);
    } catch (err) {
      reportError('Failed to change password:', err);
      setPasswordError(t('settings.password.changeError'));
    } finally {
      setIsChangingPassword(false);
    }
  };

  const languageOptions: readonly { value: ProductLocalePreference; label: string }[] = [
    { value: 'auto', label: t('settings.language.auto') },
    { value: 'es', label: t('settings.language.es') },
    { value: 'en', label: t('settings.language.en') },
  ];

  return (
    <div className="space-y-6">
      <div className="flex items-center gap-3">
        <div className="p-2 bg-slate-100 rounded-lg">
          <SettingsIcon className="text-slate-600" size={24} />
        </div>
        <div>
          <h1 className="text-xl font-bold text-slate-800">{t('settings.title')}</h1>
          <p className="text-sm text-slate-500">{t('settings.subtitle')}</p>
        </div>
      </div>

      {notificationsSection ? <div>{notificationsSection}</div> : null}

      <div className="grid grid-cols-1 md:grid-cols-2 gap-6">
        <div className="bg-white rounded-xl border border-slate-200 p-6 shadow-sm">
          <div className="flex items-center gap-3 mb-4">
            <div className="p-2 bg-blue-50 rounded-lg">
              <Globe className="text-blue-600" size={20} />
            </div>
            <div>
              <h2 className="font-semibold text-slate-800">{t('settings.language.title')}</h2>
              <p className="text-xs text-slate-500">{t('settings.language.description')}</p>
            </div>
          </div>
          <div
            role="radiogroup"
            aria-label={t('settings.language.ariaLabel')}
            className="space-y-2"
          >
            {languageOptions.map((option) => (
              <label
                key={option.value}
                className={`flex items-center justify-between rounded-lg border px-3 py-2.5 text-sm cursor-pointer transition-colors ${
                  localePreference === option.value
                    ? 'border-blue-300 bg-blue-50 text-blue-900 font-medium'
                    : 'border-slate-200 bg-white text-slate-700 hover:bg-slate-50'
                }`}
              >
                <span>{option.label}</span>
                <input
                  type="radio"
                  name="display-language"
                  value={option.value}
                  checked={localePreference === option.value}
                  onChange={() => setLocalePreference(option.value)}
                  className="h-4 w-4 text-blue-600"
                />
              </label>
            ))}
          </div>
        </div>

        <div className="bg-white rounded-xl border border-slate-200 p-6 shadow-sm">
          <div className="flex items-center gap-3 mb-4">
            <div className="p-2 bg-green-50 rounded-lg">
              <Shield className="text-green-600" size={20} />
            </div>
            <h2 className="font-semibold text-slate-800">{t('settings.security.title')}</h2>
          </div>
          <div className="space-y-4">
            <div className="flex items-center justify-between">
              <span className="text-sm text-slate-600">{t('settings.security.twoFactor')}</span>
              <span className="text-xs bg-amber-100 text-amber-700 px-2 py-1 rounded font-medium">
                {t('settings.security.comingSoon')}
              </span>
            </div>
            <div className="flex items-start justify-between gap-4">
              <span className="text-sm text-slate-600">
                {t('settings.security.sessionProtection')}
              </span>
              <span className="text-sm text-slate-800 font-medium text-right">
                {t('settings.security.managedByServer')}
              </span>
            </div>
            <button
              type="button"
              onClick={openPasswordModal}
              className="w-full mt-2 text-sm text-blue-600 hover:text-blue-800 font-medium py-2 border border-blue-200 rounded-lg hover:bg-blue-50 transition-colors touch:min-h-11"
            >
              {t('settings.security.changePassword')}
            </button>
          </div>
        </div>
      </div>

      <div className="flex items-center gap-2 text-sm text-slate-400 pt-4">
        <Info size={16} />
        <span>{t('settings.autoSaved')}</span>
      </div>

      {showPasswordModal && (
        <Modal
          isOpen
          onClose={closePasswordModal}
          title={t('settings.password.title')}
          className="max-w-md"
        >
          {passwordSuccess ? (
            <div className="text-center py-8">
              <div className="w-16 h-16 bg-green-100 rounded-full flex items-center justify-center mx-auto mb-4">
                <Shield className="text-green-600" size={32} />
              </div>
              <p className="text-green-700 font-medium">{t('settings.password.success')}</p>
            </div>
          ) : (
            <div className="space-y-4">
              <div>
                <label className="block text-sm font-medium text-slate-700 mb-1">
                  {t('settings.password.current')}
                </label>
                <input
                  type="password"
                  value={currentPassword}
                  onChange={(e) => setCurrentPassword(e.target.value)}
                  placeholder={t('settings.password.currentPlaceholder')}
                  className="w-full border border-slate-300 rounded-lg px-3 py-2 text-sm focus:ring-2 focus:ring-blue-500 outline-none"
                />
              </div>
              <div>
                <label className="block text-sm font-medium text-slate-700 mb-1">
                  {t('settings.password.new')}
                </label>
                <input
                  type="password"
                  value={newPassword}
                  onChange={(e) => setNewPassword(e.target.value)}
                  placeholder={t('settings.password.newPlaceholder')}
                  className="w-full border border-slate-300 rounded-lg px-3 py-2 text-sm focus:ring-2 focus:ring-blue-500 outline-none"
                />
              </div>
              <div>
                <label className="block text-sm font-medium text-slate-700 mb-1">
                  {t('settings.password.confirm')}
                </label>
                <input
                  type="password"
                  value={confirmPassword}
                  onChange={(e) => setConfirmPassword(e.target.value)}
                  placeholder={t('settings.password.confirmPlaceholder')}
                  className={`w-full border rounded-lg px-3 py-2 text-sm focus:ring-2 focus:ring-blue-500 outline-none ${passwordError ? 'border-red-300' : 'border-slate-300'}`}
                />
              </div>

              {passwordError && (
                <p className="text-red-500 text-xs flex items-center gap-1">
                  <AlertCircle size={12} /> {passwordError}
                </p>
              )}

              <div className="flex gap-3 pt-2">
                <button
                  onClick={closePasswordModal}
                  className="flex-1 px-4 py-2 border border-slate-300 rounded-lg text-slate-700 hover:bg-slate-50 touch:min-h-11"
                >
                  {t('common.cancel')}
                </button>
                <button
                  onClick={() => void handleChangePassword()}
                  disabled={isChangingPassword}
                  className="flex-1 px-4 py-2 bg-blue-600 text-white rounded-lg hover:bg-blue-700 font-medium disabled:opacity-60 disabled:cursor-not-allowed touch:min-h-11"
                >
                  {isChangingPassword ? (
                    <span className="inline-flex items-center gap-2">
                      <Loader2 size={16} className="animate-spin" /> {t('settings.password.saving')}
                    </span>
                  ) : (
                    t('settings.password.title')
                  )}
                </button>
              </div>
            </div>
          )}
        </Modal>
      )}
    </div>
  );
};

export default Settings;
