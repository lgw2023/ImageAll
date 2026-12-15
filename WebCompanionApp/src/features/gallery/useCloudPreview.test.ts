import { act, renderHook } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';

import type { CloudPreviewSnapshot } from '@/api/contracts/asset';

import { useCloudPreview } from './useCloudPreview';

const firstAsset = '10000000-0000-4000-8000-000000000001';
const nextAsset = '10000000-0000-4000-8000-000000000002';

function deferResponse() {
  let finish!: (value: Response) => void;
  const response = new Promise<Response>((resolve) => {
    finish = resolve;
  });
  return { finish, response };
}

function notFound() {
  return Response.json({ code: 'notFound' }, { status: 404 });
}

function snapshot(
  assetID: string,
  operationID: string,
  phase: CloudPreviewSnapshot['phase'],
): Response {
  return Response.json({
    assetID,
    operationID,
    phase,
    progress: phase === 'completed' ? 1 : 0.25,
    message: null,
    updatedAtMs: 1000,
  } satisfies CloudPreviewSnapshot);
}

function intercept(handler: (path: string, init?: RequestInit) => Response | Promise<Response>) {
  const request = vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
    const path =
      typeof input === 'string' ? input : input instanceof URL ? input.pathname : input.url;
    return handler(path, init);
  });
  vi.stubGlobal('fetch', request);
  return request;
}

function captureOperation(init: RequestInit | undefined) {
  if (typeof init?.body !== 'string') throw new Error('Missing cloud preview request body');
  return (JSON.parse(init.body) as { operationID: string }).operationID;
}

afterEach(() => {
  vi.useRealTimers();
  vi.unstubAllGlobals();
});

describe('explicit cloud-preview feedback', () => {
  it('shows an indeterminate, non-cancellable legacy wait only after explicit start', async () => {
    const legacy = deferResponse();
    const completed = vi.fn();
    const request = intercept((path, init) => {
      expect(path).toBe('/v1/assets/' + firstAsset + '/cloud-preview');
      expect(init?.method).toBe('POST');
      return legacy.response;
    });
    const { result } = renderHook(() =>
      useCloudPreview({
        assetID: firstAsset,
        active: true,
        supportsLifecycle: false,
        online: true,
        onCompleted: completed,
      }),
    );

    expect(result.current.state.message).toContain('预览可见不代表原件已下载');
    expect(request).not.toHaveBeenCalled();
    let started!: Promise<void>;
    act(() => {
      started = result.current.start();
    });
    expect(result.current.isBusy).toBe(true);
    expect(result.current.progress).toBeUndefined();
    expect(result.current.canCancel).toBe(false);
    expect(result.current.state.message).toContain('不能从查看器取消');
    await act(async () => {
      await result.current.cancel();
      legacy.finish(
        new Response(new Uint8Array([1, 2, 3]), {
          headers: { 'Content-Type': 'image/jpeg' },
        }),
      );
      await started;
    });
    expect(request).toHaveBeenCalledTimes(1);
    expect(result.current.isBusy).toBe(false);
    expect(completed).toHaveBeenCalledTimes(1);
  });

  it('never overwrites a modern cancellation with a late in-flight poll', async () => {
    vi.useFakeTimers();
    const start = deferResponse();
    const oldPoll = deferResponse();
    const cancel = deferResponse();
    const completed = vi.fn();
    let id = '';
    let polledSignal: AbortSignal | null | undefined;
    const request = intercept((path, init) => {
      if (path.endsWith('/cancel')) {
        expect(captureOperation(init)).toBe(id);
        return cancel.response;
      }
      if (init?.method === 'POST') {
        id = captureOperation(init);
        return start.response;
      }
      if (id) {
        polledSignal = init?.signal;
        return oldPoll.response;
      }
      return notFound();
    });
    const { result } = renderHook(() =>
      useCloudPreview({
        assetID: firstAsset,
        active: true,
        supportsLifecycle: true,
        online: true,
        onCompleted: completed,
      }),
    );
    expect(request.mock.calls.every(([, init]) => init?.method !== 'POST')).toBe(true);
    let started!: Promise<void>;
    act(() => {
      started = result.current.start();
    });
    expect(result.current.state.status).toBe('starting');
    expect(result.current.canCancel).toBe(false);
    expect(result.current.progress).toBeUndefined();
    await act(async () => {
      start.finish(snapshot(firstAsset, id, 'downloading'));
      await started;
    });
    expect(result.current.canCancel).toBe(true);
    expect(result.current.progress).toBe(0.25);

    await act(() => vi.advanceTimersByTimeAsync(320));
    expect(polledSignal?.aborted).toBe(false);
    let canceling!: Promise<void>;
    act(() => {
      canceling = result.current.cancel();
    });
    expect(polledSignal?.aborted).toBe(true);
    await act(async () => {
      oldPoll.finish(snapshot(firstAsset, id, 'completed'));
      await oldPoll.response;
    });
    expect(result.current.state.status).toBe('cancelling');
    expect(result.current.canCancel).toBe(false);
    expect(completed).not.toHaveBeenCalled();
    await act(async () => {
      cancel.finish(snapshot(firstAsset, id, 'cancelled'));
      await canceling;
    });
    expect(result.current.state.message).toBe('已停止获取；需要时可以重新开始。');
    expect(result.current.isBusy).toBe(false);
  });

  it('does not carry an old asset poll or its progress into the next photo', async () => {
    vi.useFakeTimers();
    const oldPoll = deferResponse();
    const completed = vi.fn();
    let id = '';
    let polledSignal: AbortSignal | null | undefined;
    const request = intercept((path, init) => {
      if (path.includes(nextAsset)) {
        expect(init?.method).not.toBe('POST');
        return notFound();
      }
      if (path.endsWith('/cancel')) return snapshot(firstAsset, id, 'cancelled');
      if (init?.method === 'POST') {
        id = captureOperation(init);
        return snapshot(firstAsset, id, 'downloading');
      }
      if (id) {
        polledSignal = init?.signal;
        return oldPoll.response;
      }
      return notFound();
    });
    const { result, rerender } = renderHook(
      ({ assetID }) =>
        useCloudPreview({
          assetID,
          active: true,
          supportsLifecycle: true,
          online: true,
          onCompleted: completed,
        }),
      { initialProps: { assetID: firstAsset } },
    );
    await act(() => result.current.start());
    await act(() => vi.advanceTimersByTimeAsync(320));
    expect(result.current.canCancel).toBe(true);
    rerender({ assetID: nextAsset });
    expect(polledSignal?.aborted).toBe(true);
    await act(async () => {
      oldPoll.finish(snapshot(firstAsset, id, 'completed'));
      await oldPoll.response;
    });
    expect(result.current.isBusy).toBe(false);
    expect(result.current.progress).toBeUndefined();
    expect(result.current.canCancel).toBe(false);
    expect(result.current.state.message).toContain('预览可见不代表原件已下载');
    expect(completed).not.toHaveBeenCalled();
    expect(
      request.mock.calls.filter(([path]) => typeof path === 'string' && path.includes(nextAsset)),
    ).toHaveLength(1);
  });
});
