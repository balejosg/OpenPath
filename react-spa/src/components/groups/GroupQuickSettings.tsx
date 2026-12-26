import { useEffect, useRef } from 'react';
import { useGroupSettings } from '../../hooks/useGroupSettings';
import { useT } from '../../i18n/product-i18n';
import { GroupSettingsDrawer } from './GroupSettingsDrawer';

interface GroupQuickSettingsProps {
  groupId: string;
  groupName: string;
  onClose: () => void;
}

/** Settings drawer opened from a group card. Mount it keyed by group id. */
export function GroupQuickSettings({ groupId, groupName, onClose }: GroupQuickSettingsProps) {
  const t = useT();
  const settings = useGroupSettings({ groupId, active: true });
  const wasOpen = useRef(false);
  const { metadata, isOpen, open } = settings;

  // React may run this effect again before `open()` shows in `isOpen`, so only a
  // drawer that has been open counts as closed.
  useEffect(() => {
    if (isOpen) {
      wasOpen.current = true;
      return;
    }
    // Closing, saving and deleting all end with the drawer shut.
    if (wasOpen.current) onClose();
    else if (metadata) open();
  }, [metadata, isOpen, open, onClose]);

  return (
    <GroupSettingsDrawer
      isOpen={isOpen}
      title={t('groups.settingsDrawer.title', { name: groupName })}
      saving={settings.saving}
      slug={metadata?.slug}
      description={settings.description}
      status={settings.status}
      visibility={settings.visibility}
      error={settings.error}
      onClose={settings.close}
      onDescriptionChange={settings.setDescription}
      onStatusChange={settings.setStatus}
      onVisibilityChange={settings.setVisibility}
      onSave={() => void settings.save()}
      deletion={settings.deletion}
      deleting={settings.deleting}
      deleteError={settings.deleteError}
      onDelete={() => void settings.deleteGroup()}
    />
  );
}
