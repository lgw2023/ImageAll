import { requestEmpty, requestJSON } from './client';
import { makeBasicAuthorization } from './credentials';
import {
  pairingRequestSchema,
  sessionStatusSchema,
  type PairingRequest,
  type SessionStatus,
} from './contracts/session';

const CLIENT_ID_KEY = 'imageall.web.client-id';

export function getOrCreateClientID(): string {
  const existing = localStorage.getItem(CLIENT_ID_KEY);
  if (existing && existing.length >= 8 && existing.length <= 256) return existing;
  const next = crypto.randomUUID();
  localStorage.setItem(CLIENT_ID_KEY, next);
  return next;
}

export function defaultDeviceName(): string {
  const userAgent = navigator.userAgent;
  if (/iPhone/i.test(userAgent)) return 'iPhone 网页版';
  if (/iPad/i.test(userAgent)) return 'iPad 网页版';
  if (/Macintosh/i.test(userAgent)) return 'Mac 浏览器';
  return '浏览器网页版';
}

export async function restoreSession(signal?: AbortSignal): Promise<SessionStatus> {
  return requestJSON('/web/session', sessionStatusSchema, { signal: signal ?? null });
}

export async function pairBrowser(
  input: Omit<PairingRequest, 'clientID'>,
  signal: AbortSignal,
): Promise<SessionStatus> {
  const request = pairingRequestSchema.parse({ ...input, clientID: getOrCreateClientID() });
  return requestJSON('/web/session/pair', sessionStatusSchema, {
    method: 'POST',
    body: JSON.stringify(request),
    sessionControl: true,
    signal,
  });
}

export async function loginWithAccount(
  username: string,
  password: string,
  signal: AbortSignal,
): Promise<{ status: SessionStatus; authorization: string }> {
  const authorization = makeBasicAuthorization(username, password);
  const status = await requestJSON('/web/account/login', sessionStatusSchema, {
    method: 'POST',
    body: '{}',
    headers: { Authorization: authorization },
    sessionControl: true,
    signal,
  });
  return { status, authorization };
}

export async function logoutSession(signal: AbortSignal): Promise<void> {
  // The Host clears the same-origin HttpOnly cookies. It does not need Basic auth or refresh.
  await requestEmpty('/web/session/logout', {
    method: 'POST',
    body: '{}',
    sessionControl: true,
    signal,
  });
}
