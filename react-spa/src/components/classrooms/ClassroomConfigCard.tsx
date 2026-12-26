import React, { useEffect, useRef, useState } from 'react';
import { AlertCircle, Trash2 } from 'lucide-react';
import type { Classroom, CurrentGroupSource } from '../../types';
import {
  CLASSROOM_UNRESTRICTED_SELECT_VALUE,
  GroupLabel,
  resolveGroupDisplayNameFromLookup,
  resolveGroupLike,
  type GroupLike,
} from '../groups/GroupLabel';
import { GroupSelect } from '../groups/GroupSelect';
import { Button } from '../ui/Button';
import { useT, type ProductT } from '../../i18n/product-i18n';

interface ClassroomConfigCardProps {
  admin: boolean;
  /** Host capabilities differ from role: wrappers may allow teachers to delete. */
  canDelete?: boolean;
  allowedGroups: readonly GroupLike[];
  classroomConfigError: string;
  activeGroupSelectValue: string;
  defaultGroupSelectValue: string;
  classroom: Classroom;
  classroomSource: CurrentGroupSource;
  groupById: ReadonlyMap<string, GroupLike>;
  vmInternetSummary?: React.ReactNode;
  exclusiveAccessCard?: React.ReactNode;
  onOpenDeleteDialog: () => void;
  onRequestActiveGroupChange: (next: string) => void;
  onDefaultGroupChange: (next: string) => void | Promise<void>;
  /** Resolving to `false` means the domains were not saved. */
  onCaptivePortalDomainsChange: (domains: string[]) => unknown;
}

function parseDomainList(value: string): string[] {
  return value
    .split(',')
    .map((domain) => domain.trim())
    .filter(Boolean);
}

function getSourcePhrase(source: CurrentGroupSource, t: ProductT): string {
  if (source === 'default') return t('classrooms.detail.source.default');
  if (source === 'schedule') return t('classrooms.detail.source.schedule');
  if (source === 'manual') return t('classrooms.detail.source.manual');
  return '';
}

// Machine connectivity is shown as a plain count: a powered-off computer is the
// normal state of a classroom, not a fault, so no warning colours are used.
function renderClassroomStatus(classroom: Classroom, t: ProductT) {
  if (classroom.computerCount === 0) {
    return (
      <span className="text-slate-500 font-medium text-sm">
        {t('classrooms.detail.status.noComputers')}
      </span>
    );
  }

  const anyOnline = classroom.onlineMachineCount > 0;
  return (
    <span
      className={`${anyOnline ? 'text-green-700' : 'text-slate-600'} font-medium flex items-center gap-2 text-sm`}
    >
      <div className={`w-2 h-2 rounded-full ${anyOnline ? 'bg-green-500' : 'bg-slate-400'}`}></div>{' '}
      {t('classrooms.detail.status.connectedCount', {
        onlineCount: classroom.onlineMachineCount,
        totalCount: classroom.computerCount,
      })}
    </span>
  );
}

