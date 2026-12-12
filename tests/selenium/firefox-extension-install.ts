interface WebExtensionInstaller {
  installWebExtension(extensionPath: string, options: { permanent: boolean }): Promise<unknown>;
}

function canInstallWebExtensions(driver: object): driver is WebExtensionInstaller {
  return typeof (driver as Partial<WebExtensionInstaller>).installWebExtension === 'function';
}

/**
 * Loads the extension into a running Firefox session.
 *
 * selenium-webdriver 4.50 removed Options#addExtensions, and the published types
 * do not declare installWebExtension yet, so the method is checked at run time.
 *
 * A permanent install needs a signed XPI or a Firefox that accepts
 * `xpinstall.signatures.required=false` (ESR, Debian, Developer Edition).
 */
export async function installFirefoxExtension(
  driver: object,
  extensionPath: string,
  options: { permanent: boolean }
): Promise<void> {
  if (!canInstallWebExtensions(driver)) {
    throw new Error(
      'selenium-webdriver does not provide installWebExtension (needs 4.51 or later)'
    );
  }
  await driver.installWebExtension(extensionPath, { permanent: options.permanent });
}
