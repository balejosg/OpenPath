import { useCallback, useLayoutEffect, useRef, useState } from 'react';
import type { Dispatch, KeyboardEvent, RefObject, SetStateAction } from 'react';

import type { Rule } from '../lib/rules';

/** What opened the editor of a row: the text of a field, or its edit button. */
export type EditOrigin = 'value' | 'comment' | 'button';

interface UseRuleEditorOptions {
  /** While the list is loading its rows are not there. */
  loading: boolean;
  onSave?: (id: string, data: { value?: string; comment?: string | null }) => Promise<boolean>;
  resolveRule: (id: string) => Rule | undefined;
}

interface UseRuleEditorResult {
  /**
   * Put it around the rows. Each row carries `data-rule-id`, and what can open its
   * editor carries `data-edit-origin`.
   */
  containerRef: RefObject<HTMLDivElement | null>;
  editingId: string | null;
  editOrigin: EditOrigin;
  editValue: string;
  editComment: string;
  isSaving: boolean;
  startEdit: (rule: Rule, origin?: EditOrigin) => void;
  cancelEdit: () => void;
  saveEdit: () => Promise<void>;
  setEditValue: Dispatch<SetStateAction<string>>;
  setEditComment: Dispatch<SetStateAction<string>>;
  handleEditKeyDown: (event: KeyboardEvent) => void;
}

export function useRuleEditor({
  loading,
  onSave,
  resolveRule,
}: UseRuleEditorOptions): UseRuleEditorResult {
  const [editing, setEditing] = useState<{ id: string; origin: EditOrigin } | null>(null);
  const editingId = editing?.id ?? null;
  const editOrigin = editing?.origin ?? 'button';
  const containerRef = useRef<HTMLDivElement>(null);
  const returnFocusTo = useRef<{ id: string; origin: EditOrigin } | null>(null);
  const [editValue, setEditValue] = useState('');
  const [editComment, setEditComment] = useState('');
  const [isSaving, setIsSaving] = useState(false);
  // The editor that is open now, for a save that ends after its row was left.
  const openEditorRef = useRef(editing);
  useLayoutEffect(() => {
    openEditorRef.current = editing;
  }, [editing]);

  const startEdit = useCallback((rule: Rule, origin: EditOrigin = 'button') => {
    setEditing({ id: rule.id, origin });
    setEditValue(rule.value);
    setEditComment(rule.comment ?? '');
  }, []);

  const cancelEdit = useCallback(() => {
    returnFocusTo.current = editing;
    setEditing(null);
    setEditValue('');
    setEditComment('');
  }, [editing]);

  // Closing the editor removes the focused field: focus goes back to what opened it,
  // unless it has moved elsewhere in the meantime or the row has left the list.
  useLayoutEffect(() => {
    const target = returnFocusTo.current;
    if (!target || editing || loading) return;
    returnFocusTo.current = null;
    const rows = containerRef.current?.querySelectorAll<HTMLElement>('[data-rule-id]') ?? [];
    const row = Array.from(rows).find((candidate) => candidate.dataset.ruleId === target.id);
    // The save button leaves focus on the button that React puts in its place.
    const focused = document.activeElement;
    if (!row || (focused !== document.body && !row.contains(focused))) return;
    row.querySelector<HTMLElement>(`[data-edit-origin="${target.origin}"]`)?.focus();
  });

  const saveEdit = useCallback(async () => {
    if (!editingId || !onSave || isSaving) return;

    const rule = resolveRule(editingId);
    if (!rule) return;

    const nextValue = editValue.trim();
    const valueChanged = nextValue !== rule.value;
    const commentChanged = editComment !== (rule.comment ?? '');

    if (!valueChanged && !commentChanged) {
      cancelEdit();
      return;
    }

    if (!nextValue) {
      return;
    }

    setIsSaving(true);
    const success = await onSave(editingId, {
      value: valueChanged ? nextValue : undefined,
      comment: commentChanged ? editComment.trim() || null : undefined,
    });

    if (success && openEditorRef.current === editing) {
      cancelEdit();
    }

    setIsSaving(false);
  }, [cancelEdit, editComment, editValue, editing, editingId, isSaving, onSave, resolveRule]);

  const handleEditKeyDown = useCallback(
    (event: KeyboardEvent) => {
      if (event.key === 'Enter' && !event.shiftKey) {
        event.preventDefault();
        void saveEdit();
      } else if (event.key === 'Escape') {
        event.preventDefault();
        cancelEdit();
      }
    },
    [cancelEdit, saveEdit]
  );

  return {
    containerRef,
    editingId,
    editOrigin,
    editValue,
    editComment,
    isSaving,
    startEdit,
    cancelEdit,
    saveEdit,
    setEditValue,
    setEditComment,
    handleEditKeyDown,
  };
}
