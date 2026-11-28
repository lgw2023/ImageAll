import {
  Suspense,
  useCallback,
  useEffect,
  useMemo,
  useRef,
  useState,
  type ComponentType,
} from 'react';

import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import {
  Activity,
  Archive,
  ChevronLeft,
  Database,
  FolderKanban,
  Images,
  Map as MapIcon,
  Menu,
  Moon,
  PanelRight,
  Search,
  ScanSearch,
  Settings,
  SlidersHorizontal,
  Sun,
  Tags,
  WandSparkles,
  X,
} from 'lucide-react';
import { NavLink, Outlet, useLocation, useNavigate } from 'react-router-dom';

import { fetchCapabilities } from '@/api/capabilities';
import { errorMessage } from '@/api/errors';
import {
  dismissWorkspaceNotice,
  fetchWorkspaceNotice,
  performWorkspaceNoticeAction,
} from '@/api/workspaceNotice';
import { useConnection } from '@/features/session/ConnectionContext';
import { useSession } from '@/features/session/SessionContext';

import { useTheme } from './ThemeProvider';
import {
  WorkspaceInspectorContext,
  type WorkspaceInspectorDescriptor,
} from './WorkspaceInspectorContext';

type NavigationItem = {
  to: string;
  label: string;
  icon: ComponentType<{ size?: number; 'aria-hidden'?: boolean }>;
};

type CommandPaletteProps = {
  onClose: () => void;
  onNavigate: (path: string) => void;
  onTheme: (mode: 'system' | 'light' | 'dark') => void;
};

function CommandPalette({ onClose, onNavigate, onTheme }: CommandPaletteProps) {
  const dialogRef = useRef<HTMLDialogElement>(null);
  const firstCommandRef = useRef<HTMLButtonElement>(null);

  useEffect(() => {
    const dialog = dialogRef.current;
    if (!dialog) return;
    if (!dialog.open) dialog.showModal();
    const focusFrame = requestAnimationFrame(() => firstCommandRef.current?.focus());
    return () => {
      cancelAnimationFrame(focusFrame);
      if (dialog.open) dialog.close();
    };
  }, []);

  const commands = navigationGroups.flatMap((group) => group.items);
  return (
    <dialog
      aria-labelledby="command-palette-title"
      className="command-palette"
      onKeyDown={(event) => {
        if (event.key !== 'ArrowDown' && event.key !== 'ArrowUp') return;
        const items = Array.from(event.currentTarget.querySelectorAll('button'));
        const index = items.indexOf(document.activeElement as HTMLButtonElement);
        event.preventDefault();
        items[
          (index + (event.key === 'ArrowDown' ? 1 : -1) + items.length) % items.length
        ]?.focus();
      }}
      onCancel={(event) => {
        event.preventDefault();
        onClose();
      }}
      onClick={(event) => {
        if (event.target === event.currentTarget) onClose();
      }}
      ref={dialogRef}
    >
      <div className="command-palette-panel">
        <header>
          <div>
            <p className="eyebrow">快速操作</p>
            <h2 id="command-palette-title">命令面板</h2>
          </div>
          <kbd>⌘ K</kbd>
        </header>
        <p className="command-palette-help">方向键移动，回车执行，Esc 返回原位置。</p>
        <div className="command-list" role="list">
          {commands.map((command, index) => {
            const Icon = command.icon;
            return (
              <button
                autoFocus={index === 0}
                key={command.to}
                onClick={() => onNavigate(command.to)}
                ref={index === 0 ? firstCommandRef : undefined}
                type="button"
              >
                <Icon aria-hidden={true} size={17} />
                打开{command.label}
              </button>
            );
          })}
          <button onClick={() => onTheme('system')} type="button">
            <Sun aria-hidden="true" size={17} /> 跟随系统主题
          </button>
          <button onClick={() => onTheme('light')} type="button">
            <Sun aria-hidden="true" size={17} /> 使用浅色主题
          </button>
          <button onClick={() => onTheme('dark')} type="button">
            <Moon aria-hidden="true" size={17} /> 使用深色主题
          </button>
        </div>
      </div>
    </dialog>
  );
}

