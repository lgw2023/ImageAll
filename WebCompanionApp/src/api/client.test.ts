import { afterEach, describe, expect, it, vi } from 'vitest';
import { z } from 'zod';

import { setAccountAuthorization } from './credentials';
import {
  requestBlob,
  requestJSON,
  startWorkspaceRequests,
  suspendWorkspaceRequests,
} from './client';

afterEach(() => {
  startWorkspaceRequests();
  setAccountAuthorization(null);
  vi.unstubAllGlobals();
});

describe('API session recovery', () => {
  it('coalesces concurrent 401 responses into one refresh before retrying each request', async () => {
    let releaseRefresh: () => void = () => {
      throw new Error('Refresh gate was not initialized');
    };
    const refreshGate = new Promise<void>((resolve) => {
      releaseRefresh = resolve;
    });
    const attempts = new Map<string, number>();
    let refreshCount = 0;

    vi.stubGlobal(
      'fetch',
      vi.fn(async (input: RequestInfo | URL) => {
        const url =
          typeof input === 'string' ? input : input instanceof URL ? input.href : input.url;
        if (url === '/web/session/refresh') {
          refreshCount += 1;
          await refreshGate;
          return new Response(null, { status: 204 });
        }

        const attempt = (attempts.get(url) ?? 0) + 1;
        attempts.set(url, attempt);
        if (attempt === 1) return new Response(null, { status: 401 });
        return Response.json({ recovered: true });
      }),
    );

    const schema = z.object({ recovered: z.literal(true) });
    const first = requestJSON('/v1/first', schema);
    const second = requestJSON('/v1/second', schema);

    await vi.waitFor(() => expect(refreshCount).toBe(1));
    releaseRefresh();

    await expect(Promise.all([first, second])).resolves.toEqual([
      { recovered: true },
      { recovered: true },
    ]);
    expect(refreshCount).toBe(1);
    expect(attempts).toEqual(
      new Map([
        ['/v1/first', 2],
        ['/v1/second', 2],
      ]),
    );
  });
});

it('aborts old refresh without replaying its request under a new account', async () => {
  let finishRefresh!: (response: Response) => void;
  let refreshSignal: AbortSignal | null | undefined;
  const oldRefresh = new Promise<Response>((resolve) => {
    finishRefresh = resolve;
  });
  const fetchMock = vi.fn((path: string, options?: RequestInit) => {
    if (path === '/web/session/refresh') {
      refreshSignal = options?.signal;
      return oldRefresh;
    }
    return Promise.resolve(new Response(null, { status: 401 }));
  });
  vi.stubGlobal('fetch', fetchMock);
  const outcome = expect(requestJSON('/v1/private', z.unknown())).rejects.toMatchObject({
    name: 'AbortError',
  });
  await vi.waitFor(() => expect(refreshSignal).toBeTruthy());
  suspendWorkspaceRequests();
  expect(refreshSignal?.aborted).toBe(true);
  await expect(requestJSON('/v1/locked', z.unknown())).rejects.toMatchObject({
    name: 'AbortError',
  });
  startWorkspaceRequests();
  setAccountAuthorization('Basic next-session');
  finishRefresh(new Response(null, { status: 204 }));
  await outcome;
  expect(fetchMock.mock.calls.map(([path]) => path)).toEqual([
    '/v1/private',
    '/web/session/refresh',
  ]);
});

it('discards a private media body that finishes after the workspace was locked', async () => {
  let finishBody!: (value: Blob) => void;
  const result = new Promise<Blob>((resolve) => {
    finishBody = resolve;
  });
  const response = new Response('preview');
  const blob = vi.spyOn(response, 'blob').mockReturnValue(result);
  vi.stubGlobal('fetch', vi.fn().mockResolvedValue(response));

  const outcome = expect(requestBlob('/v1/assets/asset/preview')).rejects.toMatchObject({
    name: 'AbortError',
  });
  await vi.waitFor(() => expect(blob).toHaveBeenCalledOnce());
  suspendWorkspaceRequests();
  startWorkspaceRequests();
  finishBody(new Blob(['old session']));
  await outcome;
});

it('does not present residual paired cookies alongside account authorization', async () => {
  const fetchMock = vi.fn().mockResolvedValue(Response.json({ reader: 'account' }));
  vi.stubGlobal('fetch', fetchMock);
  setAccountAuthorization('Basic synthetic-account');

  await requestJSON('/v1/private', z.unknown());

  expect(fetchMock).toHaveBeenCalledWith(
    '/v1/private',
    expect.objectContaining({
      credentials: 'omit',
      headers: expect.any(Headers) as Headers,
    }),
  );
});
