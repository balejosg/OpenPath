export interface FirefoxReleaseVersionLock {
  version: string;
  payloadHash: string;
}

export function computeFreshPayloadHash(): string;
export function assertVersionLock(options: {
  lock: FirefoxReleaseVersionLock;
  manifestVersion: string;
  payloadHash: string;
}): void;
export function bumpPatchVersion(version: string): string;
