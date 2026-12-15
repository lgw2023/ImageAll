import type { z } from 'zod';

import { readAccountAuthorization } from './credentials';
import { APIError, errorFromResponse } from './errors';

let workspaceRequests: AbortController | null = new AbortController();
let refresh: { scope: AbortSignal; promise: Promise<boolean> } | null = null;

export function suspendWorkspaceRequests(): void {
  const previous = workspaceRequests;
  workspaceRequests = null;
  previous?.abort();
}

export function startWorkspaceRequests(): void {
  suspendWorkspaceRequests();
  workspaceRequests = new AbortController();
}

type RequestOptions = Omit<RequestInit, 'credentials' | 'cache'> & {
  canRefresh?: boolean;
  /** These requests use explicitly supplied credentials, never current workspace credentials. */
  sessionControl?: boolean;
};

async function rawFetch(
  path: string,
  options: RequestInit,
  useAccount: boolean,
): Promise<Response> {
  const headers = new Headers(options.headers);
  if (!headers.has('Accept')) headers.set('Accept', 'application/json');
  const authorization = useAccount ? readAccountAuthorization() : null;
  if (authorization && !headers.has('Authorization')) headers.set('Authorization', authorization);
  if (options.body && !headers.has('Content-Type')) headers.set('Content-Type', 'application/json');
  return fetch(path, {
    ...options,
    headers,
    // Host authenticates cookies first. A previous paired cookie must not shadow a Basic login.
    credentials: headers.get('Authorization')?.startsWith('Basic ') ? 'omit' : 'same-origin',
    cache: 'no-store',
  });
}

function refreshSession(scope: AbortSignal): Promise<boolean> {
  if (readAccountAuthorization() || scope.aborted) return Promise.resolve(false);
  if (refresh?.scope === scope) return refresh.promise;
  const promise = rawFetch(
    '/web/session/refresh',
    { method: 'POST', body: '{}', signal: scope },
    false,
  )
    .then((response) => response.ok && !scope.aborted)
    .catch(() => false)
    .finally(() => {
      if (refresh?.promise === promise) refresh = null;
    });
  refresh = { scope, promise };
  return promise;
}

function requestBoundary(options: RequestOptions) {
  const { sessionControl = false, canRefresh = true, signal: caller, ...init } = options;
  const scope = sessionControl ? undefined : workspaceRequests?.signal;
  if (!sessionControl && !scope) throw new DOMException('Session is locked', 'AbortError');
  const signal = scope && caller ? AbortSignal.any([scope, caller]) : (scope ?? caller);
  const check = () => signal?.throwIfAborted();
  const fetchOnce = async (path: string) => {
    check();
    try {
      const response = await rawFetch(path, { ...init, signal: signal ?? null }, !sessionControl);
      check();
      return response;
    } catch (error) {
      check();
      if (error instanceof DOMException && error.name === 'AbortError') throw error;
      throw new APIError(0, '无法连接 Mac', undefined, true);
    }
  };
  const response = async (path: string) => {
    let result = await fetchOnce(path);
    if (result.status === 401 && canRefresh && scope && (await refreshSession(scope))) {
      result = await fetchOnce(path);
    }
    check();
    return result;
  };
  const requireOK = async (result: Response) => {
    if (result.ok) return;
    const error = await errorFromResponse(result);
    check();
    throw error;
  };
  return { response, check, requireOK };
}

export async function requestJSON<T>(
  path: string,
  schema: z.ZodType<T>,
  options: RequestOptions = {},
): Promise<T> {
  const request = requestBoundary(options);
  const response = await request.response(path);
  await request.requireOK(response);
  const contentType = response.headers.get('content-type') ?? '';
  if (!contentType.includes('application/json')) {
    throw new APIError(response.status, '服务器返回了无法识别的数据');
  }
  const data: unknown = await response.json();
  request.check();
  const result = schema.safeParse(data);
  if (!result.success) {
    throw new APIError(response.status, '服务器数据与当前 Web 版本不兼容');
  }
  return result.data;
}

export async function requestEmpty(path: string, options: RequestOptions): Promise<void> {
  const request = requestBoundary(options);
  await request.requireOK(await request.response(path));
  request.check();
}

export async function requestBlob(
  path: string,
  signal?: AbortSignal,
  options: Omit<RequestOptions, 'signal'> = {},
): Promise<Blob> {
  const headers = new Headers(options.headers);
  headers.set('Accept', '*/*');
  const request = requestBoundary({ ...options, signal: signal ?? null, headers });
  const response = await request.response(path);
  await request.requireOK(response);
  const blob = await response.blob();
  request.check();
  return blob;
}

/** Diagnose only after a failed media element request. Never fetch a full original. */
export async function inspectVideoFailure(path: string, signal: AbortSignal): Promise<string> {
  const request = requestBoundary({ signal, headers: { Range: 'bytes=0-0' }, canRefresh: false });
  const response = await request.response(path);
  if (response.status !== 404) {
    await response.body?.cancel();
    request.check();
    if (response.status === 401 || response.status === 403)
      return '视频访问授权已失效，请重新连接 Mac 后重试。';
    if (response.status === 409) return '视频已变化，请刷新详情后重试。';
    if (response.ok)
      return 'Mac 已能读取视频，但浏览器未能播放。请重试，或在 Mac ImageAll／系统播放器中查看。';
    return '视频当前不可用，请检查 Mac 连接和来源后重试。';
  }
  const reader = response.body?.getReader();
  if (!reader) return '视频当前不可用，请检查 Mac 来源后重试。';
  const chunks: Uint8Array[] = [];
  let total = 0;
  try {
    let part = await reader.read();
    while (!part.done) {
      const value = part.value;
      total += value.byteLength;
      if (total > 8192) return 'Mac 返回了无法识别的视频状态，请重试。';
      chunks.push(value);
      part = await reader.read();
    }
    const bytes = new Uint8Array(total);
    let offset = 0;
    for (const chunk of chunks) {
      bytes.set(chunk, offset);
      offset += chunk.byteLength;
    }
    request.check();
    const payload: unknown = JSON.parse(new TextDecoder().decode(bytes));
    if (payload && typeof payload === 'object' && 'mediaFailureReason' in payload) {
      if (payload.mediaFailureReason === 'cloudVideoOriginalRequired')
        return '视频原件仍在 iCloud。请在 Mac ImageAll 打开此视频并明确获取原件，完成后重试播放；网页不会自动下载原件。';
      if (payload.mediaFailureReason === 'unsupportedVideoRepresentation')
        return 'Photos 返回了编辑合成资源。请在 Mac“照片”中播放，或导出视频文件并接入 ImageAll 后重试。';
    }
    return '视频原件在 Mac 本机不可用。请检查来源；若原件在 iCloud，请先在 Mac 明确获取后重试。';
  } catch {
    request.check();
    return '视频当前不可用，请检查 Mac 来源后重试。';
  } finally {
    await reader.cancel();
  }
}
