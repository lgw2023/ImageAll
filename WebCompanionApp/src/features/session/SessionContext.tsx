import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
} from 'react';

import { startWorkspaceRequests, suspendWorkspaceRequests } from '@/api/client';
import type { SessionStatus } from '@/api/contracts/session';
import { setAccountAuthorization, setMediaAuthorized } from '@/api/credentials';
import { APIError } from '@/api/errors';
import { loginWithAccount, logoutSession, pairBrowser, restoreSession } from '@/api/session';
import { thumbnailLoader } from '@/features/gallery/thumbnailLoader';
import { collapsedTagGroupsStorageKey } from '@/features/tags/useCollapsedTagGroups';

type SessionPhase = 'booting' | 'authenticated' | 'signingOut' | 'unauthenticated';
type State =
  | { phase: 'authenticated'; session: SessionStatus; client: QueryClient }
  | { phase: Exclude<SessionPhase, 'authenticated'>; message: string };

type SessionContextValue = {
  phase: SessionPhase;
  session: SessionStatus | null;
  initialMessage: string;
  pair: (token: string, deviceName: string) => Promise<void>;
  login: (username: string, password: string) => Promise<void>;
  logout: () => Promise<void>;
  expire: (message: string) => void;
};

const SessionContext = createContext<SessionContextValue | null>(null);
const LOCK_KEY = 'imageall.web.session-lock';
const UNCONFIRMED =
  '此页面已锁定，但未能确认 Mac 已清除此浏览器的会话。需要时可在 Mac 上撤销设备。';

function readLock(): string | null {
  try {
    return sessionStorage.getItem(LOCK_KEY);
  } catch {
    return null;
  }
}

function writeLock(value: 'locked' | 'unconfirmed' | null) {
  // Store only the local intent to remain locked across a refresh, never credentials.
  try {
    if (value) sessionStorage.setItem(LOCK_KEY, value);
    else sessionStorage.removeItem(LOCK_KEY);
  } catch {
    // The current page still locks if browser storage is unavailable.
  }
}

function initialState(): State {
  const lock = readLock();
  if (!lock) return { phase: 'booting', message: '' };
  return { phase: 'unauthenticated', message: lock === 'unconfirmed' ? UNCONFIRMED : '' };
}

function newWorkspace() {
  return new QueryClient({
    defaultOptions: {
      queries: {
        staleTime: 30_000,
        gcTime: 5 * 60_000,
        retry: 1,
        refetchOnWindowFocus: false,
      },
      mutations: { retry: false },
    },
  });
}

type AuthenticationResult = { status: SessionStatus; authorization?: string };

export function SessionProvider({ children }: { children: ReactNode }) {
  const [state, setState] = useState<State>(initialState);
  const activeClient = useRef<QueryClient | null>(null);
  const authAttempt = useRef<AbortController | null>(null);
  const signingOut = useRef(false);

  const clearWorkspace = useCallback(() => {
    setAccountAuthorization(null);
    setMediaAuthorized(false);
    suspendWorkspaceRequests();
    thumbnailLoader.dispose();
    // User preferences (such as the theme) survive; library-specific positions and IDs do not.
    try {
      sessionStorage.removeItem('imageall-web-v2-map-viewport');
      localStorage.removeItem(collapsedTagGroupsStorageKey);
    } catch {
      // Memory and network isolation do not depend on browser storage.
    }
    const client = activeClient.current;
    activeClient.current = null;
    if (client) {
      void client.cancelQueries();
      client.clear();
    }
  }, []);

  const publish = useCallback(({ status, authorization }: AuthenticationResult) => {
    if (!status.authenticated) throw new APIError(401, 'Mac 未确认登录，请重新连接。');
    const client = newWorkspace();
    activeClient.current = client;
    setAccountAuthorization(authorization ?? null);
    setMediaAuthorized(true);
    startWorkspaceRequests();
    writeLock(null);
    setState({ phase: 'authenticated', session: status, client });
  }, []);

  useEffect(() => {
    if (readLock()) {
      clearWorkspace();
      return;
    }
    startWorkspaceRequests();
    const controller = new AbortController();
    void restoreSession(controller.signal)
      .then((status) => {
        if (!controller.signal.aborted) publish({ status });
      })
      .catch((error: unknown) => {
        if (controller.signal.aborted) return;
        clearWorkspace();
        setState({
          phase: 'unauthenticated',
          message: error instanceof APIError && error.status === 0 ? '暂时无法连接 Mac。' : '',
        });
      });
    return () => controller.abort();
  }, [clearWorkspace, publish]);

  const authenticate = useCallback(
    async (perform: (signal: AbortSignal) => Promise<AuthenticationResult>) => {
      if (authAttempt.current || signingOut.current || activeClient.current) return;
      const controller = new AbortController();
      authAttempt.current = controller;
      try {
        const result = await perform(controller.signal);
        controller.signal.throwIfAborted();
        publish(result);
      } finally {
        if (authAttempt.current === controller) authAttempt.current = null;
      }
    },
    [publish],
  );

  const pair = useCallback(
    (token: string, deviceName: string) =>
      authenticate(async (signal) => ({
        status: await pairBrowser({ pairingToken: token, deviceName }, signal),
      })),
    [authenticate],
  );

  const login = useCallback(
    (username: string, password: string) =>
      authenticate((signal) => loginWithAccount(username, password, signal)),
    [authenticate],
  );

  const logout = useCallback(async () => {
    if (signingOut.current || !activeClient.current) return;
    signingOut.current = true;
    writeLock('unconfirmed');
    clearWorkspace();
    setState({ phase: 'signingOut', message: '' });
    try {
      await logoutSession(AbortSignal.timeout(5_000));
      writeLock('locked');
      setState({ phase: 'unauthenticated', message: '' });
    } catch {
      setState({ phase: 'unauthenticated', message: UNCONFIRMED });
    } finally {
      signingOut.current = false;
    }
  }, [clearWorkspace]);

  const expire = useCallback(
    (message: string) => {
      if (signingOut.current || !activeClient.current) return;
      authAttempt.current?.abort();
      writeLock('locked');
      clearWorkspace();
      setState({ phase: 'unauthenticated', message });
    },
    [clearWorkspace],
  );

  const value = useMemo<SessionContextValue>(
    () => ({
      phase: state.phase,
      session: state.phase === 'authenticated' ? state.session : null,
      initialMessage: state.phase === 'authenticated' ? '' : state.message,
      pair,
      login,
      logout,
      expire,
    }),
    [expire, login, logout, pair, state],
  );

  return (
    <SessionContext.Provider value={value}>
      {state.phase === 'authenticated' ? (
        <QueryClientProvider client={state.client}>{children}</QueryClientProvider>
      ) : (
        children
      )}
    </SessionContext.Provider>
  );
}

export function useSession(): SessionContextValue {
  const value = useContext(SessionContext);
  if (!value) throw new Error('useSession must be used within SessionProvider');
  return value;
}
