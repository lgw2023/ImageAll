import { useCallback, useEffect, useMemo, useRef, useState, type ReactNode } from 'react';

import { useInfiniteQuery, useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import {
  Check,
  ChevronDown,
  ChevronLeft,
  ChevronRight,
  Grid3X3,
  Ratio,
  RotateCcw,
  ScanSearch,
  SkipForward,
  X,
} from 'lucide-react';
import { Link, useSearchParams } from 'react-router-dom';

import { fetchSources } from '@/api/assets';
import { fetchCapabilities } from '@/api/capabilities';
import type { ReviewDecisionAction } from '@/api/contracts/review';
import { APIError, errorMessage } from '@/api/errors';
import { fetchGeneralSettings } from '@/api/management';
import {
  applyReviewDecision,
  fetchReviewOverview,
  fetchReviewQueue,
  undoReviewDecision,
} from '@/api/review';
import { fetchTagGroups, fetchTags } from '@/api/tags';
import { fetchTagLibrarySuggestions } from '@/api/training';
import { useCollapsedTagGroups } from '@/features/tags/useCollapsedTagGroups';

import { ReviewLocalModelPanel } from './ReviewLocalModelPanel';
import { buildReviewTagGroups } from './reviewGroups';
import {
  formatSuggestionScore,
  reviewItemKey,
  reviewOriginLabels,
  reviewQueueEmptyState,
  reviewTaskStatusText,
} from './reviewPresentation';
import { ReviewSinglePhotoDialog } from './ReviewSinglePhotoDialog';
import { ReviewSourceScope } from './ReviewSourceScope';
import { ReviewTagControls } from './ReviewTagControls';

const emptySelection = new Set<string>();
const reviewDensityOptions = [
  { value: 0, label: '微缩' },
  { value: 1, label: '精细' },
  { value: 2, label: '紧凑' },
  { value: 3, label: '标准' },
  { value: 4, label: '大图' },
  { value: 5, label: '较大' },
  { value: 6, label: '很大' },
  { value: 7, label: '特大' },
  { value: 8, label: '巨大' },
] as const;

function reviewDensity(parameters: URLSearchParams): number {
  const rawValue = parameters.get('density');
  if (rawValue === null) return 3;
  const value = Number(rawValue);
  return Number.isInteger(value) && value >= 0 && value <= 8 ? value : 3;
}

function useScopedSet(scopeKey: string) {
  const [state, setState] = useState({ scopeKey, values: new Set<string>() });
  const values = state.scopeKey === scopeKey ? state.values : emptySelection;
  const setValues = useCallback(
    (update: Set<string> | ((current: Set<string>) => Set<string>)) => {
      setState((current) => {
        const currentValues = current.scopeKey === scopeKey ? current.values : emptySelection;
        return {
          scopeKey,
          values: typeof update === 'function' ? update(currentValues) : update,
        };
      });
    },
    [scopeKey],
  );
  return [values, setValues] as const;
}

function reviewSourceIDs(parameters: URLSearchParams): string[] | null {
  if (parameters.get('sourceScope') === 'none') return [];
  const sourceIDs = [...new Set(parameters.getAll('source').filter(Boolean))];
  return sourceIDs.length ? sourceIDs : null;
}

function scopeKey(sourceIDs: string[] | null) {
  return sourceIDs === null ? 'all' : `sources:${sourceIDs.join(',')}`;
}

function queueHref(tagID: string, search: string) {
  const parameters = new URLSearchParams(search);
  parameters.set('tag', tagID);
  return `/review/queue?${parameters.toString()}`;
}

function overviewHref(search: string) {
  const parameters = new URLSearchParams(search);
  parameters.delete('tag');
  const query = parameters.toString();
  return query ? `/review?${query}` : '/review';
}

type ReviewWorkspaceProps = {
  availableSourceIDs: string[];
  sourceIDs: string[] | null;
  sourceScope: ReactNode;
  search: string;
};

function ReviewOverview({
  availableSourceIDs,
  sourceIDs,
  sourceScope,
  search,
}: ReviewWorkspaceProps) {
  const mediaKind = new URLSearchParams(search).get('mediaKind') === 'video' ? 'video' : 'image';
  const sourceScopeKey = `${mediaKind}:${scopeKey(sourceIDs)}`;
  const overview = useQuery({
    queryKey: ['review-overview', sourceScopeKey],
    queryFn: ({ signal }) => fetchReviewOverview(sourceIDs, signal, mediaKind),
    placeholderData: (previous) => previous,
  });
  const tags = useQuery({
    queryKey: ['tags'],
    queryFn: ({ signal }) => fetchTags(signal),
    staleTime: 60_000,
  });
  const tagGroups = useQuery({
    queryKey: ['tag-groups'],
    queryFn: ({ signal }) => fetchTagGroups(signal),
    staleTime: 60_000,
  });
  const capabilities = useQuery({
    queryKey: ['capabilities'],
    queryFn: ({ signal }) => fetchCapabilities(signal),
    staleTime: 60_000,
  });
  const supportsLibrarySuggestions =
    capabilities.data?.capabilities.includes('librarySuggestions') === true;
  const supportsGeneralSettings =
    capabilities.data?.capabilities.includes('generalSettings') === true;
  const settings = useQuery({
    queryKey: ['general-settings'],
    queryFn: ({ signal }) => fetchGeneralSettings(signal),
    enabled: supportsGeneralSettings,
  });
  const tagSuggestions = useQuery({
    queryKey: ['tag-library-suggestions', mediaKind],
    queryFn: ({ signal }) => fetchTagLibrarySuggestions(mediaKind, signal),
    enabled: supportsLibrarySuggestions,
    refetchInterval: (query) =>
      query.state.data?.activities.some((activity) =>
        ['preparingCandidates', 'scoring', 'publishing'].includes(activity.phase),
      )
        ? 1_500
        : false,
  });
  const effectiveSourceIDs = sourceIDs ?? availableSourceIDs;
  const groupedTags = useMemo(
    () => buildReviewTagGroups(tags.data ?? [], tagGroups.data ?? [], overview.data?.tags ?? []),
    [overview.data?.tags, tagGroups.data, tags.data],
  );
  const { collapsedGroups, toggleGroup } = useCollapsedTagGroups();
  const groupToggleRefs = useRef(new Map<string, HTMLButtonElement>());
  const moveGroupFocus = (groupID: string, event: React.KeyboardEvent<HTMLButtonElement>) => {
    const currentIndex = groupedTags.findIndex(({ group }) => group.id === groupID);
    if (currentIndex < 0) return;
    let nextIndex: number | null = null;
    if (event.key === 'ArrowDown' || event.key === 'ArrowRight') {
      nextIndex = Math.min(currentIndex + 1, groupedTags.length - 1);
    } else if (event.key === 'ArrowUp' || event.key === 'ArrowLeft') {
      nextIndex = Math.max(currentIndex - 1, 0);
    } else if (event.key === 'Home') nextIndex = 0;
    else if (event.key === 'End') nextIndex = groupedTags.length - 1;
    if (nextIndex === null) return;
    event.preventDefault();
    const nextGroup = groupedTags[nextIndex];
    if (nextGroup) groupToggleRefs.current.get(nextGroup.group.id)?.focus({ preventScroll: true });
  };
  if (overview.isPending || tags.isPending || tagGroups.isPending)
    return (
      <div className="workspace-state" role="status">
        正在载入审查概览…
      </div>
    );
  if (overview.isError) {
    return (
      <div className="workspace-state workspace-state-error" role="alert">
        <strong>无法载入审查概览</strong>
        <p>{errorMessage(overview.error)}</p>
        <button className="button" onClick={() => void overview.refetch()} type="button">
          重试
        </button>
      </div>
    );
  }

  return (
    <section className="domain-workspace" aria-labelledby="review-title">
      <header className="domain-heading">
        <div>
          <p className="eyebrow">照片</p>
          <h2 id="review-title">审查</h2>
          <p>按标签处理 Host 生成的待确认建议。</p>
        </div>
        <div className="review-heading-actions">
          {sourceScope}
          <strong className="large-count">门槛以上全部保留</strong>
          <strong className="large-count">
            {overview.data.totalPendingSuggestionCount.toLocaleString('zh-CN')} 待处理
          </strong>
        </div>
      </header>

      <div className="review-overview-layout" data-models={supportsLibrarySuggestions}>
        {supportsLibrarySuggestions ? <ReviewLocalModelPanel sourceIDs={sourceIDs} /> : null}
        <div className="review-overview-content">
          {overview.data.tags.length ? (
            <div className="review-tag-groups">
              {groupedTags.map(({ group, tags: groupTags }) => {
                const collapsed = collapsedGroups.has(group.id);
                const contentID = `review-group-${group.id}`;
                const headingID = `${contentID}-heading`;
                const pendingCount = groupTags.reduce(
                  (total, tag) => total + tag.pendingSuggestionCount,
                  0,
                );
                return (
                  <section aria-labelledby={headingID} className="review-tag-group" key={group.id}>
                    <button
                      aria-controls={contentID}
                      aria-expanded={!collapsed}
                      className="review-tag-group-toggle"
                      onClick={() => toggleGroup(group.id)}
                      onKeyDown={(event) => moveGroupFocus(group.id, event)}
                      ref={(element) => {
                        if (element) groupToggleRefs.current.set(group.id, element);
                        else groupToggleRefs.current.delete(group.id);
                      }}
                      type="button"
                    >
                      {collapsed ? (
                        <ChevronRight aria-hidden="true" size={17} />
                      ) : (
                        <ChevronDown aria-hidden="true" size={17} />
                      )}
                      <h3 id={headingID}>{group.displayName}</h3>
                      <span>{groupTags.length.toLocaleString('zh-CN')} 个标签</span>
                      <strong>{pendingCount.toLocaleString('zh-CN')} 条待审</strong>
                    </button>
                    <div className="review-tag-grid" hidden={collapsed} id={contentID}>
                      {groupTags.map((tag) => (
                        <article className="review-tag-card" key={tag.id}>
                          <div>
                            <h3>{tag.displayName}</h3>
                            <span data-status={tag.taskStatus}>{reviewTaskStatusText(tag)}</span>
                          </div>
                          <strong>{tag.pendingSuggestionCount.toLocaleString('zh-CN')}</strong>
                          <p>
                            已确认 {tag.acceptedSampleCount.toLocaleString('zh-CN')} · 已拒绝{' '}
                            {tag.rejectedSampleCount.toLocaleString('zh-CN')}
                          </p>
                          {tag.missingPositiveCount > 0 || tag.missingNegativeCount > 0 ? (
                            <p>
                              还需确认 {tag.missingPositiveCount.toLocaleString('zh-CN')} · 拒绝{' '}
                              {tag.missingNegativeCount.toLocaleString('zh-CN')}
                            </p>
                          ) : null}
                          <ReviewTagControls
                            mediaKind={mediaKind}
                            settings={settings.data}
                            sourceIDs={effectiveSourceIDs}
                            suggestions={tagSuggestions.data}
                            tag={tag}
                          />
                          {tag.canReview && tag.pendingSuggestionCount > 0 ? (
                            <Link className="button button-primary" to={queueHref(tag.id, search)}>
                              开始审查
                            </Link>
                          ) : (
                            <span className="muted-label">当前没有可审查项目</span>
                          )}
                        </article>
                      ))}
                    </div>
                  </section>
                );
              })}
            </div>
          ) : (
            <div className="workspace-state">
              <ScanSearch aria-hidden="true" size={26} />
              <strong>还没有审查标签</strong>
              <p>先在标签库建立样本或运行建议任务。</p>
            </div>
          )}
        </div>
      </div>
    </section>
  );
}

type ReviewDecisionIntent = { assetIDs: string[]; action: ReviewDecisionAction };

function reviewDecisionResultUnconfirmed(error: unknown): boolean {
  if (error instanceof APIError) {
    // A transport failure, gateway timeout, server error, or unreadable 2xx
    // can arrive after the host applied the decision.
    const { status } = error;
    return status === 0 || status === 408 || (status >= 500 && status < 600)
      || (status >= 200 && status < 300);
  }
  // Reading or decoding the successful response body can also fail.
  return error instanceof SyntaxError || error instanceof TypeError;
}

function ReviewQueue({
  tagID,
  sourceIDs,
  sourceScope,
  search,
}: ReviewWorkspaceProps & { tagID: string }) {
  const [viewParameters, setViewParameters] = useSearchParams();
  const queryClient = useQueryClient();
  const gridRef = useRef<HTMLDivElement>(null);
  const hasFocusedGrid = useRef(false);
  const mediaKind = new URLSearchParams(search).get('mediaKind') === 'video' ? 'video' : 'image';
  const sourceScopeKey = `${mediaKind}:${scopeKey(sourceIDs)}`;
  const queueScopeKey = `${tagID}:${sourceScopeKey}`;
  const density = reviewDensity(viewParameters);
  const aspect = viewParameters.get('aspect') === 'original' ? 'original' : 'square';
  const [selected, setSelected] = useScopedSet(queueScopeKey);
  const [dismissed, setDismissed] = useScopedSet(queueScopeKey);
  const [message, setMessage] = useState('');
  const [undoID, setUndoID] = useState<string | null>(null);
  const [retryDecision, setRetryDecision] = useState<ReviewDecisionIntent | null>(null);
  const unconfirmedDecisions = useRef(new Map<string, { operationID: string; assetIDs: string[] }>());
  const decisionInFlight = useRef(false);
  const [activeItemKey, setActiveItemKey] = useState<string | null>(null);
  const [previewItemKey, setPreviewItemKey] = useState<string | null>(null);
  const overview = useQuery({
    queryKey: ['review-overview', sourceScopeKey],
    queryFn: ({ signal }) => fetchReviewOverview(sourceIDs, signal, mediaKind),
  });
  const queue = useInfiniteQuery({
    queryKey: ['review-queue', tagID, sourceScopeKey],
    queryFn: ({ pageParam, signal }) => fetchReviewQueue(tagID, sourceIDs, pageParam, signal, mediaKind),
    initialPageParam: null as string | null,
    getNextPageParam: (page) => page.nextCursor ?? undefined,
  });
  const items = useMemo(
    () =>
      (queue.data?.pages.flatMap((page) => page.items) ?? []).filter(
        (item) => !dismissed.has(item.assetID.toLowerCase()),
      ),
    [dismissed, queue.data],
  );
  const resolvedActiveItemKey = items.some((item) => reviewItemKey(item) === activeItemKey)
    ? activeItemKey
    : items[0]
      ? reviewItemKey(items[0])
      : null;
  const activeIndex = resolvedActiveItemKey
    ? items.findIndex((item) => reviewItemKey(item) === resolvedActiveItemKey)
    : -1;
  const previewIndex = previewItemKey
    ? items.findIndex((item) => reviewItemKey(item) === previewItemKey)
    : -1;
  const previewItem = previewIndex >= 0 ? items[previewIndex] : null;
  const tagOverview = overview.isSuccess && !overview.isPlaceholderData
    ? overview.data.tags.find((tag) => tag.id === tagID)
    : undefined;
  const queueLoading = queue.isPending || queue.isPlaceholderData;
  const refreshingScope = queue.isFetching && !queue.isFetchingNextPage;
  async function reconcileReviewQueue() {
    void queryClient.invalidateQueries({ queryKey: ['review-overview'] });
    const updated = await queue.refetch();
    if (updated.isSuccess) setDismissed(new Set());
    return updated.isSuccess;
  }

  const decision = useMutation({
    mutationFn: async (intent: ReviewDecisionIntent & {
      key: string;
      operationID: string;
      retry: boolean;
    }) => {
      const { assetIDs, action, key, operationID } = intent;
      try {
        const receipt = await applyReviewDecision(tagID, assetIDs, action, operationID);
        if (receipt.appliedAssetCount <= assetIDs.length) {
          unconfirmedDecisions.current.delete(key);
          if (!receipt.replayed && receipt.appliedAssetCount > 0) {
            // A newer confirmed write can supersede an older unknown request.
            // With a partial count the affected IDs are unknown, so invalidate
            // every old intent overlapping the newer requested set.
            const affected = new Set(assetIDs);
            for (const [oldKey, old] of unconfirmedDecisions.current) {
              if (old.assetIDs.some((id) => affected.has(id))) {
                unconfirmedDecisions.current.delete(oldKey);
              }
            }
          }
        }
        return receipt;
      } catch (error) {
        if (!reviewDecisionResultUnconfirmed(error)) unconfirmedDecisions.current.delete(key);
        throw error;
      }
    },
    onSuccess: async (response, variables) => {
      const requested = variables.assetIDs.length;
      const applied = response.appliedAssetCount;
      setSelected(new Set());
      if (applied === requested) {
        setUndoID(response.undoID);
        if (variables.retry || response.replayed) {
          // A replay proves what happened to the original request, not which
          // suggestions are still pending after any later edits.
          const confirmed = `Mac 已确认该请求处理 ${String(applied)} 项建议。`;
          setMessage(confirmed);
          const updated = await reconcileReviewQueue();
          if (updated) setMessage(`${confirmed}已重新读取当前队列。`);
        } else {
          setDismissed((current) => new Set([...current, ...variables.assetIDs]));
          setMessage(`已处理 ${String(applied)} 项建议。`);
          void queryClient.invalidateQueries({ queryKey: ['review-overview'] });
        }
        return;
      }

      // The receipt gives a count, not an asset list. The latest server queue
      // decides which items remain; don't locally hide or advance past them.
      setUndoID(applied > 0 && applied < requested ? response.undoID : null);
      if (applied > requested) setRetryDecision({ assetIDs: variables.assetIDs, action: variables.action });
      const result =
        applied > requested
          ? 'Mac 回报的处理数量与请求不符，结果未确认。'
          : applied === 0
            ? 'Mac 未确认处理任何一项建议。'
            : `Mac 确认处理 ${String(applied)} / ${String(requested)} 项，未说明具体项目。`;
      setMessage(result);
      const updated = await reconcileReviewQueue();
      if (updated) setMessage(`${result}已重新读取当前队列。`);
    },
  });
  const undo = useMutation({
    mutationFn: (id: string) => undoReviewDecision(id),
    onSuccess: async (response, id) => {
      setUndoID((current) => current === id ? null : current);
      setSelected(new Set());
      const result = response.restoredAssetCount > 0
        ? `已撤销并恢复 ${String(response.restoredAssetCount)} 项。`
        : 'Mac 未确认恢复任何一项建议。';
      setMessage(result);
      await reconcileReviewQueue();
    },
    onError: async (error, id) => {
      const terminal = error instanceof APIError && (error.status === 409 || error.status === 404);
      if (!terminal) {
        setMessage(errorMessage(error));
        return;
      }
      setUndoID((current) => current === id ? null : current);
      setSelected(new Set());
      const result = error.status === 409
        ? `未撤销：${errorMessage(error)}`
        : '未撤销：这次撤销已过期。';
      setMessage(result);
      const updated = await reconcileReviewQueue();
      if (updated) setMessage(`${result}已重新读取当前队列。`);
    },
  });

  const pending = decision.isPending || undo.isPending || queueLoading || queue.isError || refreshingScope;

  const apply = useCallback(
    async (
      assetIDs: string[],
      action: ReviewDecisionAction,
      continueFromItemKey: string | null = null,
      keepPreviewOpen = false,
    ) => {
      if (pending || decisionInFlight.current || !assetIDs.length) return;
      const uniqueAssetIDs = [...new Set(assetIDs.map((id) => id.toLowerCase()))].sort();
      const requestedIDs = new Set(uniqueAssetIDs);
      const currentIndex = continueFromItemKey
        ? items.findIndex((item) => reviewItemKey(item) === continueFromItemKey)
        : -1;
      const remaining = items.filter((item) => !requestedIDs.has(item.assetID.toLowerCase()));
      const continuation =
        currentIndex >= 0
          ? (items.slice(currentIndex + 1).find((item) => !requestedIDs.has(item.assetID.toLowerCase())) ??
            items.slice(0, currentIndex).find((item) => !requestedIDs.has(item.assetID.toLowerCase())) ??
            null)
          : null;
      const key = JSON.stringify([tagID, sourceScopeKey, uniqueAssetIDs, action]);
      const previousID = unconfirmedDecisions.current.get(key)?.operationID;
      const operationID = previousID ?? crypto.randomUUID();
      const retry = previousID !== undefined;
      unconfirmedDecisions.current.set(key, { operationID, assetIDs: uniqueAssetIDs });
      decisionInFlight.current = true;
      setRetryDecision(null);
      setMessage('');
      try {
        const response = await decision.mutateAsync({
          assetIDs: uniqueAssetIDs, action, key, operationID, retry,
        });
        if (retry || response.replayed || response.appliedAssetCount !== uniqueAssetIDs.length) return;
        const nextItem = continuation ?? remaining[0] ?? null;
        const nextItemKey = nextItem ? reviewItemKey(nextItem) : null;
        setActiveItemKey(nextItemKey);
        if (keepPreviewOpen) setPreviewItemKey(nextItemKey);
      } catch (error) {
        if (unconfirmedDecisions.current.get(key)?.operationID === operationID) {
          setRetryDecision({ assetIDs: uniqueAssetIDs, action });
          const verb = action === 'accept' ? '接受' : action === 'reject' ? '拒绝' : '清除';
          setMessage(`Mac 未确认“${verb} ${String(uniqueAssetIDs.length)} 项”的结果（${errorMessage(error)}）。重试将沿用原请求编号。`);
        } else {
          setMessage(errorMessage(error));
        }
      } finally {
        decisionInFlight.current = false;
      }
    },
    [decision, items, pending, sourceScopeKey, tagID],
  );

  const moveActive = useCallback(
    (offset: number, showPreview = false) => {
      if (!items.length) return;
      const currentIndex = showPreview ? previewIndex : activeIndex;
      const start = currentIndex >= 0 ? currentIndex : 0;
      const nextIndex = Math.min(Math.max(start + offset, 0), items.length - 1);
      const nextItem = items[nextIndex];
      const nextItemKey = nextItem ? reviewItemKey(nextItem) : null;
      setActiveItemKey(nextItemKey);
      if (showPreview) setPreviewItemKey(nextItemKey);
    },
    [activeIndex, items, previewIndex],
  );

  const deferAsset = useCallback(
    (itemKey: string | null, showPreview = false) => {
      if (!items.length) return;
      const currentIndex = itemKey
        ? items.findIndex((item) => reviewItemKey(item) === itemKey)
        : activeIndex;
      const nextIndex = currentIndex >= 0 ? (currentIndex + 1) % items.length : 0;
      const nextItem = items[nextIndex];
      const nextItemKey = nextItem ? reviewItemKey(nextItem) : null;
      setActiveItemKey(nextItemKey);
      if (showPreview) setPreviewItemKey(nextItemKey);
      setRetryDecision(null);
      setMessage('稍后处理：本项仍待审核，未提交接受或拒绝。');
    },
    [activeIndex, items],
  );

  useEffect(() => {
    if (!items.length || hasFocusedGrid.current) return;
    hasFocusedGrid.current = true;
    gridRef.current?.focus({ preventScroll: true });
  }, [items.length]);

  useEffect(() => {
    function handleShortcut(event: KeyboardEvent) {
      if (queueLoading || previewItemKey) return;
      const target = event.target as HTMLElement | null;
      if (target?.matches('input, select, textarea, button, a')) return;
      const key = event.key.toLowerCase();
      const current =
        items.find((item) => reviewItemKey(item) === resolvedActiveItemKey) ?? items[0] ?? null;
      const currentItemKey = current ? reviewItemKey(current) : null;
      const currentIDs = selected.size ? [...selected] : current ? [current.assetID] : [];
      if ((event.metaKey || event.ctrlKey) && key === 'a') {
        if (pending) return;
        setSelected(new Set(items.map((item) => item.assetID)));
      } else if (key === 'p') {
        void apply(currentIDs, 'accept', currentItemKey);
      } else if (key === 'x') {
        void apply(currentIDs, 'reject', currentItemKey);
      } else if (key === 'u') deferAsset(currentItemKey);
      else if (event.key === 'ArrowLeft' || event.key === 'ArrowUp') moveActive(-1);
      else if (event.key === 'ArrowRight' || event.key === 'ArrowDown') moveActive(1);
      else if ((event.key === ' ' || event.key === 'Enter') && current) {
        setPreviewItemKey(reviewItemKey(current));
      } else return;
      event.preventDefault();
    }
    window.addEventListener('keydown', handleShortcut);
    return () => window.removeEventListener('keydown', handleShortcut);
  }, [
    apply,
    deferAsset,
    items,
    moveActive,
    pending,
    previewItemKey,
    queueLoading,
    resolvedActiveItemKey,
    selected,
    setSelected,
  ]);

  if (queueLoading)
    return (
      <div className="workspace-state" role="status">
        正在载入审查队列…
      </div>
    );
  if (queue.isError && queue.data === undefined) {
    return (
      <div className="workspace-state workspace-state-error" role="alert">
        <strong>无法载入审查队列</strong>
        <p>{errorMessage(queue.error)}</p>
        <button className="button" onClick={() => void reconcileReviewQueue()} type="button">
          重试
        </button>
      </div>
    );
  }

  const emptyState = reviewQueueEmptyState({
    queueRefresh: queue.isError ? 'failed' : refreshingScope ? 'loading' : 'idle',
    overviewRead: overview.isFetching || overview.isPending || overview.isPlaceholderData
      ? 'loading'
      : overview.isError ? 'failed' : 'ready',
    tag: tagOverview,
    hasNextPage: queue.hasNextPage,
  });
  const updateView = (key: 'density' | 'aspect', value: string | null) => {
    const next = new URLSearchParams(viewParameters);
    if (value === null) next.delete(key);
    else next.set(key, value);
    setViewParameters(next, { replace: true });
  };
  return (
    <section
      className="domain-workspace review-queue-workspace"
      aria-labelledby="review-queue-title"
    >
      <header className="domain-heading">
        <div>
          <Link className="back-link" to={overviewHref(search)}>
            <ChevronLeft aria-hidden="true" size={15} /> 审查概览
          </Link>
          <h2 id="review-queue-title">
            {tagOverview ? `${tagOverview.displayName} · 审查队列` : '审查队列'}
          </h2>
          <p>
            <kbd>Space</kbd> 单图 · <kbd>P</kbd> 属于 · <kbd>X</kbd> 不属于 · <kbd>U</kbd> 稍后
          </p>
          {tagOverview ? <p>{reviewTaskStatusText(tagOverview)}</p> : null}
        </div>
        <div className="review-heading-actions">
          {sourceScope}
          <div className="review-view-summary">
            <span>
              {tagOverview
                ? `${tagOverview.pendingSuggestionCount.toLocaleString('zh-CN')} 条待审 · `
                : ''}
              {items.length.toLocaleString('zh-CN')} 行已载入
            </span>
            <div className="review-view-controls" role="group" aria-label="待审查网格显示">
              <label className="review-density-control">
                <Grid3X3 aria-hidden="true" size={15} />
                <span className="visually-hidden">缩略图大小</span>
                <select
                  aria-label="缩略图大小"
                  onChange={(event) =>
                    updateView('density', event.target.value === '3' ? null : event.target.value)
                  }
                  value={String(density)}
                >
                  {reviewDensityOptions.map((option) => (
                    <option key={option.value} value={option.value}>
                      {option.label}
                    </option>
                  ))}
                </select>
              </label>
              <button
                aria-label={`缩略图比例：${aspect === 'original' ? '原比例' : '正方形'}`}
                aria-pressed={aspect === 'original'}
                className="review-aspect-control"
                onClick={() => updateView('aspect', aspect === 'original' ? null : 'original')}
                title={
                  aspect === 'original'
                    ? '优先显示已手动缓存的原比例缩略图；未缓存项保持正方形'
                    : '全部使用正方形缩略图'
                }
                type="button"
              >
                <Ratio aria-hidden="true" size={15} />
                <span>{aspect === 'original' ? '原比例' : '正方形'}</span>
              </button>
            </div>
          </div>
        </div>
      </header>

      {queue.isError ? (
        <div className="workspace-state workspace-state-error" role="alert">
          <strong>审查队列刷新失败</strong>
          <p>{errorMessage(queue.error)}</p>
          <p>保留上次载入的页面；重新读取前不能提交决定。</p>
          <button className="button" onClick={() => void reconcileReviewQueue()} type="button">
            重试刷新
          </button>
        </div>
      ) : refreshingScope ? (
        <p className="review-scope-refresh" role="status">
          正在刷新待审队列…
        </p>
      ) : null}

      {items.length ? (
        <div
          aria-label="待审查照片"
          className="review-queue-grid"
          data-aspect={aspect}
          data-density={density}
          ref={gridRef}
          role="list"
          tabIndex={0}
        >
          {items.map((item) => {
            const title = item.fileName ?? `照片 ${item.assetID.slice(0, 8)}`;
            const checked = selected.has(item.assetID);
            const revision = item.contentRevision ?? 0;
            const itemKey = reviewItemKey(item);
            return (
              <article
                aria-current={resolvedActiveItemKey === itemKey ? 'true' : undefined}
                className="review-card"
                key={itemKey}
                onClick={(event) => {
                  if ((event.target as Element).closest('button, input, label, a')) return;
                  setActiveItemKey(itemKey);
                }}
                onDoubleClick={(event) => {
                  if ((event.target as Element).closest('button, input, label, a')) return;
                  setActiveItemKey(itemKey);
                  setPreviewItemKey(itemKey);
                }}
                role="listitem"
              >
                <label className="review-select">
                  <input
                    checked={checked}
                    disabled={pending}
                    onChange={() =>
                      setSelected((current) => {
                        const next = new Set(current);
                        if (next.has(item.assetID)) next.delete(item.assetID);
                        else next.add(item.assetID);
                        return next;
                      })
                    }
                    type="checkbox"
                  />
                  <span className="visually-hidden">选择 {title}</span>
                </label>
                <img
                  alt=""
                  src={`/v1/assets/${encodeURIComponent(item.assetID)}/thumbnail?w=560&revision=${String(revision)}${aspect === 'original' ? '&aspect=original' : ''}`}
                />
                <div className="review-card-copy">
                  <strong>{title}</strong>
                  <span>
                    {reviewOriginLabels[item.suggestionOrigin]}
                    {formatSuggestionScore(item.score)}
                  </span>
                </div>
                <div className="review-card-actions">
                  <button
                    aria-label={`接受 ${title}`}
                    className="icon-button decision-accept"
                    disabled={pending}
                    onClick={() => void apply([item.assetID], 'accept', itemKey)}
                    type="button"
                  >
                    <Check aria-hidden="true" size={16} />
                  </button>
                  <button
                    aria-label={`拒绝 ${title}`}
                    className="icon-button decision-reject"
                    disabled={pending}
                    onClick={() => void apply([item.assetID], 'reject', itemKey)}
                    type="button"
                  >
                    <X aria-hidden="true" size={16} />
                  </button>
                  <button
                    aria-label={`稍后处理 ${title}`}
                    className="icon-button"
                    disabled={pending}
                    onClick={() => deferAsset(itemKey)}
                    type="button"
                  >
                    <SkipForward aria-hidden="true" size={15} />
                  </button>
                </div>
              </article>
            );
          })}
        </div>
      ) : (
        <div className="workspace-state" role={emptyState.kind === 'error' ? 'alert' : 'status'}>
          {emptyState.kind === 'empty' ? (
            <Check aria-hidden="true" size={26} />
          ) : (
            <ScanSearch aria-hidden="true" size={26} />
          )}
          <strong>{emptyState.title}</strong>
          <p>{emptyState.hint}</p>
          {emptyState.kind === 'error' ? (
            <button className="button" onClick={() => void overview.refetch()} type="button">
              重试读取概览
            </button>
          ) : null}
        </div>
      )}

      {queue.hasNextPage ? (
        <button
          className="button load-more-button"
          disabled={queue.isFetchingNextPage || queue.isError}
          onClick={() => void queue.fetchNextPage()}
          type="button"
        >
          {queue.isFetchingNextPage ? '正在载入…' : '载入更多'}
        </button>
      ) : null}

      {selected.size ? (
        <section className="selection-bar" aria-label="审查批量操作">
          <strong>已选择 {selected.size.toLocaleString('zh-CN')} 项</strong>
          <button
            className="button"
            disabled={pending}
            onClick={() => void apply([...selected], 'accept')}
            type="button"
          >
            <Check aria-hidden="true" size={15} /> 接受
          </button>
          <button
            className="button"
            disabled={pending}
            onClick={() => void apply([...selected], 'reject')}
            type="button"
          >
            <X aria-hidden="true" size={15} /> 拒绝
          </button>
          <button className="button" onClick={() => setSelected(new Set())} type="button">
            取消选择
          </button>
        </section>
      ) : null}

      {message ? (
        <div className="action-toast" role="status">
          <span>{message}</span>
          {retryDecision ? (
            <button
              className="button"
              disabled={pending}
              onClick={() => void apply(retryDecision.assetIDs, retryDecision.action)}
              type="button"
            >
              <RotateCcw aria-hidden="true" size={14} /> 重试同一决定
            </button>
          ) : null}
          {undoID && !retryDecision ? (
            <button
              className="button"
              disabled={pending}
              onClick={() => undo.mutate(undoID)}
              type="button"
            >
              <RotateCcw aria-hidden="true" size={14} /> 撤销
            </button>
          ) : null}
          <button
            aria-label="关闭消息"
            className="icon-button"
            onClick={() => {
              setMessage('');
              setRetryDecision(null);
            }}
            type="button"
          >
            ×
          </button>
        </div>
      ) : null}

      {previewItem ? (
        <ReviewSinglePhotoDialog
          mediaKind={mediaKind}
          canMoveNext={previewIndex < items.length - 1}
          canMovePrevious={previewIndex > 0}
          item={previewItem}
          message={message}
          onClose={() => setPreviewItemKey(null)}
          onDecision={(action) =>
            void apply([previewItem.assetID], action, reviewItemKey(previewItem), true)
          }
          onDefer={() => deferAsset(reviewItemKey(previewItem), true)}
          onMove={(offset) => moveActive(offset, true)}
          pending={pending}
          position={previewIndex + 1}
          total={items.length}
        />
      ) : null}
    </section>
  );
}

export function ReviewRoute() {
  const [parameters, setParameters] = useSearchParams();
  const search = parameters.toString();
  const tagID = parameters.get('tag');
  const mediaKind = parameters.get('mediaKind') === 'video' ? 'video' : 'image';
  const sourceIDs = useMemo(() => reviewSourceIDs(new URLSearchParams(search)), [search]);
  const sources = useQuery({
    queryKey: ['sources'],
    queryFn: ({ signal }) => fetchSources(signal),
  });
  const activeSources = useMemo(
    () => (sources.data ?? []).filter((source) => source.state === 'active'),
    [sources.data],
  );

  const changeSourceScope = useCallback(
    (nextSourceIDs: string[] | null) => {
      const next = new URLSearchParams(search);
      next.delete('source');
      next.delete('sourceScope');
      if (nextSourceIDs?.length === 0) next.set('sourceScope', 'none');
      else nextSourceIDs?.forEach((sourceID) => next.append('source', sourceID));
      setParameters(next, { replace: true });
    },
    [search, setParameters],
  );
  const sourceScope = (
    <>
      <label>媒体范围
        <select aria-label="审核媒体范围" value={mediaKind} onChange={(event) => {
          const next = new URLSearchParams(search);
          next.set('mediaKind', event.target.value);
          setParameters(next, { replace: true });
        }}>
          <option value="image">照片</option>
          <option value="video">视频</option>
        </select>
      </label>
    <ReviewSourceScope
      isError={sources.isError}
      isPending={sources.isPending}
      onChange={changeSourceScope}
      sourceIDs={sourceIDs}
      sources={activeSources}
    />
    </>
  );

  return tagID ? (
    <ReviewQueue
      key={`${mediaKind}:${tagID}:${scopeKey(sourceIDs)}`}
      availableSourceIDs={activeSources.map((source) => source.id)}
      search={search}
      sourceIDs={sourceIDs}
      sourceScope={sourceScope}
      tagID={tagID}
    />
  ) : (
    <ReviewOverview
      key={mediaKind}
      availableSourceIDs={activeSources.map((source) => source.id)}
      search={search}
      sourceIDs={sourceIDs}
      sourceScope={sourceScope}
    />
  );
}
