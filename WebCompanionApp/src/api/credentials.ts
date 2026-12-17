let accountAuthorization: string | null = null;
let mediaAuthorized = false;

export function readAccountAuthorization(): string | null {
  return accountAuthorization;
}

export function setAccountAuthorization(value: string | null): void {
  accountAuthorization = value;
}

export function setMediaAuthorized(value: boolean): void {
  mediaAuthorized = value;
  if (!value && 'serviceWorker' in navigator) {
    // Clear the shared credential in a previous worker while its replacement installs.
    navigator.serviceWorker.controller?.postMessage({
      type: 'imageall-media-authorization',
      authorization: null,
    });
  }
}

export function makeBasicAuthorization(username: string, password: string): string {
  const bytes = new TextEncoder().encode(`${username}:${password}`);
  let binary = '';
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return `Basic ${btoa(binary)}`;
}

export function installMediaAuthorizationResponder(): () => void {
  if (!('serviceWorker' in navigator)) return () => undefined;
  const handler = (event: MessageEvent<unknown>) => {
    const data = event.data as { type?: unknown } | null;
    if (data?.type !== 'imageall-media-authorization-request') return;
    event.ports[0]?.postMessage({
      authorized: mediaAuthorized,
      authorization: mediaAuthorized ? accountAuthorization : null,
    });
  };
  navigator.serviceWorker.addEventListener('message', handler);
  return () => navigator.serviceWorker.removeEventListener('message', handler);
}
