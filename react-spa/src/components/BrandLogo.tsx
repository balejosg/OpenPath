import React, { useState } from 'react';

import { useBranding } from '../lib/branding';

interface BrandLogoProps {
  /** Shown when no logo is configured or the configured one cannot be loaded. */
  fallback: React.ReactNode;
  className?: string;
}

const BrandLogo: React.FC<BrandLogoProps> = ({ fallback, className }) => {
  const { logoUrl, ready } = useBranding();
  const [failedUrl, setFailedUrl] = useState<string | null>(null);

  if (!ready) {
    return <div className="invisible">{fallback}</div>;
  }
  if (!logoUrl || logoUrl === failedUrl) {
    return <>{fallback}</>;
  }
  // Decorative: the brand name is always next to it or in the page heading.
  return (
    <img
      data-testid="brand-logo"
      src={logoUrl}
      alt=""
      className={className}
      onError={() => {
        setFailedUrl(logoUrl);
      }}
    />
  );
};

export default BrandLogo;
