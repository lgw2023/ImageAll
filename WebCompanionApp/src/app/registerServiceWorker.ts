import { installMediaAuthorizationResponder } from '@/api/credentials';

export function registerServiceWorker(): () => void {
  if (!import.meta.env.PROD || !('serviceWorker' in navigator)) return () => undefined;
  const removeResponder = installMediaAuthorizationResponder();
  void navigator.serviceWorker
    .register('/web-v2/service-worker.js', { scope: '/', updateViaCache: 'none' })
    .then((registration) => registration.update())
    .catch(() => undefined);
  return removeResponder;
}
