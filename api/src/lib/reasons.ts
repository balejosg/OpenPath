/**
 * Why a request was answered the way it was: the closed list of values that
 * `openpath.result.reason` takes on the request line.
 */
import { readReason } from '@openpath/shared/request-log';

export const REASONS = {
  rate_limited: 'A rate limit ran out; openpath.rate_limit.bucket says which.',

  // Access requests
  request_not_found: 'The access request does not exist.',
  request_not_pending: 'The access request has already been reviewed.',
  request_still_pending: 'The access request has not been reviewed yet.',
  request_already_pending: 'There is already a pending request for this domain.',
  group_permission_denied: 'The teacher may not act on this group.',
  group_not_found: 'The group does not exist.',
  temporary_with_unblock: 'A temporary approval cannot remove blocking rules.',
  class_duration_unavailable: 'No class is running that the approval could end with.',
  blocked_by_rule: 'A blocking rule of the group covers the domain.',
  access_no_longer_allowed: 'The group no longer allows the domain.',
  local_access_only_removable: 'Local access can only be removed, not blocked.',
  undo_data_mismatch: 'The undo data does not belong to this request.',

  // Classrooms and exemptions
  classroom_not_found: 'The classroom does not exist.',
  classroom_access_denied: 'The teacher has no access to the classroom.',
  classroom_exclusive: 'The classroom is reserved for another teacher.',
  not_a_teacher: 'The chosen user is not an active teacher.',
  unconfirmed_reservations: 'Reservations of the classroom were not confirmed for cancellation.',
  exemption_requires_schedule: 'An exemption needs a running scheduled class of the classroom.',
  schedule_not_active: 'The scheduled class is not running now.',
  machine_not_found: 'The machine does not exist.',
  machine_not_in_classroom: 'The machine belongs to another classroom.',
  exemption_not_found: 'The exemption does not exist.',
  exemption_admin_owned: 'Only an administrator may revoke this exemption.',
  role_not_allowed: 'The role of the user does not allow this action.',

  // Which list a machine gets, and why
  'grouped:manual': 'Group chosen by hand in the classroom.',
  'grouped:schedule': 'Group of the running class.',
  'grouped:default': 'Default group of the classroom.',
  'grouped:exemption': 'Group of an exemption of the machine.',
  'grouped:none': 'A group with no source.',
  'unrestricted:manual': 'No filtering, chosen by hand in the classroom.',
  'unrestricted:schedule': 'No filtering during the running class.',
  'unrestricted:default': 'No filtering by default.',
  'unrestricted:none': 'No filtering: the classroom has no group.',
  'unrestricted:exemption': 'No filtering, by an exemption of the machine.',
  no_policy_context: 'No policy applies to the machine.',
  unknown_machine_token: 'The list address belongs to no machine.',
  removed_machine_token: 'The list address belongs to a removed machine.',

  // Machine endpoints
  missing_machine_token: 'No machine token was sent.',
  invalid_machine_token: 'The machine token is not valid.',
  missing_enrollment_token: 'No enrollment token was sent.',
  invalid_enrollment_token: 'The enrollment token is not valid.',
  missing_registration_token: 'No registration token was sent.',
  invalid_registration_token: 'The registration token is not valid.',
  enrollment_token_mismatch: 'The enrollment token is for another classroom.',
  hostname_required: 'The registration names no host.',
  classroom_name_required: 'The registration names no classroom.',
  hostname_mismatch: 'The host name is not the one of the machine token.',
  missing_request_fields: 'The submitted request lacks a required field.',
  invalid_domain: 'The submitted domain is not valid.',
  classroom_unrestricted: 'The classroom is not filtering, so there is nothing to request.',
  machine_without_classroom: 'The machine is in no classroom.',
  invalid_app_request: 'The application request is not valid.',
  app_never_approvable: 'The application can never be approved.',
  app_request_conflict: 'The application request clashes with its current state.',
  app_request_not_found: 'The application request does not exist.',
  stale_decommission_command: 'The decommission command is no longer the current one.',
  firefox_extension_unavailable: 'The Firefox extension package is not there.',
} as const;

export type Reason = keyof typeof REASONS;

/** The reason an error was tagged with, to copy it onto a service error result. */
export function reasonOf(error: unknown): { reason?: Reason } {
  const reason = readReason(error);
  return reason !== undefined && Object.hasOwn(REASONS, reason) ? { reason: reason as Reason } : {};
}
