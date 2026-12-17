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
  presentReviewItems,
  reviewEmptyDescription,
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
  const [tagSearch, setTagSearch] = useState('');
  const [pendingOnly, setPendingOnly] = useState(false);
  const [filteredCollapsed, setFilteredCollapsed] = useScopedSet(
    `${tagSearch}:${String(pendingOnly)}`,
  );
  const [showModels, setShowModels] = useState(true);
  const [expandedTags, setExpandedTags] = useState(new Set<string>());
  const toggleTag = (id: string) =>
    setExpandedTags((current) => {
      const next = new Set(current);
      if (next.has(id)) next.delete(id);
      else next.add(id);
      return next;
    });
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
  const filteredGroupTags = groupedTags
    .map(({ group, tags: groupTags }) => ({
      group,
      tags: groupTags.filter(
        (tag) =>
          (!pendingOnly || tag.pendingSuggestionCount > 0) &&
          tag.displayName.toLocaleLowerCase().includes(tagSearch.trim().toLocaleLowerCase()),
      ),
    }))
    .filter(({ tags: groupTags }) => groupTags.length > 0);
  const { collapsedGroups, toggleGroup } = useCollapsedTagGroups();
  const groupToggleRefs = useRef(new Map<string, HTMLButtonElement>());
  const moveGroupFocus = (groupID: string, event: React.KeyboardEvent<HTMLButtonElement>) => {
    const currentIndex = filteredGroupTags.findIndex(({ group }) => group.id === groupID);
    if (currentIndex < 0) return;
    let nextIndex: number | null = null;
    if (event.key === 'ArrowDown' || event.key === 'ArrowRight') {
      nextIndex = Math.min(currentIndex + 1, filteredGroupTags.length - 1);
    } else if (event.key === 'ArrowUp' || event.key === 'ArrowLeft') {
      nextIndex = Math.max(currentIndex - 1, 0);
    } else if (event.key === 'Home') nextIndex = 0;
    else if (event.key === 'End') nextIndex = filteredGroupTags.length - 1;
    if (nextIndex === null) return;
    event.preventDefault();
    const nextGroup = filteredGroupTags[nextIndex];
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

      <div className="review-overview-tools">
        <input
          aria-label="搜索标签"
          placeholder="搜索标签"
          type="search"
          value={tagSearch}
          onChange={(event) => setTagSearch(event.target.value)}
        />
        <label>
          <input
            type="checkbox"
            checked={pendingOnly}
            onChange={(event) => setPendingOnly(event.target.checked)}
          />
          仅有待审
        </label>
        {supportsLibrarySuggestions ? (
          <button
            className="button"
            type="button"
            aria-expanded={showModels}
            onClick={() => setShowModels(!showModels)}
          >
            {showModels ? '收起生成中心' : '展开生成中心'}
          </button>
        ) : null}
      </div>
      <div
        className="review-overview-layout"
        data-models={supportsLibrarySuggestions && showModels}
      >
        {supportsLibrarySuggestions && showModels ? (
          <ReviewLocalModelPanel sourceIDs={sourceIDs} />
        ) : null}
        <div className="review-overview-content">
          {filteredGroupTags.length ? (
            <div className="review-tag-groups">
              {groupedTags.map(({ group, tags: allGroupTags }) => {
                const groupTags = allGroupTags.filter(
                  (tag) =>
                    (!pendingOnly || tag.pendingSuggestionCount > 0) &&
                    tag.displayName
                      .toLocaleLowerCase()
                      .includes(tagSearch.trim().toLocaleLowerCase()),
                );
                if (!groupTags.length) return null;
                const collapsed =
                  tagSearch || pendingOnly
                    ? filteredCollapsed.has(group.id)
                    : collapsedGroups.has(group.id);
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
                      onClick={() => {
                        if (tagSearch || pendingOnly)
                          setFilteredCollapsed((current) => {
                            const next = new Set(current);
                            if (next.has(group.id)) next.delete(group.id);
                            else next.add(group.id);
                            return next;
                          });
                        else toggleGroup(group.id);
                      }}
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
                        <article
                          className="review-tag-card"
                          key={tag.id}
                          onClick={(event) => {
                            if (
                              !(event.target as HTMLElement).closest(
                                'button, a, input, select, textarea, label, details, fieldset',
                              )
                            )
                              toggleTag(tag.id);
                          }}
                        >
                          <button
                            className="review-tag-summary"
                            type="button"
                            aria-expanded={expandedTags.has(tag.id)}
                            aria-controls={`review-thresholds-${tag.id}`}
                            onClick={() => toggleTag(tag.id)}
                          >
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
                            <span className="review-tag-expand">
                              {expandedTags.has(tag.id) ? '收起门槛' : '调整门槛与生成'}
                              <ChevronDown aria-hidden="true" size={18} />
                            </span>
                          </button>
                          <ReviewTagControls
                            mediaKind={mediaKind}
                            expanded={expandedTags.has(tag.id)}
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
              <strong>{tagSearch || pendingOnly ? '没有匹配标签' : '还没有审查标签'}</strong>
              <p>
                {tagSearch || pendingOnly
                  ? '调整搜索词或关闭“仅有待审”。'
                  : '先在标签库建立样本或运行建议任务。'}
              </p>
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
    return (
      status === 0 ||
      status === 408 ||
      (status >= 500 && status < 600) ||
      (status >= 200 && status < 300)
    );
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
  const unconfirmedDecisions = useRef(
    new Map<string, { operationID: string; assetIDs: string[] }>(),
  );
  const [groupPhotos, setGroupPhotos] = useState(true);
  const operationLock = useRef(false);
  const undoContext = useRef<{
    assetIDs: string[];
    selected: Set<string>;
    activeKey: string | null;
    previewKey: string | null;
  } | null>(null);
  const [activeItemKey, setActiveItemKey] = useState<string | null>(null);
  const [previewItemKey, setPreviewItemKey] = useState<string | null>(null);
  const overview = useQuery({
    queryKey: ['review-overview', sourceScopeKey],
    queryFn: ({ signal }) => fetchReviewOverview(sourceIDs, signal, mediaKind),
  });
  const queue = useInfiniteQuery({
    queryKey: ['review-queue', tagID, sourceScopeKey],
    queryFn: ({ pageParam, signal }) =>
      fetchReviewQueue(tagID, sourceIDs, pageParam, signal, mediaKind),
    initialPageParam: null as string | null,
    getNextPageParam: (page) => page.nextCursor ?? undefined,
  });
  const rawItems = useMemo(
    () =>
      (queue.data?.pages.flatMap((page) => page.items) ?? []).filter(
        (item) => !dismissed.has(item.assetID.toLowerCase()),
      ),
    [dismissed, queue.data],
  );
  const evidence = useMemo(() => {
    const byAsset = new Map<string, typeof rawItems>();
    for (const item of presentReviewItems(rawItems, false)) {
      const id = item.assetID.toLowerCase();
      const rows = byAsset.get(id) ?? [];
      rows.push(item);
      byAsset.set(id, rows);
    }
    return byAsset;
  }, [rawItems]);
  const items = useMemo(() => presentReviewItems(rawItems, groupPhotos), [rawItems, groupPhotos]);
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
  const tagOverview =
    overview.isSuccess && !overview.isPlaceholderData
      ? overview.data.tags.find((tag) => tag.id === tagID)
      : undefined;
  const queueLoading = queue.isPending || queue.isPlaceholderData;
  const refreshFailed = queue.isError && !queue.isFetchNextPageError;
  const refreshingScope = queue.isFetching && !queue.isFetchingNextPage;
  async function reconcileReviewQueue() {
    void queryClient.invalidateQueries({ queryKey: ['review-overview'] });
    const updated = await queue.refetch();
    if (updated.isSuccess) setDismissed(new Set());
    return updated.isSuccess ? updated.data.pages : null;
  }

  const decision = useMutation({
    mutationFn: async (
      intent: ReviewDecisionIntent & {
        key: string;
        operationID: string;
        retry: boolean;
      },
    ) => {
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
          setMessage(
            `已${variables.action === 'accept' ? '确认' : '标记不属于'} ${String(applied)} 张“${tagOverview?.displayName ?? '当前标签'}”照片。`,
          );
          void queryClient.invalidateQueries({ queryKey: ['review-overview'] });
        }
        return;
      }

      // The receipt gives a count, not an asset list. The latest server queue
      // decides which items remain; don't locally hide or advance past them.
      setUndoID(applied > 0 && applied < requested ? response.undoID : null);
      if (applied > requested)
        setRetryDecision({ assetIDs: variables.assetIDs, action: variables.action });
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
      const context = undoContext.current;
      setUndoID((current) => (current === id ? null : current));
      undoContext.current = null;
      setSelected(new Set());
      const result =
        response.restoredAssetCount > 0
          ? `已撤销 ${String(response.restoredAssetCount)} 张照片的审核。`
          : 'Mac 未确认恢复任何一项建议。';
      setMessage(result);
      const pages = await reconcileReviewQueue();
      if (!pages || !context || !response.restoredAssetCount) return;
      const validRows = presentReviewItems(
        pages.flatMap((page) => page.items),
        groupPhotos,
      );
      const validIDs = new Set(validRows.map((item) => item.assetID.toLowerCase()));
      setSelected(new Set([...context.selected].filter((id) => validIDs.has(id.toLowerCase()))));
      const restoredKey = validRows.some((item) => reviewItemKey(item) === context.activeKey)
        ? context.activeKey
        : null;
      setActiveItemKey(restoredKey);
      setPreviewItemKey(context.previewKey ? restoredKey : null);
      if (!context.assetIDs.every((id) => validIDs.has(id))) {
        setMessage('已撤销人工决定，建议已更新，部分照片可能不再出现。');
      }
      if (restoredKey)
        requestAnimationFrame(() =>
          gridRef.current
            ?.querySelector<HTMLElement>(`[data-review-key="${restoredKey}"]`)
            ?.scrollIntoView({ block: 'nearest' }),
        );
    },
    onError: async (error, id) => {
      const terminal = error instanceof APIError && (error.status === 409 || error.status === 404);
      if (!terminal) {
        setMessage(errorMessage(error));
        return;
      }
      setUndoID((current) => (current === id ? null : current));
      undoContext.current = null;
      setSelected(new Set());
      const result =
        error.status === 409 ? `未撤销：${errorMessage(error)}` : '未撤销：这次撤销已过期。';
      setMessage(result);
      const updated = await reconcileReviewQueue();
      if (updated) setMessage(`${result}已重新读取当前队列。`);
    },
  });

  const pending =
    decision.isPending || undo.isPending || queueLoading || queue.isFetching || refreshFailed;

  const performUndo = () => {
    if (!undoID || retryDecision || pending || operationLock.current) return;
    operationLock.current = true;
    undo.mutate(undoID, {
      onSettled: () => {
        operationLock.current = false;
        if (!previewItemKey) gridRef.current?.focus({ preventScroll: true });
      },
    });
  };

  const apply = useCallback(
    async (
      assetIDs: string[],
      action: ReviewDecisionAction,
      continueFromItemKey: string | null = null,
      keepPreviewOpen = false,
    ) => {
      if (pending || operationLock.current || !assetIDs.length) return;
      const uniqueAssetIDs = [...new Set(assetIDs.map((id) => id.toLowerCase()))].sort();
      const requestedIDs = new Set(uniqueAssetIDs);
      const currentIndex = continueFromItemKey
        ? items.findIndex((item) => reviewItemKey(item) === continueFromItemKey)
        : -1;
      const remaining = items.filter((item) => !requestedIDs.has(item.assetID.toLowerCase()));
      const continuation =
        currentIndex >= 0
          ? (items
              .slice(currentIndex + 1)
              .find((item) => !requestedIDs.has(item.assetID.toLowerCase())) ??
            items
              .slice(0, currentIndex)
              .find((item) => !requestedIDs.has(item.assetID.toLowerCase())) ??
            null)
          : null;
      const key = JSON.stringify([tagID, sourceScopeKey, uniqueAssetIDs, action]);
      const previousID = unconfirmedDecisions.current.get(key)?.operationID;
      const operationID = previousID ?? crypto.randomUUID();
      const retry = previousID !== undefined;
      unconfirmedDecisions.current.set(key, { operationID, assetIDs: uniqueAssetIDs });
      operationLock.current = true;
      setRetryDecision(null);
      setMessage('');
      try {
        const context = {
          assetIDs: uniqueAssetIDs,
          selected: new Set(selected),
          activeKey: continueFromItemKey ?? resolvedActiveItemKey,
          previewKey: keepPreviewOpen ? continueFromItemKey : null,
        };
        const response = await decision.mutateAsync({
          assetIDs: uniqueAssetIDs,
          action,
          key,
          operationID,
          retry,
        });
        const confirmed =
          !retry && !response.replayed && response.appliedAssetCount === uniqueAssetIDs.length;
        undoContext.current = confirmed && response.undoID ? context : null;
        if (!confirmed) return;
        let nextItem = continuation ?? remaining[0] ?? null;
        if (!nextItem && queue.hasNextPage) {
          const response = await queue.fetchNextPage();
          if (response.isError) setMessage('审核已保存，后续建议载入失败，请重试。');
          const loaded = presentReviewItems(
            (response.data?.pages.flatMap((page) => page.items) ?? []).filter(
              (item) =>
                !dismissed.has(item.assetID.toLowerCase()) &&
                !requestedIDs.has(item.assetID.toLowerCase()),
            ),
            groupPhotos,
          );
          nextItem = loaded[0] ?? null;
        }
        const nextItemKey = nextItem ? reviewItemKey(nextItem) : null;
        setActiveItemKey(nextItemKey);
        if (keepPreviewOpen) setPreviewItemKey(nextItemKey);
        else gridRef.current?.focus({ preventScroll: true });
      } catch (error) {
        if (unconfirmedDecisions.current.get(key)?.operationID === operationID) {
          setRetryDecision({ assetIDs: uniqueAssetIDs, action });
          const verb = action === 'accept' ? '接受' : action === 'reject' ? '拒绝' : '清除';
          setMessage(
            `Mac 未确认“${verb} ${String(uniqueAssetIDs.length)} 项”的结果（${errorMessage(error)}）。重试将沿用原请求编号。`,
          );
        } else {
          setMessage(errorMessage(error));
        }
      } finally {
        operationLock.current = false;
      }
    },
    [
      decision,
      dismissed,
      groupPhotos,
      items,
      pending,
      queue,
      resolvedActiveItemKey,
      selected,
      sourceScopeKey,
      tagID,
    ],
  );

  const moveActive = useCallback(
    async (offset: number, showPreview = false) => {
      if (!items.length || operationLock.current) return;
      const currentIndex = showPreview ? previewIndex : activeIndex;
      const start = currentIndex >= 0 ? currentIndex : 0;
      let candidates = items;
      if (start + offset >= candidates.length && queue.hasNextPage) {
        operationLock.current = true;
        try {
          const result = await queue.fetchNextPage();
          if (result.isError) {
            setMessage('后续建议载入失败，请重试。');
            return;
          }
          candidates = presentReviewItems(
            (result.data?.pages.flatMap((page) => page.items) ?? []).filter(
              (item) => !dismissed.has(item.assetID.toLowerCase()),
            ),
            groupPhotos,
          );
        } finally {
          operationLock.current = false;
        }
      }
      const nextIndex = Math.min(Math.max(start + offset, 0), candidates.length - 1);
      const nextItem = candidates[nextIndex];
      const nextKey = nextItem ? reviewItemKey(nextItem) : null;
      setActiveItemKey(nextKey);
      if (showPreview) setPreviewItemKey(nextKey);
      requestAnimationFrame(() =>
        gridRef.current
          ?.querySelector<HTMLElement>(`[data-review-key="${nextKey ?? ''}"]`)
          ?.scrollIntoView({ block: 'nearest' }),
      );
    },
    [activeIndex, dismissed, groupPhotos, items, previewIndex, queue],
  );

  const deferAsset = useCallback(
    async (itemKey: string | null, showPreview = false) => {
      if (!items.length || operationLock.current) return;
      const currentIndex =
        selected.size > 1 && !showPreview
          ? items.reduce((last, item, index) => (selected.has(item.assetID) ? index : last), -1)
          : itemKey
            ? items.findIndex((item) => reviewItemKey(item) === itemKey)
            : activeIndex;
      let candidates = items;
      if (currentIndex >= items.length - 1 && queue.hasNextPage) {
        operationLock.current = true;
        try {
          let nextCursor = queue.data?.pages.at(-1)?.nextCursor;
          do {
            const previousCursor = nextCursor;
            const result = await queue.fetchNextPage();
            if (result.isError) {
              setMessage('后续建议载入失败，请重试。');
              return;
            }
            candidates = presentReviewItems(
              (result.data?.pages.flatMap((page) => page.items) ?? []).filter(
                (item) => !dismissed.has(item.assetID.toLowerCase()),
              ),
              groupPhotos,
            );
            nextCursor = result.data?.pages.at(-1)?.nextCursor;
            if (nextCursor && nextCursor === previousCursor) {
              setMessage('后续分页未前进，请重试载入。');
              return;
            }
          } while (currentIndex >= candidates.length - 1 && nextCursor);
        } finally {
          operationLock.current = false;
        }
      }
      const next = candidates[currentIndex + 1] ?? candidates[0];
      const nextKey = next ? reviewItemKey(next) : null;
      setRetryDecision(null);
      setSelected(new Set());
      setActiveItemKey(nextKey);
      if (showPreview) setPreviewItemKey(nextKey);
      setMessage('已跳过，未记录标签决定。');
    },
    [activeIndex, dismissed, groupPhotos, items, queue, selected, setSelected],
  );

  useEffect(() => {
    if (!items.length || hasFocusedGrid.current) return;
    hasFocusedGrid.current = true;
    gridRef.current?.focus({ preventScroll: true });
  }, [items.length]);

  useEffect(() => {
    function handleShortcut(event: KeyboardEvent) {
      if (previewItemKey || operationLock.current || pending) return;
      const target = event.target as HTMLElement | null;
      if (
        !target ||
        !gridRef.current?.contains(target) ||
        target.closest('input, select, textarea, button, a, summary, [contenteditable=true]')
      )
        return;
      const key = event.key.toLowerCase();
      const current =
        items.find((item) => reviewItemKey(item) === resolvedActiveItemKey) ?? items[0] ?? null;
      const currentItemKey = current ? reviewItemKey(current) : null;
      const currentIDs = selected.size ? [...selected] : current ? [current.assetID] : [];
      if ((event.metaKey || event.ctrlKey) && key === 'a') {
        setSelected(new Set(items.map((item) => item.assetID)));
      } else if (event.metaKey || event.ctrlKey || event.altKey || event.repeat) return;
      else if (key === 'p') {
        void apply(currentIDs, 'accept', currentItemKey);
      } else if (key === 'x') {
        void apply(currentIDs, 'reject', currentItemKey);
      } else if (key === 'u') void deferAsset(currentItemKey);
      else if (event.key.startsWith('Arrow')) {
        const columns = getComputedStyle(gridRef.current).gridTemplateColumns.split(' ').length;
        void moveActive(
          event.key === 'ArrowUp'
            ? -columns
            : event.key === 'ArrowDown'
              ? columns
              : event.key === 'ArrowLeft'
                ? -1
                : 1,
        );
      } else if ((event.key === ' ' || event.key === 'Enter') && current) {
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
    queueRefresh: refreshFailed ? 'failed' : refreshingScope ? 'loading' : 'idle',
    overviewRead:
      overview.isFetching || overview.isPending || overview.isPlaceholderData
        ? 'loading'
        : overview.isError
          ? 'failed'
          : 'ready',
    tag: tagOverview,
    hasNextPage: queue.hasNextPage,
  });
  const currentActionIDs = selected.size
    ? [...selected]
    : items[activeIndex]
      ? [items[activeIndex].assetID]
      : [];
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
            <kbd>Space</kbd> 单图 · <kbd>P</kbd> 属于 · <kbd>X</kbd> 不属于 · <kbd>U</kbd> 跳过
          </p>
          {tagOverview ? <p>{reviewTaskStatusText(tagOverview)}</p> : null}
        </div>
        <div className="review-heading-actions">
          {sourceScope}
          <label>
            查看方式{' '}
            <select
              aria-label="查看方式"
              disabled={pending}
              value={groupPhotos ? 'photos' : 'models'}
              onChange={(event) => {
                const grouped = event.target.value === 'photos';
                const currentAsset = items[activeIndex]?.assetID;
                setGroupPhotos(grouped);
                const representative = presentReviewItems(rawItems, grouped).find(
                  (item) => item.assetID === currentAsset,
                );
                if (representative) setActiveItemKey(reviewItemKey(representative));
              }}
            >
              <option value="photos">按照片</option>
              <option value="models">按模型</option>
            </select>
          </label>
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

      {refreshFailed ? (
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
            const models = evidence.get(item.assetID.toLowerCase()) ?? [];
            const checked = selected.has(item.assetID);
            const revision = item.contentRevision ?? 0;
            const itemKey = reviewItemKey(item);
            return (
              <article
                aria-current={resolvedActiveItemKey === itemKey ? 'true' : undefined}
                className="review-card"
                key={itemKey}
                data-review-key={itemKey}
                onClick={(event) => {
                  if ((event.target as Element).closest('button, input, label, a')) return;
                  setActiveItemKey(itemKey);
                  gridRef.current?.focus({ preventScroll: true });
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
                {groupPhotos && models.length > 1 ? (
                  <details
                    className="review-model-evidence"
                    onClick={(event) => event.stopPropagation()}
                  >
                    <summary>{models.length} 个模型建议</summary>
                    {models.map((row) => (
                      <p key={reviewItemKey(row)}>
                        {reviewOriginLabels[row.suggestionOrigin]}
                        {formatSuggestionScore(row.score)}
                      </p>
                    ))}
                    <p>
                      仅展示已载入建议；分数不可跨模型比较。审核作用于当前标签下此照片的全部建议。
                    </p>
                  </details>
                ) : null}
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
                    aria-label={`跳过 ${title}`}
                    className="icon-button"
                    disabled={pending}
                    onClick={() => void deferAsset(itemKey)}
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
          <strong>{sourceIDs?.length === 0 ? '尚未选择来源' : emptyState.title}</strong>
          <p>
            {sourceIDs?.length === 0 || emptyState.kind === 'empty'
              ? reviewEmptyDescription(tagOverview ?? null, sourceIDs)
              : emptyState.hint}
          </p>
          {emptyState.kind === 'error' ? (
            <button className="button" onClick={() => void overview.refetch()} type="button">
              重试读取概览
            </button>
          ) : null}
          <Link className="button" to={overviewHref(search)}>
            返回建议总览
          </Link>
        </div>
      )}
      {queue.isFetchNextPageError ? (
        <div role="alert">后续建议载入失败，已载入内容仍可审核。请点击载入更多重试。</div>
      ) : null}

      {queue.hasNextPage ? (
        <button
          className="button load-more-button"
          disabled={pending}
          onClick={() => void queue.fetchNextPage()}
          type="button"
        >
          {queue.isFetchingNextPage ? '正在载入…' : '载入更多'}
        </button>
      ) : null}

      <section className="selection-bar review-decision-bar" aria-label="审查批量操作">
        <strong>
          {selected.size
            ? `已选择 ${selected.size.toLocaleString('zh-CN')} 项`
            : items.length
              ? '当前照片'
              : '未选择照片'}
        </strong>
        <button
          className="button"
          disabled={pending || !currentActionIDs.length}
          onClick={() => void apply(currentActionIDs, 'accept', resolvedActiveItemKey)}
          type="button"
        >
          <Check aria-hidden="true" size={16} />
          属于 (P)
        </button>
        <button
          className="button"
          disabled={pending || !currentActionIDs.length}
          onClick={() => void apply(currentActionIDs, 'reject', resolvedActiveItemKey)}
          type="button"
        >
          <X aria-hidden="true" size={16} />
          不属于 (X)
        </button>
        <button
          className="button"
          disabled={pending || !currentActionIDs.length}
          onClick={() => void deferAsset(resolvedActiveItemKey)}
          type="button"
        >
          跳过 (U)
        </button>
        {selected.size ? (
          <button className="button" onClick={() => setSelected(new Set())} type="button">
            取消选择
          </button>
        ) : null}
        <button
          className="button"
          disabled={pending || !undoID || !!retryDecision}
          onClick={performUndo}
          type="button"
        >
          <RotateCcw aria-hidden="true" size={14} />
          撤销
        </button>
        <span>
          已载入 {evidence.size} 张 · {rawItems.length} 条建议
          {queue.hasNextPage ? ' · 还有更多' : ''}
        </span>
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
      </section>

      {previewItem ? (
        <ReviewSinglePhotoDialog
          mediaKind={mediaKind}
          canMoveNext={previewIndex < items.length - 1 || queue.hasNextPage}
          canMovePrevious={previewIndex > 0}
          item={previewItem}
          message={message}
          onClose={() => setPreviewItemKey(null)}
          onDecision={(action) =>
            void apply([previewItem.assetID], action, reviewItemKey(previewItem), true)
          }
          onDefer={() => void deferAsset(reviewItemKey(previewItem), true)}
          onMove={(offset) => void moveActive(offset, true)}
          onUndo={performUndo}
          canUndo={Boolean(undoID) && !retryDecision}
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
      <label>
        媒体范围
        <select
          aria-label="审核媒体范围"
          value={mediaKind}
          onChange={(event) => {
            const next = new URLSearchParams(search);
            next.set('mediaKind', event.target.value);
            setParameters(next, { replace: true });
          }}
        >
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
