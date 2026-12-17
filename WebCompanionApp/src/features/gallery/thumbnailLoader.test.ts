import { afterEach, describe, expect, it, vi } from 'vitest';

import { ThumbnailLoader } from './thumbnailLoader';

afterEach(() => {
  vi.useRealTimers();
});

describe('ThumbnailLoader', () => {
  it('caps concurrency, deduplicates URLs, and revokes retained object URLs', async () => {
    vi.useFakeTimers();
    let inFlight = 0;
    let maximumInFlight = 0;
    const calls: string[] = [];
    const completions: (() => void)[] = [];
    const revoked: string[] = [];
    const loader = new ThumbnailLoader({
      maximumConcurrent: 2,
      retentionMilliseconds: 50,
      fetchBlob: (url) => {
        calls.push(url);
        inFlight += 1;
        maximumInFlight = Math.max(maximumInFlight, inFlight);
        return new Promise<Blob>((resolve) => {
          completions.push(() => {
            inFlight -= 1;
            resolve(new Blob([url]));
          });
        });
      },
      createObjectURL: (blob) => `blob:${String(blob.size)}:${String(calls.length)}`,
      revokeObjectURL: (url) => revoked.push(url),
    });

    const first = loader.acquire('/thumbnail/1');
    const firstDuplicate = loader.acquire('/thumbnail/1');
    const second = loader.acquire('/thumbnail/2');
    const third = loader.acquire('/thumbnail/3');
    expect(calls).toEqual(['/thumbnail/1', '/thumbnail/2']);
    expect(maximumInFlight).toBe(2);

    completions[0]?.();
    await vi.waitFor(() => expect(calls).toContain('/thumbnail/3'));
    completions[1]?.();
    completions[2]?.();
    const URLs = await Promise.all([
      first.promise,
      firstDuplicate.promise,
      second.promise,
      third.promise,
    ]);
    expect(calls.filter((url) => url === '/thumbnail/1')).toHaveLength(1);
    expect(URLs[0]).toBe(URLs[1]);

    first.release();
    firstDuplicate.release();
    second.release();
    third.release();
    await vi.advanceTimersByTimeAsync(50);
    expect(revoked).toHaveLength(3);
  });

  it('drops cancelled queued entries promptly while preserving the remaining FIFO order', async () => {
    const calls: string[] = [];
    const completions = new Map<string, (blob: Blob) => void>();
    const loader = new ThumbnailLoader({
      maximumConcurrent: 1,
      fetchBlob: (url) => {
        calls.push(url);
        return new Promise<Blob>((resolve) => {
          completions.set(url, resolve);
        });
      },
      createObjectURL: () => `blob:${String(calls.length)}`,
      revokeObjectURL: () => undefined,
    });
    const active = loader.acquire('/thumbnail/active');
    const first = loader.acquire('/thumbnail/first');
    const cancelled = Array.from({ length: 1_000 }, (_, index) =>
      loader.acquire(`/thumbnail/queued/${String(index)}`),
    );
    const outcomes = cancelled.map((lease) =>
      expect(lease.promise).rejects.toMatchObject({ name: 'AbortError' }),
    );
    const last = loader.acquire('/thumbnail/last');
    expect(loader.queuedCount).toBe(1_002);

    cancelled.forEach((lease) => lease.release());
    expect(loader.queuedCount).toBe(2);
    expect(loader.activeCount).toBe(1);
    expect(calls).toEqual(['/thumbnail/active']);
    await Promise.all(outcomes);

    completions.get('/thumbnail/active')?.(new Blob());
    await active.promise;
    await vi.waitFor(() => expect(calls).toEqual(['/thumbnail/active', '/thumbnail/first']));
    completions.get('/thumbnail/first')?.(new Blob());
    await first.promise;
    await vi.waitFor(() =>
      expect(calls).toEqual(['/thumbnail/active', '/thumbnail/first', '/thumbnail/last']),
    );
    completions.get('/thumbnail/last')?.(new Blob());
    await last.promise;
    expect(loader.queuedCount).toBe(0);

    loader.dispose();
  });

  it('revokes cached URLs and never reuses a late thumbnail after session disposal', async () => {
    const finish: ((blob: Blob) => void)[] = [];
    const createObjectURL = vi.fn().mockReturnValueOnce('blob:old').mockReturnValueOnce('blob:new');
    const revokeObjectURL = vi.fn();
    const loader = new ThumbnailLoader({
      fetchBlob: () =>
        new Promise((resolve) => {
          finish.push(resolve);
        }),
      createObjectURL,
      revokeObjectURL,
    });
    const ready = loader.acquire('/thumbnail/ready');
    finish[0]?.(new Blob());
    await expect(ready.promise).resolves.toBe('blob:old');
    const pending = loader.acquire('/thumbnail/pending');
    const pendingOutcome = expect(pending.promise).rejects.toMatchObject({ name: 'AbortError' });

    loader.dispose();
    await pendingOutcome;
    expect(revokeObjectURL).toHaveBeenCalledExactlyOnceWith('blob:old');

    const next = loader.acquire('/thumbnail/pending');
    // A late unmount of the old component must not remove the new same-URL entry.
    pending.release();
    ready.release();
    finish[1]?.(new Blob()); // Simulates a fetch implementation that ignored abort.
    finish[2]?.(new Blob());
    await expect(next.promise).resolves.toBe('blob:new');
    expect(createObjectURL).toHaveBeenCalledTimes(2);
    loader.dispose();
  });

  it('aborts an in-flight request after rapid-scroll release', async () => {
    const observedSignals: AbortSignal[] = [];
    const loader = new ThumbnailLoader({
      fetchBlob: (_url, signal) => {
        observedSignals.push(signal);
        return new Promise<Blob>((_resolve, reject) => {
          signal.addEventListener('abort', () =>
            reject(new DOMException('cancelled', 'AbortError')),
          );
        });
      },
    });
    const lease = loader.acquire('/thumbnail/rapid-scroll');
    lease.release();

    await expect(lease.promise).rejects.toMatchObject({ name: 'AbortError' });
    expect(observedSignals[0]?.aborted).toBe(true);
    expect(loader.activeCount).toBe(0);
  });
});
