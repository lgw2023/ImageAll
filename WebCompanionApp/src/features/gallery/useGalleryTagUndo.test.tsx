import { useState, type ReactNode } from 'react';

import { QueryClient, QueryClientProvider, useQuery } from '@tanstack/react-query';
import { act, renderHook, waitFor } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';

import { useGalleryTagUndo } from './useGalleryTagUndo';

const oldUndoID = '10000000-0000-4000-8000-000000000001';
const newUndoID = '10000000-0000-4000-8000-000000000002';
const initialScope = { historyEntry: 'gallery' };
const nextScope = { historyEntry: 'viewer' };
const path = '/v1/tag-decisions/undo';

type UndoBody = { undoID: string; operationID: string };

function problem(status: number, message: string) {
  return Response.json({ message }, { status });
}

function receipt(body: UndoBody, restoredAssetCount = 2, replayed = false) {
  return Response.json({ operationID: body.operationID, restoredAssetCount, replayed });
}

function deferredResponse() {
  let finish!: (response: Response) => void;
  const waiting = new Promise<Response>((resolve) => {
    finish = resolve;
  });
  return { finish, waiting };
}

function setup(respond: (body: UndoBody) => Response | Promise<Response>) {
  const writes = vi.fn<(body: UndoBody) => void>();
  vi.stubGlobal(
    'fetch',
    vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
      if (input !== path || init?.method !== 'POST' || typeof init.body !== 'string') {
        throw new Error('Unexpected undo request');
      }
      const body = JSON.parse(init.body) as UndoBody;
      writes(body);
      return respond(body);
    }),
  );

  const client = new QueryClient({
    defaultOptions: {
      queries: { retry: false, staleTime: Infinity },
      // The undo hook must not replay writes automatically even if this default changes.
      mutations: { retry: 3 },
    },
  });
  const readAssets = vi.fn(() => Promise.resolve('assets'));
  const readDetail = vi.fn(() => Promise.resolve('detail'));
  const readSelection = vi.fn(() => Promise.resolve('aggregate'));
  const reads = [readAssets, readDetail, readSelection];
  const hook = renderHook(
    ({ scope }: { scope: object }) => {
      useQuery({ queryKey: ['assets', 'filtered'], queryFn: readAssets });
      useQuery({ queryKey: ['asset', 'selected'], queryFn: readDetail });
      useQuery({ queryKey: ['tag-selection', 'selected'], queryFn: readSelection });
      const [undoID, setUndoID] = useState<string | null>(oldUndoID);
      const [message, setMessage] = useState('已更新标签决定。');
      const undo = useGalleryTagUndo({ scope, undoID, setUndoID, onFeedback: setMessage });
      return { undo, undoID, setUndoID, message, setMessage };
    },
    {
      initialProps: { scope: initialScope },
      wrapper: ({ children }: { children: ReactNode }) => (
        <QueryClientProvider client={client}>{children}</QueryClientProvider>
      ),
    },
  );
  return { ...hook, writes, reads };
}

afterEach(() => vi.unstubAllGlobals());

describe('gallery tag undo feedback', () => {
  it.each([
    [404, '过期'],
    [409, '标签版本已变化'],
    [410, '过期'],
  ])('retires a terminal HTTP %i token and reloads active gallery reads', async (status, note) => {
    const { result, writes, reads } = setup(() => problem(status, note));
    act(() => result.current.undo.submit());
    await waitFor(() => expect(result.current.undoID).toBeNull());
    expect(result.current.message).toContain('未撤销');
    expect(result.current.message).toContain(note);
    await waitFor(() => {
      for (const read of reads) expect(read).toHaveBeenCalledTimes(2);
    });
    act(() => result.current.undo.submit());
    expect(writes).toHaveBeenCalledTimes(1);
  });

  it.each([0, 503])(
    'does not auto-retry an ambiguous HTTP %i outcome, but manual retry replays the original request',
    async (status) => {
      const completed = new Map<string, UndoBody>();
      const { result, writes, reads } = setup((body) => {
        if (completed.has(body.operationID)) return receipt(body, 2, true);
        // Simulate Mac consuming the undo token before the response was lost.
        completed.set(body.operationID, body);
        if (status === 0) throw new TypeError('response dropped');
        return problem(status, 'response not confirmed');
      });
      act(() => result.current.undo.submit());
      await waitFor(() => {
        expect(result.current.message).toContain('Mac 未确认撤销结果');
        expect(result.current.undo.isPending).toBe(false);
      });
      expect(result.current.undoID).toBe(oldUndoID);
      expect(writes).toHaveBeenCalledTimes(1);
      act(() => result.current.undo.submit());
      await waitFor(() => expect(result.current.undoID).toBeNull());
      expect(result.current.message).toBe('已撤销并恢复 2 项。');
      expect(writes).toHaveBeenCalledTimes(2);
      expect(writes.mock.calls[1]).toEqual(writes.mock.calls[0]);
      expect(completed.size).toBe(1);
      await waitFor(() => {
        for (const read of reads) expect(read).toHaveBeenCalledTimes(2);
      });
    },
  );

  it('retains a newer token and feedback when an older success arrives after navigation', async () => {
    const oldReply = deferredResponse();
    const { result, rerender, writes, reads } = setup(() => oldReply.waiting);
    act(() => result.current.undo.submit());
    await waitFor(() => expect(writes).toHaveBeenCalledTimes(1));
    rerender({ scope: nextScope });
    act(() => {
      result.current.setUndoID(newUndoID);
      result.current.setMessage('新视图标签反馈');
    });
    const oldRequest = writes.mock.calls[0]?.[0];
    if (!oldRequest) throw new Error('Missing original undo');
    oldReply.finish(receipt(oldRequest));
    await waitFor(() => {
      for (const read of reads) expect(read).toHaveBeenCalledTimes(2);
      expect(result.current.undo.isPending).toBe(false);
    });
    expect(result.current.undoID).toBe(newUndoID);
    expect(result.current.message).toBe('新视图标签反馈');
  });

  it('retires the expired token after a scope change without replacing the new view feedback', async () => {
    const oldReply = deferredResponse();
    const { result, rerender, writes, reads } = setup(() => oldReply.waiting);
    act(() => result.current.undo.submit());
    await waitFor(() => expect(writes).toHaveBeenCalledTimes(1));
    rerender({ scope: nextScope });
    act(() => result.current.setMessage('正在查看另一个范围'));
    oldReply.finish(problem(409, '旧范围发生冲突'));
    await waitFor(() => {
      expect(result.current.undoID).toBeNull();
      for (const read of reads) expect(read).toHaveBeenCalledTimes(2);
    });
    expect(result.current.message).toBe('正在查看另一个范围');
  });

  it('does not claim success for a valid receipt with zero restored labels', async () => {
    const { result } = setup((body) => receipt(body, 0));
    act(() => result.current.undo.submit());
    await waitFor(() => expect(result.current.undoID).toBeNull());
    expect(result.current.message).toBe('Mac 未确认恢复任何标签决定。');
  });
});