export default function ClassroomConfigCard({
  admin,
  canDelete = admin,
  allowedGroups,
  classroomConfigError,
  activeGroupSelectValue,
  defaultGroupSelectValue,
  classroom,
  classroomSource,
  groupById,
  vmInternetSummary,
  exclusiveAccessCard,
  onOpenDeleteDialog,
  onRequestActiveGroupChange,
  onDefaultGroupChange,
  onCaptivePortalDomainsChange,
}: ClassroomConfigCardProps) {
  const t = useT();
  const captivePortalDomains = classroom.captivePortalDomains ?? [];
  const [captivePortalEnabled, setCaptivePortalEnabled] = useState(captivePortalDomains.length > 0);

  // Typing stays local; the remote list only replaces the draft when it changes.
  const remoteDomains = captivePortalDomains.join(', ');
  const [draftDomains, setDraftDomains] = useState(remoteDomains);
  const [domainsSaving, setDomainsSaving] = useState(false);
  const [domainsSaveFailed, setDomainsSaveFailed] = useState(false);
  const classroomIdRef = useRef(classroom.id);
  classroomIdRef.current = classroom.id;

  useEffect(() => {
    setCaptivePortalEnabled(captivePortalDomains.length > 0);
  }, [classroom.id, captivePortalDomains.length]);

  useEffect(() => {
    setDraftDomains(remoteDomains);
    setDomainsSaveFailed(false);
  }, [classroom.id, remoteDomains]);

  useEffect(() => {
    setDomainsSaving(false);
  }, [classroom.id]);

  const canSaveDomains =
    captivePortalEnabled &&
    !domainsSaving &&
    parseDomainList(draftDomains).join(', ') !== remoteDomains;

  const saveDomains = async () => {
    if (!canSaveDomains) return;
    const savingClassroomId = classroom.id;
    const domains = parseDomainList(draftDomains);
    setDomainsSaving(true);
    setDomainsSaveFailed(false);
    let saved: boolean;
    try {
      saved = (await onCaptivePortalDomainsChange(domains)) !== false;
    } catch {
      saved = false;
    }
    if (classroomIdRef.current !== savingClassroomId) return;
    setDomainsSaving(false);
    if (saved) {
      setDraftDomains(domains.join(', '));
    } else {
      setDomainsSaveFailed(true);
    }
  };

  const defaultGroupSummaryLabel = defaultGroupSelectValue
    ? resolveGroupDisplayNameFromLookup({
        groupId: defaultGroupSelectValue,
        groupById,
        displayName: classroom.defaultGroupDisplayName,
        source: 'default',
        t,
      })
    : t('classrooms.detail.noDefaultGroup');

  return (
    <div className="bg-white border border-slate-200 rounded-lg p-4 md:p-6 shadow-sm">
      <div className="flex justify-between items-start">
        <div className="min-w-0 break-words">
          <h2 className="text-2xl font-bold text-slate-900 mb-1">{classroom.name}</h2>
          <p className="text-slate-500 text-sm">{t('classrooms.detail.settingsStatus')}</p>
        </div>
        <div className="flex gap-2">
          {canDelete && (
            <button
              onClick={onOpenDeleteDialog}
              className="p-2 text-slate-400 hover:text-red-600 hover:bg-red-50 rounded-lg transition-colors border border-transparent hover:border-red-100"
              title={t('classrooms.dialog.deleteClassroom.title')}
              aria-label={t('classrooms.dialog.deleteClassroom.title')}
            >
              <Trash2 size={18} />
            </button>
          )}
        </div>
      </div>

      <div className={`mt-6 grid grid-cols-1 gap-4 ${admin ? 'md:grid-cols-3' : 'md:grid-cols-2'}`}>
        <div className="bg-slate-50 rounded-lg p-4 border border-slate-200">
          <label
            htmlFor="classroom-active-group"
            className="text-xs font-semibold text-slate-500 uppercase tracking-wider mb-2 block"
          >
            {t('classrooms.detail.activeGroup')}
          </label>
          <GroupSelect
            id="classroom-active-group"
            value={activeGroupSelectValue}
            onChange={onRequestActiveGroupChange}
            groups={allowedGroups}
            includeNoneOption
            noneLabel={t('classrooms.detail.noActiveGroup')}
            extraOptions={[
              {
                value: CLASSROOM_UNRESTRICTED_SELECT_VALUE,
                label: t('classrooms.detail.freeBrowsing'),
              },
            ]}
            inactiveBehavior="hide"
            unknownValueLabel={
              !admin && activeGroupSelectValue && !groupById.get(activeGroupSelectValue)
                ? resolveGroupDisplayNameFromLookup({
                    groupId: activeGroupSelectValue,
                    groupById,
                    displayName: classroom.currentGroupDisplayName,
                    source: 'manual',
                    t,
                  })
                : undefined
            }
            className="w-full bg-white border border-slate-300 rounded-lg px-3 py-2 text-slate-900 focus:border-blue-500 outline-none shadow-sm"
          />
          {!activeGroupSelectValue && classroom.currentGroupId && (
            <p className="mt-2 text-xs text-slate-500 italic">
              {t('classrooms.detail.currentlyUsing')}{' '}
              <GroupLabel
                variant="text"
                className="font-semibold text-slate-700"
                groupId={classroom.currentGroupId}
                group={resolveGroupLike({
                  groupId: classroom.currentGroupId,
                  groupById,
                  displayName: classroom.currentGroupDisplayName,
                })}
                source={classroomSource}
                revealUnknownId={admin}
                showSourceTag={false}
              />
              {(() => {
                const phrase = getSourcePhrase(classroomSource, t);
                return phrase ? ` ${phrase}` : '';
              })()}
            </p>
          )}
          {!admin && classroomConfigError && (
            <p className="mt-2 text-xs text-red-600 flex items-start gap-1">
              <AlertCircle size={12} className="mt-0.5 flex-shrink-0" />
              <span>{classroomConfigError}</span>
            </p>
          )}
        </div>

        {admin ? (
          <div className="bg-slate-50 rounded-lg p-4 border border-slate-200">
            <label
              htmlFor="classroom-default-group"
              className="text-xs font-semibold text-slate-500 uppercase tracking-wider mb-2 block"
            >
              {t('classrooms.detail.defaultGroup')}
            </label>
            <GroupSelect
              id="classroom-default-group"
              value={defaultGroupSelectValue}
              onChange={(next) => void onDefaultGroupChange(next)}
              groups={allowedGroups}
              includeNoneOption
              noneLabel={t('classrooms.detail.noDefaultGroup')}
              inactiveBehavior="disable"
              className="w-full bg-white border border-slate-300 rounded-lg px-3 py-2 text-slate-900 focus:border-blue-500 outline-none shadow-sm"
            />
            <p className="mt-2 text-xs text-slate-500 italic">
              {t('classrooms.detail.defaultGroupHelp')}
            </p>
            {classroomConfigError && (
              <p className="mt-2 text-xs text-red-600 flex items-start gap-1">
                <AlertCircle size={12} className="mt-0.5 flex-shrink-0" />
                <span>{classroomConfigError}</span>
              </p>
            )}
          </div>
        ) : null}

        <div className="bg-slate-50 rounded-lg p-4 border border-slate-200 flex items-center justify-between">
          <div>
            <label className="text-xs font-semibold text-slate-500 uppercase tracking-wider mb-1 block">
              {t('classrooms.detail.status')}
            </label>
            {renderClassroomStatus(classroom, t)}
            {!admin ? (
              <p className="mt-2 text-xs text-slate-500">
                {t('classrooms.detail.defaultGroupInline', { groupName: defaultGroupSummaryLabel })}
              </p>
            ) : null}
          </div>
        </div>
      </div>

      {admin ? (
        <div className="mt-4 bg-slate-50 rounded-lg p-4 border border-slate-200">
          <label className="flex touch:min-h-11 items-center gap-3 text-sm font-medium text-slate-700">
            <input
              type="checkbox"
              checked={captivePortalEnabled}
              onChange={(event) => {
                const enabled = event.currentTarget.checked;
                setCaptivePortalEnabled(enabled);
                if (!enabled) {
                  setDraftDomains('');
                  setDomainsSaveFailed(false);
                  void onCaptivePortalDomainsChange([]);
                }
              }}
              className="h-4 w-4 rounded border-slate-300 text-blue-600 focus:ring-blue-500"
            />
            {t('classrooms.detail.captivePortal.enabled')}
          </label>
          <div className="mt-3 flex gap-2">
            <input
              aria-label={t('classrooms.detail.captivePortal.domains')}
              disabled={!captivePortalEnabled || domainsSaving}
              value={draftDomains}
              onChange={(event) => {
                setDraftDomains(event.currentTarget.value);
                setDomainsSaveFailed(false);
              }}
              onKeyDown={(event) => {
                if (event.key === 'Enter') {
                  event.preventDefault();
                  void saveDomains();
                }
              }}
              className="min-w-0 flex-1 bg-white border border-slate-300 rounded-lg px-3 py-2 text-slate-900 focus:border-blue-500 outline-none shadow-sm disabled:bg-slate-50 disabled:text-slate-500"
            />
            <Button
              type="button"
              disabled={!canSaveDomains}
              isLoading={domainsSaving}
              onClick={() => void saveDomains()}
            >
              {t('common.save')}
            </Button>
          </div>
          {domainsSaveFailed && (
            <p role="alert" className="mt-2 text-xs text-red-600 flex items-start gap-1">
              <AlertCircle size={12} className="mt-0.5 flex-shrink-0" />
              <span>{t('classrooms.detail.captivePortal.saveError')}</span>
            </p>
          )}
        </div>
      ) : null}

      {vmInternetSummary ? <div className="mt-4">{vmInternetSummary}</div> : null}
      {exclusiveAccessCard ? <div className="mt-4">{exclusiveAccessCard}</div> : null}
    </div>
  );
}
