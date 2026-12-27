// Apart from app-control.ts, which needs zod: the SPA imports this at runtime.
function upperCodePointPreservingLength(value: string): string {
  let result = '';
  for (const codePoint of value) {
    const upper = codePoint.toUpperCase();
    result += Array.from(upper).length === 1 ? upper : codePoint;
  }
  return result;
}

export function normalizeAppIdentityKey(name: string): string {
  const compatibility = name.normalize('NFKC');
  const alphanumeric = compatibility.replace(/[^\p{L}\p{Nd}]/gu, '');
  return upperCodePointPreservingLength(alphanumeric);
}