const navigationGroups: { label: string; items: NavigationItem[] }[] = [
  {
    label: '照片',
    items: [
      { to: '/gallery', label: '图库', icon: Images },
      { to: '/review', label: '审查', icon: ScanSearch },
    ],
  },
  {
    label: '工具',
    items: [
      { to: '/map', label: '世界地图', icon: MapIcon },
      { to: '/training', label: '训练', icon: WandSparkles },
      { to: '/slimming', label: '图库精简', icon: Archive },
    ],
  },
  {
    label: '管理',
    items: [
      { to: '/sources', label: '照片来源', icon: FolderKanban },
      { to: '/storage', label: '存储与维护', icon: Database },
      { to: '/tags', label: '标签库', icon: Tags },
      { to: '/activity', label: '活动', icon: Activity },
      { to: '/settings', label: '设置', icon: Settings },
    ],
  },
];

const routeTitles = new Map(
  navigationGroups.flatMap((group) => group.items.map((item) => [item.to, item.label])),
);
routeTitles.set('/assets', '照片详情');

export function AppShell() {
  const [compact, setCompact] = useState(() => window.matchMedia('(max-width: 899px)').matches);
  const [navigationOpen, setNavigationOpen] = useState(false);
  const [commandPaletteOpen, setCommandPaletteOpen] = useState(false);
  const commandTriggerRef = useRef<HTMLButtonElement>(null);
  const commandOriginRef = useRef<HTMLElement | null>(null);
  const navigationTriggerRef = useRef<HTMLButtonElement>(null);
  const inspectorTriggerRef = useRef<HTMLButtonElement>(null);
  const [inspectorOpen, setInspectorOpen] = useState(false);
  const navigationRef = useRef<HTMLElement>(null);
  const inspectorCloseRef = useRef<HTMLButtonElement>(null);
  const panelCoversWorkspace = compact && (navigationOpen || inspectorOpen);

  useEffect(() => {
    const query = window.matchMedia('(max-width: 899px)');
    const update = () => {
      setCompact(query.matches);
      if (!query.matches) setNavigationOpen(false);
    };
    query.addEventListener('change', update);
    return () => query.removeEventListener('change', update);
  }, []);

  useEffect(() => {
    const frame = requestAnimationFrame(() => {
      if (inspectorOpen) inspectorCloseRef.current?.focus({ preventScroll: true });
      if (navigationOpen) {
        const nav = navigationRef.current;
        (
          nav?.querySelector<HTMLAnchorElement>('a.active') ??
          nav?.querySelector<HTMLAnchorElement>('nav a')
        )?.focus({ preventScroll: true });
      }
    });
    return () => cancelAnimationFrame(frame);
  }, [inspectorOpen, navigationOpen]);

  const [workspaceInspector, setWorkspaceInspector] = useState<{
    ownerID: string;
    descriptor: WorkspaceInspectorDescriptor;
  } | null>(null);
  const location = useLocation();
  const navigate = useNavigate();
  const queryClient = useQueryClient();
  const theme = useTheme();
  const session = useSession();
  const connection = useConnection();
  const capabilities = useQuery({
    queryKey: ['capabilities'],
    queryFn: ({ signal }) => fetchCapabilities(signal),
    staleTime: 60_000,
    retry: 1,
  });
  const noticesSupported = capabilities.data?.capabilities.includes('workspaceNotices') ?? false;
  const notice = useQuery({
    queryKey: ['workspace-notice'],
    queryFn: ({ signal }) => fetchWorkspaceNotice(signal),
    enabled: noticesSupported,
    refetchInterval: connection.phase === 'online' ? 15_000 : false,
  });
  const dismissNotice = useMutation({
    mutationFn: dismissWorkspaceNotice,
    onSuccess: (next) => queryClient.setQueryData(['workspace-notice'], next),
  });
  const runNoticeAction = useMutation({
    mutationFn: ({ noticeID, actionID }: { noticeID: string; actionID: string }) =>
      performWorkspaceNoticeAction(noticeID, actionID),
    onSuccess: (response, variables) => {
      queryClient.setQueryData(['workspace-notice'], response.notice);
      const action = notice.data?.actions.find((candidate) => candidate.id === variables.actionID);
      if (response.performed && action?.kind === 'openRecycleBin') {
        void navigate('/slimming?section=recycle');
      }
      if (response.performed) {
        void Promise.all([
          queryClient.invalidateQueries({ queryKey: ['assets'] }),
          queryClient.invalidateQueries({ queryKey: ['tags'] }),
          queryClient.invalidateQueries({ queryKey: ['slimming-recycle'] }),
        ]);
      }
    },
  });
  const routePath = `/${location.pathname.split('/').find(Boolean) ?? 'gallery'}`;
  const title = routeTitles.get(routePath) ?? '工作区';
  const activeNotice = notice.data;
  const publishWorkspaceInspector = useCallback(
    (ownerID: string, descriptor: WorkspaceInspectorDescriptor) => {
      setWorkspaceInspector({ ownerID, descriptor });
    },
    [],
  );
  const clearWorkspaceInspector = useCallback((ownerID: string) => {
    setWorkspaceInspector((current) => (current?.ownerID === ownerID ? null : current));
  }, []);
  const workspaceInspectorRegistry = useMemo(
    () => ({ publish: publishWorkspaceInspector, clear: clearWorkspaceInspector }),
    [clearWorkspaceInspector, publishWorkspaceInspector],
  );

  function closeCommandPalette() {
    setCommandPaletteOpen(false);
    const origin = commandOriginRef.current;
    requestAnimationFrame(() =>
      (origin?.isConnected && origin !== document.body ? origin : commandTriggerRef.current)?.focus(
        {
          preventScroll: true,
        },
      ),
    );
  }

  function closeInspector() {
    setInspectorOpen(false);
    requestAnimationFrame(() => inspectorTriggerRef.current?.focus({ preventScroll: true }));
  }

  useEffect(() => {
    const openFromKeyboard = (event: KeyboardEvent) => {
      const target = event.target;
      const editing =
        target instanceof HTMLInputElement ||
        target instanceof HTMLTextAreaElement ||
        target instanceof HTMLSelectElement ||
        (target instanceof HTMLElement && target.isContentEditable);
      if (event.defaultPrevented) return;
      const shortcut = (event.metaKey || event.ctrlKey) && event.key.toLowerCase() === 'k';
      if (shortcut || (event.key === '?' && !editing)) {
        if (!commandPaletteOpen && document.querySelector('dialog[open]')) return;
        event.preventDefault();
        if (event.repeat) return;
        if (commandPaletteOpen) {
          closeCommandPalette();
        } else {
          commandOriginRef.current =
            document.activeElement instanceof HTMLElement ? document.activeElement : null;
          setCommandPaletteOpen(true);
        }
      } else if (event.key === 'Escape' && !document.querySelector('dialog[open]')) {
        if (inspectorOpen) closeInspector();
        else if (navigationOpen) {
          setNavigationOpen(false);
          requestAnimationFrame(() => navigationTriggerRef.current?.focus({ preventScroll: true }));
        }
      }
    };
    window.addEventListener('keydown', openFromKeyboard);
    return () => window.removeEventListener('keydown', openFromKeyboard);
  }, [commandPaletteOpen, inspectorOpen, navigationOpen]);

  return (
    <div className="app-frame" data-visual-system="helios">
      <a inert={panelCoversWorkspace} className="skip-link" href="#main-content">
        跳到主要内容
      </a>
      <header className="titlebar" inert={panelCoversWorkspace}>
        <button
          ref={navigationTriggerRef}
          aria-controls="workspace-navigation"
          aria-expanded={navigationOpen}
          aria-label={navigationOpen ? '关闭导航' : '打开导航'}
          className="icon-button navigation-toggle"
          onClick={() =>
            setNavigationOpen((value) => {
              const next = !value;
              if (next) setInspectorOpen(false);
              return next;
            })
          }
          type="button"
        >
          {navigationOpen ? <X size={18} /> : <Menu size={18} />}
        </button>
        <div className="titlebar-heading">
          <span className="titlebar-product" aria-label="ImageAll">
            IMAGE<span aria-hidden="true">/</span>ALL
          </span>
          <span aria-hidden="true" className="titlebar-separator" />
          <h1>{title}</h1>
        </div>
        <div className="titlebar-actions">
          <span
            className="connection-pill"
            data-state={connection.phase === 'online' ? 'online' : 'offline'}
          >
            <span className="connection-dot" aria-hidden="true" />
            {connection.phase === 'online'
              ? '已连接'
              : connection.phase === 'offline'
                ? 'Mac 离线'
                : connection.phase === 'retrying'
                  ? '正在重连'
                  : '正在连接'}
          </span>
          <button
            aria-haspopup="dialog"
            aria-label="打开命令面板"
            className="command-trigger"
            onClick={() => {
              commandOriginRef.current = commandTriggerRef.current;
              setCommandPaletteOpen(true);
            }}
            ref={commandTriggerRef}
            type="button"
          >
            <Search aria-hidden="true" size={18} />
            <span>搜索 / 命令</span>
            <kbd>⌘ K</kbd>
          </button>
          <button
            aria-label={theme.resolved === 'dark' ? '使用浅色主题' : '使用深色主题'}
            className="icon-button theme-toggle"
            onClick={() => theme.setMode(theme.resolved === 'dark' ? 'light' : 'dark')}
            type="button"
          >
            {theme.resolved === 'dark' ? <Sun size={18} /> : <Moon size={18} />}
          </button>
          <button
            aria-controls="workspace-inspector"
            aria-expanded={inspectorOpen}
            aria-label={inspectorOpen ? '隐藏检视器' : '显示检视器'}
            className="icon-button inspector-toggle"
            onClick={() =>
              setInspectorOpen((value) => {
                const next = !value;
                if (next) setNavigationOpen(false);
                return next;
              })
            }
            ref={inspectorTriggerRef}
            type="button"
          >
            <PanelRight size={18} />
          </button>
        </div>
      </header>

      <aside
        ref={navigationRef}
        inert={compact && !navigationOpen}
        id="workspace-navigation"
        className="sidebar"
        data-open={navigationOpen}
      >
        <div className="sidebar-brand">
          <div className="sidebar-brand-mark" aria-hidden="true">
            <span>IA</span>
          </div>
          <div>
            <strong>ImageAll</strong>
            <span>Photo intelligence</span>
          </div>
        </div>
        {compact && navigationOpen ? (
          <button
            className="button"
            type="button"
            onClick={() => {
              setNavigationOpen(false);
              requestAnimationFrame(() =>
                navigationTriggerRef.current?.focus({ preventScroll: true }),
              );
            }}
          >
            收起导航
          </button>
        ) : null}
        <nav aria-label="主导航">
          {navigationGroups.map((group, groupIndex) => (
            <section className="navigation-group" key={group.label}>
              <h2>{group.label}</h2>
              {group.items.map((item, itemIndex) => {
                const Icon = item.icon;
                return (
                  <NavLink
                    className={({ isActive }) => `navigation-link${isActive ? ' active' : ''}`}
                    aria-label={item.label}
                    data-label={item.label}
                    key={item.to}
                    onClick={() => {
                      if (navigationOpen) {
                        setNavigationOpen(false);
                        requestAnimationFrame(() =>
                          document.getElementById('main-content')?.focus({ preventScroll: true }),
                        );
                      }
                    }}
                    to={item.to}
                  >
                    <span className="navigation-index" aria-hidden="true">
                      {String(groupIndex + 1).padStart(2, '0')}.
                      {String(itemIndex + 1).padStart(2, '0')}
                    </span>
                    <Icon aria-hidden={true} size={17} />
                    <span>{item.label}</span>
                  </NavLink>
                );
              })}
            </section>
          ))}
        </nav>
        <a className="legacy-link" href="/legacy/">
          <ChevronLeft aria-hidden="true" size={15} /> 返回旧版
        </a>
      </aside>

      {navigationOpen ? (
        <button
          tabIndex={-1}
          className="sidebar-scrim"
          aria-label="关闭导航"
          onClick={() => {
            setNavigationOpen(false);
            requestAnimationFrame(() =>
              navigationTriggerRef.current?.focus({ preventScroll: true }),
            );
          }}
          type="button"
        />
      ) : null}

      <main inert={panelCoversWorkspace} className="workspace" id="main-content" tabIndex={-1}>
        {connection.phase === 'offline' || connection.phase === 'retrying' ? (
          <div className="connection-banner" role="status">
            <div>
              <strong>
                {connection.phase === 'offline' ? '与 Mac 的连接已中断' : '正在恢复实时连接'}
              </strong>
              <span>{connection.detail}</span>
            </div>
            <button className="button" onClick={connection.retry} type="button">
              重试
            </button>
          </div>
        ) : null}
        {activeNotice ? (
          <section
            aria-live={activeNotice.severity === 'warning' ? 'assertive' : 'polite'}
            className="workspace-notice"
            data-severity={activeNotice.severity}
          >
            <p>{activeNotice.message}</p>
            <div className="workspace-notice-actions">
              {activeNotice.actions.map((action) => (
                <button
                  className="button"
                  disabled={runNoticeAction.isPending}
                  key={action.id}
                  onClick={() =>
                    runNoticeAction.mutate({ noticeID: activeNotice.id, actionID: action.id })
                  }
                  type="button"
                >
                  {action.title}
                </button>
              ))}
              <button
                aria-label="关闭工作区通知"
                className="icon-button"
                disabled={dismissNotice.isPending}
                onClick={() => dismissNotice.mutate(activeNotice.id)}
                type="button"
              >
                <X aria-hidden="true" size={16} />
              </button>
            </div>
          </section>
        ) : null}
        {dismissNotice.isError || runNoticeAction.isError ? (
          <p className="form-error" role="alert">
            {errorMessage(dismissNotice.error ?? runNoticeAction.error)}
          </p>
        ) : null}
        <WorkspaceInspectorContext.Provider value={workspaceInspectorRegistry}>
          <Suspense
            fallback={
              <div className="route-loading" role="status">
                正在载入工作区…
              </div>
            }
          >
            <Outlet />
          </Suspense>
        </WorkspaceInspectorContext.Provider>
      </main>

      <aside
        id="workspace-inspector"
        inert={!inspectorOpen}
        className="inspector"
        data-open={inspectorOpen}
        aria-label="检视器"
      >
        <div className="inspector-header">
          <div>
            <p className="eyebrow">
              {workspaceInspector?.descriptor.eyebrow ?? 'Session inspector'}
            </p>
            <h2>{workspaceInspector?.descriptor.title ?? '工作区状态'}</h2>
          </div>
          <span className="inspector-live">
            <span aria-hidden="true" /> LIVE
          </span>
          <button
            ref={inspectorCloseRef}
            className="icon-button inspector-close"
            aria-label="关闭检视器"
            onClick={closeInspector}
            type="button"
          >
            <X size={17} />
          </button>
        </div>
        {workspaceInspector ? (
          inspectorOpen ? (
            workspaceInspector.descriptor.content
          ) : null
        ) : (
          <>
            <dl className="metadata-list">
              <div>
                <dt>会话</dt>
                <dd>
                  {session.session?.authMode === 'account'
                    ? (session.session.username ?? '账户')
                    : '已配对设备'}
                </dd>
              </div>
              <div>
                <dt>Host</dt>
                <dd>{capabilities.data?.hostAppVersion ?? '—'}</dd>
              </div>
              <div>
                <dt>协议</dt>
                <dd>{capabilities.data ? `v${String(capabilities.data.protocolVersion)}` : '—'}</dd>
              </div>
              <div>
                <dt>传输</dt>
                <dd>{capabilities.data?.usesTLS ? 'TLS' : '本机 loopback'}</dd>
              </div>
            </dl>
            <div className="inspector-note">
              <SlidersHorizontal size={17} aria-hidden="true" />
              <p>选中照片或工作项后，属性和上下文操作将显示在这里。</p>
            </div>
          </>
        )}
        <button
          className="button inspector-logout"
          onClick={() => void session.logout()}
          type="button"
        >
          退出当前会话
        </button>
      </aside>
      {commandPaletteOpen ? (
        <CommandPalette
          onClose={closeCommandPalette}
          onNavigate={(path) => {
            setCommandPaletteOpen(false);
            setNavigationOpen(false);
            setInspectorOpen(false);
            void navigate(path);
            requestAnimationFrame(() =>
              document.getElementById('main-content')?.focus({ preventScroll: true }),
            );
          }}
          onTheme={(mode) => {
            theme.setMode(mode);
            closeCommandPalette();
          }}
        />
      ) : null}
    </div>
  );
}
