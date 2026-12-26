import { act, renderHook } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import { request } from '../../lib/__tests__/request-history.fixtures';
import { useApproveDialog } from '../useApproveDialog';

describe('useApproveDialog', () => {
  it('opens on a temporary duration and closes once the request is approved', async () => {
    const approve = vi.fn().mockResolvedValue({ success: true });
    const target = request({ classDurationAvailable: true });
    const { result } = renderHook(() => useApproveDialog(approve));

    act(() => {
      result.current.openApproveModal(target);
    });
    expect(result.current.approveDuration).toBe('class');

    await act(async () => {
      await result.current.handleApprove();
    });

    expect(approve).toHaveBeenCalledWith({
      id: target.id,
      scope: 'family',
      unblock: false,
      duration: 'class',
    });
    expect(result.current.approveModal.open).toBe(false);
  });

  it('forces a permanent duration when lifting a block and stays open on failure', async () => {
    const approve = vi.fn().mockRejectedValue(new Error('nope'));
    const { result } = renderHook(() => useApproveDialog(approve));

    act(() => {
      result.current.openApproveModal(request());
    });
    act(() => {
      result.current.setApproveUnblock(true);
    });
    await act(async () => {
      await result.current.handleApprove();
    });

    expect(approve).toHaveBeenCalledWith(
      expect.objectContaining({ unblock: true, duration: 'permanent' })
    );
    expect(result.current.approveModal.open).toBe(true);
  });
});
