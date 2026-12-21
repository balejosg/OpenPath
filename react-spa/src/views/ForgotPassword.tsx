import React from 'react';
import { Shield, ArrowLeft, Mail, AlertCircle } from 'lucide-react';
import { useT } from '../i18n/product-i18n';
import BrandLogo from '../components/BrandLogo';
import { useBranding } from '../lib/branding';

interface ForgotPasswordProps {
  onNavigateToLogin: () => void;
  onNavigateToReset: () => void;
}

const ForgotPassword: React.FC<ForgotPasswordProps> = ({
  onNavigateToLogin,
  onNavigateToReset,
}) => {
  const t = useT();
  const branding = useBranding();
  return (
    <div className="min-h-screen bg-gradient-to-br from-slate-900 via-slate-800 to-slate-900 flex items-center justify-center p-4">
      <div className="w-full max-w-md">
        {/* Logo */}
        <div className="text-center mb-8">
          <BrandLogo
            className="mx-auto mb-4 h-16 w-16 object-contain"
            fallback={
              <div className="inline-flex items-center justify-center w-16 h-16 bg-blue-600 rounded-2xl mb-4 shadow-lg shadow-blue-900/30">
                <Shield className="text-white" size={32} />
              </div>
            }
          />
          <h1 className={`text-2xl font-bold text-white ${branding.ready ? '' : 'invisible'}`}>
            {branding.name}
          </h1>
          <p className="text-slate-400 mt-1">{t('forgotPassword.subtitle')}</p>
        </div>

        {/* Card */}
        <div className="bg-white rounded-2xl shadow-xl p-8">
          <button
            onClick={onNavigateToLogin}
            className="flex items-center gap-2 text-slate-500 hover:text-slate-700 mb-6 text-sm font-medium transition-colors"
          >
            <ArrowLeft size={16} />
            {t('forgotPassword.backToSignIn')}
          </button>

          <div className="mb-6">
            <div className="flex items-start gap-3 p-4 bg-amber-50 border border-amber-200 rounded-lg">
              <AlertCircle className="text-amber-600 flex-shrink-0 mt-0.5" size={20} />
              <div>
                <h3 className="font-semibold text-amber-800 text-sm">
                  {t('forgotPassword.recoveryTitle')}
                </h3>
                <p className="text-amber-700 text-sm mt-1">{t('forgotPassword.recoveryBody')}</p>
              </div>
            </div>
          </div>

          <div className="space-y-4">
            <div className="text-center py-6 border-2 border-dashed border-slate-200 rounded-lg">
              <Mail className="mx-auto text-slate-400 mb-3" size={32} />
              <p className="text-slate-600 text-sm">{t('forgotPassword.requestToken')}</p>
            </div>

            <button
              onClick={onNavigateToReset}
              className="w-full bg-blue-600 hover:bg-blue-700 text-white font-semibold py-3 px-4 rounded-lg transition-colors shadow-sm"
            >
              {t('forgotPassword.haveToken')}
            </button>

            <div className="text-center">
              <button
                onClick={onNavigateToLogin}
                className="text-slate-500 hover:text-slate-700 text-sm font-medium transition-colors"
              >
                {t('common.cancel')}
              </button>
            </div>
          </div>
        </div>
      </div>
    </div>
  );
};

export default ForgotPassword;
