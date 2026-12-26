import React, { useEffect, useRef } from 'react';
import { useGoogleAuth, GoogleCredentialResponse } from '../hooks/useGoogleAuth';
import '../types/google.d'; // Import for global Window type augmentation
import { useT } from '../i18n/product-i18n';

interface GoogleLoginButtonProps {
  onSuccess: (idToken: string) => void;
  disabled?: boolean;
}

/** Google draws its button at a fixed pixel width, within these limits. */
const MIN_BUTTON_WIDTH = 200;
const MAX_BUTTON_WIDTH = 300;

const GoogleLoginButton: React.FC<GoogleLoginButtonProps> = ({ onSuccess, disabled }) => {
  const { isLoaded, initGoogleAuth } = useGoogleAuth();
  const containerRef = useRef<HTMLDivElement>(null);
  const googleButtonRef = useRef<HTMLDivElement>(null);
  const onSuccessRef = useRef(onSuccess);
  const t = useT();

  useEffect(() => {
    onSuccessRef.current = onSuccess;
  }, [onSuccess]);

  useEffect(() => {
    const container = containerRef.current;
    const target = googleButtonRef.current;
    if (!isLoaded || disabled || !container || !target) return undefined;

    initGoogleAuth((response: GoogleCredentialResponse) => {
      onSuccessRef.current(response.credential);
    });

    let drawnWidth = 0;
    const draw = () => {
      const available = container.clientWidth;
      // Nothing to measure while hidden: keep what is drawn.
      if (!available && drawnWidth) return;
      const width = available
        ? Math.min(Math.max(available, MIN_BUTTON_WIDTH), MAX_BUTTON_WIDTH)
        : MAX_BUTTON_WIDTH;
      if (width === drawnWidth) return;
      drawnWidth = width;

      target.replaceChildren();
      window.google?.accounts.id.renderButton(target, {
        theme: 'outline',
        size: 'large',
        width: String(width),
        text: 'signin_with',
        shape: 'rectangular',
        logo_alignment: 'left',
      });
    };

    draw();
    const observer = typeof ResizeObserver === 'undefined' ? null : new ResizeObserver(draw);
    observer?.observe(container);
    return () => {
      observer?.disconnect();
    };
  }, [isLoaded, disabled, initGoogleAuth]);

  return (
    // Its content does not widen it, so it follows the space around it in both directions.
    <div
      ref={containerRef}
      className="w-full flex justify-center my-4 [contain:inline-size]"
      data-testid="google-login-container"
    >
      <div
        className={`${disabled === true ? 'opacity-50 pointer-events-none' : ''} flex w-full justify-center`}
      >
        {!isLoaded && disabled !== true && (
          <div
            className="w-full max-w-[300px] h-10 bg-slate-100 animate-pulse rounded-lg border border-slate-200"
            aria-label={t('googleLogin.loadingButton')}
          />
        )}
        {/* 
          This div is ONLY managed by Google SDK, not by React.
          React will not try to update/remove its children.
        */}
        <div
          ref={googleButtonRef}
          id="google-signin-btn"
          data-testid="google-signin-btn"
          className={isLoaded && !disabled ? '' : 'hidden'}
        />
      </div>
    </div>
  );
};

export default GoogleLoginButton;
