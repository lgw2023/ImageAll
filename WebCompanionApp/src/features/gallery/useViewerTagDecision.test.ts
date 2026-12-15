import { act, renderHook } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';

import { APIError } from '@/api/errors';

import type { FrozenGalleryTagDecision, GalleryTagDecisionResult } from './galleryTagSubmission';
import { useViewerTagDecision } from './useViewerTagDecision';

type Submit = (request: FrozenGalleryTagDecision) => Promise<GalleryTagDecisionResult>;

const assetA = 'image-a';
const assetB = 'image-b';
const tag = 'tag-1';
const uncertain = { applied: false, message: '无法连接 Mac', retryable: true } as const;
const applied = { applied: true, freshlyConfirmed: true } as const;

function setup(submit: Submit, initialAsset = assetA) {
  return renderHook(({ assetID }) => useViewerTagDecision({ assetID, disabled: false, submit }), {
    initialProps: { assetID: initialAsset },
  });
}

describe('viewer tag decisions', () => {
  it('retries the frozen request and runs its success action only after confirmation', async () => {
    const submit = vi.fn<Submit>().mockResolvedValueOnce(uncertain).mockResolvedValueOnce(applied);
    const onApplied = vi.fn();
    const { result } = setup(submit);
    await act(() => result.current.apply(tag, 'reject', onApplied));
    expect(result.current.feedback?.message).toContain('Mac 未确认');
    expect(onApplied).not.toHaveBeenCalled();
    expect(submit).toHaveBeenCalledTimes(1);

    await act(() => result.current.retry());
    const original = submit.mock.calls[0]?.[0];
    expect(original).toMatchObject({ tagID: tag, assetIDs: [assetA], action: 'reject' });
    expect(submit.mock.calls[1]?.[0]).toBe(original);
    expect(result.current.feedback).toBeNull();
    expect(onApplied).toHaveBeenCalledTimes(1);
  });

  it('ends a replay without running local focus or suggestion confirmation', async () => {
    const historical = { applied: true, freshlyConfirmed: false } as const;
    const submit = vi
      .fn<Submit>()
      .mockResolvedValueOnce(uncertain)
      .mockResolvedValueOnce(historical);
    const onApplied = vi.fn();
    const { result } = setup(submit);
    await act(() => result.current.apply(tag, 'accept', onApplied));
    await act(() => result.current.retry());
    expect(submit.mock.calls[1]?.[0]).toBe(submit.mock.calls[0]?.[0]);
    expect(result.current.feedback).toBeNull();
    expect(onApplied).not.toHaveBeenCalled();
    await act(() => result.current.retry());
    expect(submit).toHaveBeenCalledTimes(2);
  });

  it('keeps a later unconfirmed decision when an older request is replayed', async () => {
    const historical = { applied: true, freshlyConfirmed: false } as const;
    const submit = vi
      .fn<Submit>()
      .mockResolvedValueOnce(uncertain)
      .mockResolvedValueOnce(uncertain)
      .mockResolvedValueOnce(historical)
      .mockResolvedValueOnce(applied);
    const { result } = setup(submit);
    await act(() => result.current.apply(tag, 'accept'));
    await act(() => result.current.apply(tag, 'reject'));
    await act(() => result.current.apply(tag, 'accept'));
    await act(() => result.current.apply(tag, 'reject'));
    expect(submit.mock.calls[2]?.[0]).toBe(submit.mock.calls[0]?.[0]);
    expect(submit.mock.calls[3]?.[0]).toBe(submit.mock.calls[1]?.[0]);
  });

  it('does not offer a retry for a definitive refusal and a later click starts a new request', async () => {
    const submit = vi
      .fn<Submit>()
      .mockRejectedValueOnce(new APIError(409, 'Mac 明确拒绝本次清除', 'conflict', true))
      .mockResolvedValueOnce(applied);
    const { result } = setup(submit);
    await act(() => result.current.apply(tag, 'clear'));
    expect(result.current.feedback?.message).toBe('Mac 明确拒绝本次清除');
    expect(result.current.feedback?.retry).toBeNull();
    await act(() => result.current.retry());
    expect(submit).toHaveBeenCalledTimes(1);
    await act(() => result.current.apply(tag, 'clear'));
    expect(submit.mock.calls[1]?.[0].operationID).not.toBe(submit.mock.calls[0]?.[0].operationID);
  });

  it('drops a late old result and never brings its retry back when returning to the same photo', async () => {
    let complete!: (value: GalleryTagDecisionResult) => void;
    const waiting = new Promise<GalleryTagDecisionResult>((resolve) => {
      complete = resolve;
    });
    const submit = vi.fn<Submit>().mockReturnValueOnce(waiting).mockResolvedValue(applied);
    const onApplied = vi.fn();
    const { result, rerender } = setup(submit);
    let pending: Promise<void> | undefined;
    act(() => {
      pending = result.current.apply(tag, 'accept', onApplied);
    });
    rerender({ assetID: assetB });
    await act(() => result.current.retry());
    await act(() => result.current.apply(tag, 'accept'));
    expect(submit.mock.calls[1]?.[0].assetIDs).toEqual([assetB]);
    rerender({ assetID: assetA });
    await act(async () => {
      complete(uncertain);
      await pending;
    });
    expect(result.current.feedback).toBeNull();
    expect(onApplied).not.toHaveBeenCalled();
    await act(() => result.current.retry());
    expect(submit).toHaveBeenCalledTimes(2);
    await act(() => result.current.apply(tag, 'accept'));
    expect(submit.mock.calls[2]?.[0].assetIDs).toEqual([assetA]);
    expect(new Set(submit.mock.calls.map(([request]) => request.operationID)).size).toBe(3);
  });

  it('does not replay an older action for the tag after a newer action was confirmed', async () => {
    const submit = vi.fn<Submit>().mockResolvedValueOnce(uncertain).mockResolvedValue(applied);
    const { result } = setup(submit);
    await act(() => result.current.apply(tag, 'accept'));
    await act(() => result.current.apply(tag, 'reject'));
    await act(() => result.current.apply(tag, 'accept'));
    const requests = submit.mock.calls.map(([request]) => request);
    expect(requests.map((request) => request.action)).toEqual(['accept', 'reject', 'accept']);
    expect(new Set(requests.map((request) => request.operationID)).size).toBe(3);
  });
});
