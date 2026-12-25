/**
 * The API identifies a machine as `<name>--<classroom hash>` (see
 * `buildMachineKey` in the API). The 12-hex suffix only keeps equal names from
 * different classrooms apart, so it is dropped wherever a name is shown.
 */
export function formatMachineName(hostname: string): string {
  return hostname.replace(/(.)--[0-9a-f]{12}$/, '$1');
}
