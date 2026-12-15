import { fetchCapabilities } from '@/api/capabilities';
import {
  parseVideoDuration,
  parseVideoOrientation,
  requiresVideoQuery,
} from '@/api/contracts/videoQuery';
import { resolvedMediaKind } from '@/api/contracts/mediaKind';
import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from 'react';

import {
  useInfiniteQuery,
  useMutation,
  useQuery,
  useQueryClient,
  type InfiniteData,
} from '@tanstack/react-query';
import { Heart, Images, MapPin, RotateCcw } from 'lucide-react';
import { useLocation, useNavigate, useParams, useSearchParams } from 'react-router-dom';

import {
  fetchAssetPage,
  fetchSourceFolders,
  fetchSources,
  mutateFavorites,
  retryFavoriteSync,
} from '@/api/assets';
import type {
  AssetAvailability,
  AssetDetail,
  AssetPage,
  AssetSort,
  AssetSummary,
} from '@/api/contracts/asset';
import type { WorldMapSelectionQuery } from '@/api/contracts/map';
import type { TagDecisionAction } from '@/api/contracts/tag';
import { errorMessage } from '@/api/errors';
import {
  applyTagDecision,
  createTagAndApply,
  fetchTagGroups,
  fetchTags,
  fetchTagSelection,
} from '@/api/tags';
import { prepareEmbeddings } from '@/api/training';
import { submitSlimmingRemoval } from '@/api/slimming';
import { useWorkspaceInspector } from '@/app/WorkspaceInspectorContext';

import { AssetViewer } from './AssetViewer';
import { ActionToast } from './ActionToast';
import { AssetDeletionDialog } from './AssetDeletionDialog';
import { GalleryToolbar, type GalleryFilters } from './GalleryToolbar';
import { GallerySelectionInspector } from './GallerySelectionInspector';
import {
  galleryTagDecisionScopeKey,
  galleryTagReceiptFeedback,
  isGalleryTagDecisionRetryable,
  nextGalleryTagUndoID,
  type FrozenGalleryTagDecision,
  type GalleryTagDecisionResult,
} from './galleryTagSubmission';
import { restoreGalleryViewerFocus } from './galleryViewerFocus';
import { SelectionBar } from './SelectionBar';
import { useGalleryTagUndo } from './useGalleryTagUndo';
import { useThumbnailRecovery } from './useThumbnailRecovery';
import { VirtualAssetGrid } from './VirtualAssetGrid';
import {
  freezeSelectionDeletion,
  isCurrentSelectionDeletion,
  type FrozenSelectionDeletion,
} from './selectionDeletion';

type GalleryLocationState = {
  fromGallery?: boolean;
  favoritesOnly?: boolean;
  fromMap?: boolean;
  mapLabel?: string;
};

let returnFocusAssetID: string | null = null;
const EMPTY_SELECTION = new Set<string>();
const galleryViewCache = new Map<string, { ids: Set<string>; scrollOffset: number }>();

function parseSort(value: string | null): AssetSort {
  if (
    requiresVideoQuery(value as AssetSort) ||
    value === 'oldest' ||
    value === 'embeddedTimeNewest' ||
    value === 'embeddedTimeOldest' ||
    value === 'fileModifiedNewest' ||
    value === 'fileModifiedOldest' ||
    value === 'fileNameAscending'
  )
    return value as AssetSort;
  return 'newest';
}

function parseSourceID(value: string | null): string | null {
  return value &&
    /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(value)
    ? value
    : null;
}

function parseFolderRelativePath(value: string | null): string | null {
  return value === null || value.trim() === '' ? null : value;
}

function parseList(value: string | null): string[] {
  return [
    ...new Set(
      (value ?? '')
        .split(',')
        .map((item) => item.trim())
        .filter(Boolean),
    ),
  ];
}

function parseTagConditions(parameters: URLSearchParams): GalleryFilters['tagConditions'] {
  const accepted = parseList(parameters.get('acceptedTags') ?? parameters.get('tag'));
  const rejected = parseList(parameters.get('rejectedTags'));
  return [
    ...accepted.map((tagID) => ({ tagID, decision: 'accepted' as const })),
    ...rejected
      .filter((tagID) => !accepted.includes(tagID))
      .map((tagID) => ({ tagID, decision: 'rejected' as const })),
  ];
}

function parseAvailabilities(value: string | null): AssetAvailability[] {
  return parseList(value).filter(
    (item): item is AssetAvailability =>
      item === 'available' || item === 'missing' || item === 'unreadable' || item === 'unsupported',
  );
}

function parseWorldMapSelection(parameters: URLSearchParams): WorldMapSelectionQuery | null {
  const cellDegrees = Number(parameters.get('worldMapCellDegrees'));
  const longitudeBucket = Number(parameters.get('worldMapLongitudeBucket'));
  const latitudeBucket = Number(parameters.get('worldMapLatitudeBucket'));
  const maximumAssets = Number(parameters.get('worldMapMaximumAssets'));
  if (
    !Number.isFinite(cellDegrees) ||
    cellDegrees <= 0 ||
    !Number.isInteger(longitudeBucket) ||
    !Number.isInteger(latitudeBucket) ||
    !Number.isInteger(maximumAssets) ||
    maximumAssets <= 0
  )
    return null;
  const boundKeys = ['West', 'South', 'East', 'North'];
  const boundValues = boundKeys.map((key) => Number(parameters.get(`worldMap${key}`)));
  const hasBounds =
    boundKeys.every((key) => parameters.has(`worldMap${key}`)) &&
    boundValues.every(Number.isFinite);
  const [west, south, east, north] = boundValues;
  return {
    mediaScope:
      parameters.get('worldMapMediaScope') === 'videos'
        ? 'videos'
        : parameters.get('worldMapMediaScope') === 'all'
          ? 'all'
          : undefined,
    cellDegrees,
    longitudeBucket,
    latitudeBucket,
    maximumAssets,
    bounds:
      hasBounds &&
      west !== undefined &&
      south !== undefined &&
      east !== undefined &&
      north !== undefined
        ? { west, south, east, north }
        : null,
  };
}

function appendWorldMapSelection(
  parameters: URLSearchParams,
  selection: WorldMapSelectionQuery | null,
) {
  if (!selection) return;
  if (selection.mediaScope) parameters.set('worldMapMediaScope', selection.mediaScope);
  parameters.set('worldMapCellDegrees', String(selection.cellDegrees));
  parameters.set('worldMapLongitudeBucket', String(selection.longitudeBucket));
  parameters.set('worldMapLatitudeBucket', String(selection.latitudeBucket));
  parameters.set('worldMapMaximumAssets', String(selection.maximumAssets));
  if (selection.bounds) {
    parameters.set('worldMapWest', String(selection.bounds.west));
    parameters.set('worldMapSouth', String(selection.bounds.south));
    parameters.set('worldMapEast', String(selection.bounds.east));
    parameters.set('worldMapNorth', String(selection.bounds.north));
  }
}

function appendFilterTransfer(parameters: URLSearchParams, filters: GalleryFilters) {
  const acceptedTagIDs = filters.tagConditions
    .filter((condition) => condition.decision === 'accepted')
    .map((condition) => condition.tagID);
  const rejectedTagIDs = filters.tagConditions
    .filter((condition) => condition.decision === 'rejected')
    .map((condition) => condition.tagID);
  if (acceptedTagIDs.length === 1 && rejectedTagIDs.length === 0) {
    parameters.set('filterTag', acceptedTagIDs[0] ?? '');
  } else {
    if (acceptedTagIDs.length > 0) {
      parameters.set('filterAcceptedTags', acceptedTagIDs.join(','));
    }
    if (rejectedTagIDs.length > 0) {
      parameters.set('filterRejectedTags', rejectedTagIDs.join(','));
    }
  }
  if (filters.tagConditions.length > 1) parameters.set('filterTagMatch', filters.tagMatchMode);
  if (filters.tagPresence !== 'any') parameters.set('filterTagPresence', filters.tagPresence);
  if (filters.availabilities.length > 0) {
    parameters.set('filterAvailabilities', filters.availabilities.join(','));
  }
  if (filters.mediaTypes.length > 0) {
    parameters.set('filterMediaTypes', filters.mediaTypes.join(','));
  }
}

function updateFavoritePages(
  existing: InfiniteData<AssetPage, string | null> | undefined,
  states: Map<string, NonNullable<AssetSummary['favorite']>>,
) {
  if (!existing) return existing;
  return {
    ...existing,
    pages: existing.pages.map((page) => ({
      ...page,
      items: page.items.map((asset) =>
        states.has(asset.id) ? { ...asset, favorite: states.get(asset.id) ?? null } : asset,
      ),
    })),
  };
}

export function GalleryRoute() {
  const queryClient = useQueryClient();
  const navigate = useNavigate();
  const location = useLocation();
  const locationState = (location.state ?? {}) as GalleryLocationState;
  const { assetId } = useParams<{ assetId: string }>();
  const workspaceRef = useRef<HTMLElement>(null);
  const galleryHeadingRef = useRef<HTMLHeadingElement>(null);
  const [searchParameters, setSearchParameters] = useSearchParams();
  const favoritesOnly =
    location.pathname === '/gallery/favorites' ||
    (Boolean(assetId) && locationState.favoritesOnly === true);
  const worldMapSelection = useMemo(
    () => parseWorldMapSelection(searchParameters),
    [searchParameters],
  );
  const filters = useMemo<GalleryFilters>(
    () => ({
      searchText: searchParameters.get('q') ?? '',
      sort: parseSort(searchParameters.get('sort')),
      videoDuration: parseVideoDuration(searchParameters.get('videoDuration')),
      videoOrientation: parseVideoOrientation(searchParameters.get('videoOrientation')),
      mediaKind:
        searchParameters.get('media') === 'image' || searchParameters.get('media') === 'video'
          ? (searchParameters.get('media') as 'image' | 'video')
          : null,
      tagConditions: parseTagConditions(searchParameters),
      tagMatchMode: searchParameters.get('tagMatch') === 'any' ? 'any' : 'all',
      tagPresence:
        searchParameters.get('tagPresence') === 'tagged' ||
        searchParameters.get('tagPresence') === 'untagged'
          ? (searchParameters.get('tagPresence') as 'tagged' | 'untagged')
          : 'any',
      availabilities: parseAvailabilities(searchParameters.get('availability')),
      mediaTypes: parseList(searchParameters.get('formats')),
      sourceID: parseSourceID(searchParameters.get('source')),
      folderRelativePath: parseFolderRelativePath(searchParameters.get('folder')),
      density: searchParameters.get('view') === 'compact' ? 'compact' : 'comfortable',
    }),
    [searchParameters],
  );
  const assetQuery = useMemo(
    () => ({
      searchText: filters.searchText,
      sort: filters.sort,
      videoDuration: filters.videoDuration,
      videoOrientation: filters.videoOrientation,
      mediaKind: filters.mediaKind,
      tagConditions: filters.tagConditions,
      tagMatchMode: filters.tagMatchMode,
      tagPresence: filters.tagPresence,
      availabilities: filters.availabilities,
      mediaTypes: filters.mediaTypes,
      sourceID: filters.sourceID,
      folderRelativePath: filters.sourceID ? filters.folderRelativePath : null,
      favoritesOnly,
      worldMapSelection,
    }),
    [favoritesOnly, filters, worldMapSelection],
  );
  const selectionSignature = JSON.stringify(assetQuery);
  const cachedView = galleryViewCache.get(selectionSignature);
  const [selection, setSelection] = useState<{ signature: string; ids: Set<string> }>({
    signature: selectionSignature,
    ids: new Set(cachedView?.ids ?? []),
  });
  const selectedIDs = selection.signature === selectionSignature ? selection.ids : EMPTY_SELECTION;
  const selectionAnchor = useRef<{ signature: string; index: number } | null>(null);
  const [selectedTagID, setSelectedTagID] = useState('');
  const [statusMessage, setStatusMessage] = useState('');
  const [undoID, setUndoID] = useState<string | null>(null);
  const [boxSelectionMode, setBoxSelectionMode] = useState(false);
  const [selectionDeletion, setSelectionDeletion] = useState<FrozenSelectionDeletion | null>(null);
  // Even navigation to another history entry with the same filter should not
  // carry a destructive confirmation. It can always be explicitly reopened.
  const selectionDeletionScope = `${location.key}:${selectionSignature}`;
  const activeSelectionDeletion =
    selectionDeletion &&
    isCurrentSelectionDeletion(selectionDeletion, selectionDeletionScope, selectedIDs)
      ? selectionDeletion
      : null;
  if (selectionDeletion && !activeSelectionDeletion) {
    setSelectionDeletion(null);
  }
  const thumbnailRecovery = useThumbnailRecovery();

  useEffect(() => {
    if (selection.signature !== selectionSignature) return;
    const cached = galleryViewCache.get(selectionSignature);
    galleryViewCache.set(selectionSignature, {
      ids: new Set(selection.ids),
      scrollOffset: cached?.scrollOffset ?? 0,
    });
  }, [selection, selectionSignature]);

  const tags = useQuery({
    queryKey: ['tags'],
    queryFn: ({ signal }) => fetchTags(signal),
    select: (items) => items.filter((tag) => tag.state === 'active'),
  });
  const tagGroups = useQuery({
    queryKey: ['tag-groups'],
    queryFn: ({ signal }) => fetchTagGroups(signal),
    staleTime: 60_000,
  });
  const sources = useQuery({
    queryKey: ['sources'],
    queryFn: ({ signal }) => fetchSources(signal),
  });
  const selectedSource = sources.data?.find((source) => source.id === filters.sourceID) ?? null;
  const sourceFolders = useQuery({
    queryKey: ['source-folders', filters.sourceID, filters.folderRelativePath],
    queryFn: ({ signal }) =>
      fetchSourceFolders(filters.sourceID ?? '', filters.folderRelativePath, signal),
    enabled: Boolean(filters.sourceID && selectedSource?.kind === 'folder'),
  });
  const capabilities = useQuery({
    queryKey: ['capabilities'],
    queryFn: ({ signal }) => fetchCapabilities(signal),
    staleTime: 60_000,
  });
  const supportsVideoQueries = capabilities.data?.videoQueryVersion === 1;
  const needsVideoQuery =
    requiresVideoQuery(filters.sort) ||
    filters.videoDuration !== 'any' ||
    filters.videoOrientation !== 'any';
  const needsMapMediaScope =
    worldMapSelection?.mediaScope === 'videos' || worldMapSelection?.mediaScope === 'all';
  const assetsQuery = useInfiniteQuery({
    queryKey: ['assets', assetQuery],
    enabled: (!needsVideoQuery && !needsMapMediaScope) || !capabilities.isPending,
    retry: needsVideoQuery || needsMapMediaScope ? false : 1,
    queryFn: ({ pageParam, signal }) => {
      if (needsVideoQuery && !supportsVideoQueries)
        throw new Error('此 Mac 尚不支持视频条件，请升级 Host 或重置筛选与排序。');
      if (needsMapMediaScope && capabilities.data?.worldMapMediaScopeVersion !== 1)
        throw new Error('此 Mac 尚不支持视频地图范围，请升级 Host 或返回地图选择照片。');
      return fetchAssetPage(assetQuery, pageParam, signal);
    },
    initialPageParam: null as string | null,
    getNextPageParam: (page) => page.nextCursor ?? undefined,
  });
  const assets = useMemo(() => {
    const seen = new Set<string>();
    return (assetsQuery.data?.pages.flatMap((page) => page.items) ?? []).filter((asset) => {
      if (seen.has(asset.id)) return false;
      seen.add(asset.id);
      return true;
    });
  }, [assetsQuery.data]);
  const viewerAssetIndex = assetId ? assets.findIndex((asset) => asset.id === assetId) : -1;
  const previousViewerAsset = viewerAssetIndex > 0 ? (assets[viewerAssetIndex - 1] ?? null) : null;
  const nextViewerAsset = viewerAssetIndex >= 0 ? (assets[viewerAssetIndex + 1] ?? null) : null;
  const activeTags = useMemo(() => tags.data ?? [], [tags.data]);
  const activeTagGroups = useMemo(() => tagGroups.data ?? [], [tagGroups.data]);
  const effectiveSelectedTagID = activeTags.some((tag) => tag.id === selectedTagID)
    ? selectedTagID
    : (activeTags[0]?.id ?? '');

  useEffect(() => {
    if (assetId || !returnFocusAssetID) return;
    const focusID = returnFocusAssetID;
    const frame = requestAnimationFrame(() => {
      if (returnFocusAssetID !== focusID) return;
      returnFocusAssetID = null;
      const workspace = workspaceRef.current;
      const heading = galleryHeadingRef.current;
      if (workspace && heading) restoreGalleryViewerFocus(workspace, focusID, heading);
    });
    return () => cancelAnimationFrame(frame);
  }, [assetId]);

  const selectedAssetIDs = useMemo(() => [...selectedIDs], [selectedIDs]);
  const selectedAssets = useMemo(
    () => assets.filter((asset) => selectedIDs.has(asset.id)),
    [assets, selectedIDs],
  );
  const selectionAggregate = useQuery({
    queryKey: ['tag-selection', activeTags.map((tag) => tag.id), selectedAssetIDs],
    queryFn: ({ signal }) =>
      fetchTagSelection(
        activeTags.map((tag) => tag.id),
        selectedAssetIDs,
        signal,
      ),
    enabled: activeTags.length > 0 && selectedAssetIDs.length > 0,
  });
  const selectedAggregate =
    selectionAggregate.data?.find((aggregate) => aggregate.tagID === effectiveSelectedTagID) ??
    null;
  const visibleFavoriteSyncCounts = useMemo(
    () =>
      assets.reduce(
        (counts, asset) => {
          if (asset.favorite?.syncStatus === 'pending') counts.pending += 1;
          if (asset.favorite?.syncStatus === 'failed') counts.failed += 1;
          return counts;
        },
        { pending: 0, failed: 0 },
      ),
    [assets],
  );
  const visibleFavoriteRetryCount =
    visibleFavoriteSyncCounts.pending + visibleFavoriteSyncCounts.failed;

  const favoriteMutation = useMutation({
    mutationFn: ({ assetIDs, isFavorite }: { assetIDs: string[]; isFavorite: boolean }) =>
      mutateFavorites(assetIDs, isFavorite),
    onSuccess: (response) => {
      const states = new Map(response.states.map((state) => [state.assetID, state]));
      queryClient.setQueriesData<InfiniteData<AssetPage, string | null>>(
        { queryKey: ['assets'] },
        (existing) => updateFavoritePages(existing, states),
      );
      for (const state of response.states) {
        queryClient.setQueryData<AssetDetail>(['asset', state.assetID], (existing) =>
          existing ? { ...existing, favorite: state } : existing,
        );
      }
      void queryClient.invalidateQueries({ queryKey: ['assets'] });
      setStatusMessage(
        response.failedCount > 0
          ? `已更新 ${String(response.changedCount)} 项；${String(response.failedCount)} 项同步失败，可稍后重试。`
          : `已更新 ${String(response.changedCount)} 项收藏状态。`,
      );
    },
  });

  const favoriteRetryMutation = useMutation({
    mutationFn: retryFavoriteSync,
    onSuccess: (response) => {
      void queryClient.invalidateQueries({ queryKey: ['assets'] });
      void queryClient.invalidateQueries({ queryKey: ['asset'] });
      setStatusMessage(
        response.pendingCount > 0 || response.failedCount > 0
          ? `红心同步仍有 ${String(response.pendingCount)} 项等待、${String(response.failedCount)} 项失败。`
          : 'Photos 红心同步已完成。',
      );
    },
  });

  const tagFeedbackScope = useMemo(
    () => ({
      historyKey: location.key,
      assetId,
      selectionSignature,
      selectedIDs,
      effectiveSelectedTagID,
    }),
    [location.key, assetId, selectionSignature, selectedIDs, effectiveSelectedTagID],
  );
  const activeTagFeedbackScope = useRef<typeof tagFeedbackScope | null>(null);
  useLayoutEffect(() => {
    activeTagFeedbackScope.current = tagFeedbackScope;
    return () => {
      activeTagFeedbackScope.current = null;
    };
  }, [tagFeedbackScope]);

  const tagMutation = useMutation({
    mutationFn: async (request: {
      tagID: string;
      assetIDs: string[];
      action: TagDecisionAction;
      operationID: string;
      feedbackScope: typeof tagFeedbackScope;
    }) => {
      const { tagID, assetIDs, action, operationID } = request;
      return galleryTagReceiptFeedback(
        await applyTagDecision(tagID, assetIDs, action, operationID),
        request,
      );
    },
    onSuccess: (feedback, variables) => {
      const isCurrentScope = activeTagFeedbackScope.current === variables.feedbackScope;
      setUndoID((current) => nextGalleryTagUndoID(current, feedback, isCurrentScope));
      if (feedback.complete && isCurrentScope) setStatusMessage(feedback.message);
      // A receipt does not identify which rows changed (or their current decisions).
      // Refresh even after an empty, suspect or out-of-scope receipt.
      void queryClient.invalidateQueries({ queryKey: ['assets'] });
      void queryClient.invalidateQueries({ queryKey: ['tag-selection'] });
      for (const id of variables.assetIDs) {
        void queryClient.invalidateQueries({ queryKey: ['asset', id] });
      }
    },
  });

  const createTagMutation = useMutation({
    mutationFn: ({
      name,
      assetIDs,
      operationID,
    }: {
      name: string;
      assetIDs: string[];
      operationID: string;
    }) => createTagAndApply(name, assetIDs, operationID),
    onSuccess: (response) => {
      setUndoID(response.undoID);
      setStatusMessage(
        `已新增标签“${response.displayName}”并应用到 ${String(response.appliedAssetCount)} 项。`,
      );
      void queryClient.invalidateQueries({ queryKey: ['tags'] });
      void queryClient.invalidateQueries({ queryKey: ['assets'] });
      void queryClient.invalidateQueries({ queryKey: ['asset'] });
      void queryClient.invalidateQueries({ queryKey: ['tag-selection'] });
    },
  });

  const undoFeedbackScope = useMemo(
    () => ({
      historyKey: location.key,
      assetId,
      selectionSignature,
      selectedIDs,
      effectiveSelectedTagID,
    }),
    [location.key, assetId, selectionSignature, selectedIDs, effectiveSelectedTagID],
  );
  const undoMutation = useGalleryTagUndo({
    scope: undoFeedbackScope,
    undoID,
    setUndoID,
    onFeedback: setStatusMessage,
  });

  const embeddingMutation = useMutation({
    mutationFn: async (assetIDs: string[]) => {
      const groups = new Map<'image' | 'video', string[]>([
        ['image', []],
        ['video', []],
      ]);
      for (const id of assetIDs) {
        const kind = resolvedMediaKind(assets.find((asset) => asset.id === id));
        if (!kind) throw new Error('无法识别媒体类型，请刷新图库或升级 Mac Host。');
        groups.get(kind)?.push(id);
      }
      const requests = [...groups].filter(([, ids]) => ids.length > 0);
      if (requests.length !== 1) {
        throw new Error('照片与视频需要分开准备特征；请先把图库筛选为单一媒体类型。');
      }
      const request = requests[0];
      if (!request) throw new Error('没有可准备的项目。');
      await prepareEmbeddings(request[0], request[1]);
      return request[1].length;
    },
    onSuccess: (assetCount) => {
      setStatusMessage(`已把 ${String(assetCount)} 项特征准备交给 Mac；可在“训练”中跟踪。`);
      void queryClient.invalidateQueries({ queryKey: ['embedding-preparation'] });
    },
  });

  function selectedMediaScope(assetIDs: string[]) {
    const groups = new Map<'image' | 'video', string[]>([
      ['image', []],
      ['video', []],
    ]);
    for (const id of assetIDs) {
      const kind = resolvedMediaKind(assets.find((asset) => asset.id === id));
      if (!kind) throw new Error('无法识别媒体类型，请刷新图库或升级 Mac Host。');
      groups.get(kind)?.push(id);
    }
    const requests = [...groups].filter(([, ids]) => ids.length > 0);
    if (requests.length !== 1) {
      throw new Error('照片与视频需要分开处理；请先把图库筛选为单一媒体类型。');
    }
    const request = requests[0];
    if (!request) throw new Error('没有可处理的项目。');
    return request;
  }

  const deletionMutation = useMutation({
    mutationFn: async (assetIDs: string[]) => {
      const [mediaKind, ids] = selectedMediaScope(assetIDs);
      return submitSlimmingRemoval({
        scope: 'gallerySelection',
        jobID: null,
        clusterID: null,
        mediaKind,
        assetIDs: ids,
        mode: 'releaseSourceSpace',
      });
    },
    onSuccess: (request) => {
      setStatusMessage(
        `Mac 已冻结 ${String(request.assetIDs.length)} 项选择并进入删除确认队列；这不代表删除已完成。`,
      );
      setSelection({ signature: selectionSignature, ids: new Set() });
      selectionAnchor.current = null;
      void queryClient.invalidateQueries({ queryKey: ['slimming-removals'] });
      void queryClient.invalidateQueries({ queryKey: ['slimming-recycle'] });
      void queryClient.invalidateQueries({ queryKey: ['assets'] });
    },
  });

  const mutationPending =
    favoriteMutation.isPending ||
    favoriteRetryMutation.isPending ||
    tagMutation.isPending ||
    createTagMutation.isPending ||
    undoMutation.isPending ||
    embeddingMutation.isPending ||
    deletionMutation.isPending;

  function openCurrentFilterAnalysis() {
    if (filters.videoDuration !== 'any' || filters.videoOrientation !== 'any') {
      setStatusMessage('当前分析入口尚未支持视频时长与方向条件；请先清除这两项条件。');
      return;
    }
    if (!filters.mediaKind) {
      setStatusMessage('请先把图库筛选为照片或视频，再分析当前筛选。');
      return;
    }
    const parameters = new URLSearchParams({
      section: 'analyze',
      mode: 'currentFilter',
      media: filters.mediaKind,
      filterSort: filters.sort,
    });
    if (filters.searchText) parameters.set('filterQ', filters.searchText);
    appendFilterTransfer(parameters, filters);
    if (filters.sourceID) parameters.set('filterSource', filters.sourceID);
    if (filters.sourceID && filters.folderRelativePath) {
      parameters.set('filterFolder', filters.folderRelativePath);
    }
    if (favoritesOnly) parameters.set('filterFavorite', 'favorited');
    void navigate(`/slimming?${parameters}`);
  }

  function openSeedAnalysis() {
    if (filters.videoDuration !== 'any' || filters.videoOrientation !== 'any') {
      setStatusMessage('当前分析入口尚未支持视频时长与方向条件；请先清除这两项条件。');
      return;
    }
    try {
      const [mediaKind, ids] = selectedMediaScope(selectedAssetIDs);
      const parameters = new URLSearchParams({
        section: 'analyze',
        mode: 'seeds',
        media: mediaKind,
        seedAssetIDs: ids.join(','),
        filterSort: filters.sort,
      });
      if (filters.searchText) parameters.set('filterQ', filters.searchText);
      appendFilterTransfer(parameters, filters);
      if (filters.sourceID) parameters.set('filterSource', filters.sourceID);
      if (filters.sourceID && filters.folderRelativePath) {
        parameters.set('filterFolder', filters.folderRelativePath);
      }
      if (favoritesOnly) parameters.set('filterFavorite', 'favorited');
      void navigate(`/slimming?${parameters}`);
    } catch (error) {
      setStatusMessage(errorMessage(error));
    }
  }

  function applyFilters(next: GalleryFilters) {
    const parameters = new URLSearchParams();
    if (next.searchText) parameters.set('q', next.searchText);
    if (next.sort !== 'newest') parameters.set('sort', next.sort);
    if (next.mediaKind) parameters.set('media', next.mediaKind);
    if (next.videoDuration !== 'any') parameters.set('videoDuration', next.videoDuration);
    if (next.videoOrientation !== 'any') parameters.set('videoOrientation', next.videoOrientation);
    const acceptedTagIDs = next.tagConditions
      .filter((condition) => condition.decision === 'accepted')
      .map((condition) => condition.tagID);
    const rejectedTagIDs = next.tagConditions
      .filter((condition) => condition.decision === 'rejected')
      .map((condition) => condition.tagID);
    if (acceptedTagIDs.length === 1 && rejectedTagIDs.length === 0) {
      parameters.set('tag', acceptedTagIDs[0] ?? '');
    } else {
      if (acceptedTagIDs.length > 0) parameters.set('acceptedTags', acceptedTagIDs.join(','));
      if (rejectedTagIDs.length > 0) parameters.set('rejectedTags', rejectedTagIDs.join(','));
    }
    if (next.tagConditions.length > 1 && next.tagMatchMode === 'any') {
      parameters.set('tagMatch', 'any');
    }
    if (next.tagPresence !== 'any') parameters.set('tagPresence', next.tagPresence);
    if (next.availabilities.length > 0) {
      parameters.set('availability', next.availabilities.join(','));
    }
    if (next.mediaTypes.length > 0) parameters.set('formats', next.mediaTypes.join(','));
    if (next.sourceID) parameters.set('source', next.sourceID);
    if (next.sourceID && next.folderRelativePath) parameters.set('folder', next.folderRelativePath);
    if (next.density === 'compact') parameters.set('view', 'compact');
    appendWorldMapSelection(parameters, worldMapSelection);
    const nextSignature = JSON.stringify({
      searchText: next.searchText,
      sort: next.sort,
      videoDuration: next.videoDuration,
      videoOrientation: next.videoOrientation,
      mediaKind: next.mediaKind,
      tagConditions: next.tagConditions,
      tagMatchMode: next.tagMatchMode,
      tagPresence: next.tagPresence,
      availabilities: next.availabilities,
      mediaTypes: next.mediaTypes,
      sourceID: next.sourceID,
      folderRelativePath: next.sourceID ? next.folderRelativePath : null,
      favoritesOnly,
      worldMapSelection,
    });
    if (nextSignature !== selectionSignature) {
      setSelection({ signature: '', ids: new Set() });
      selectionAnchor.current = null;
    }
    setSearchParameters(parameters);
  }

  function toggleSelection(index: number, range: boolean) {
    const asset = assets[index];
    if (!asset) return;
    setSelection((current) => {
      const currentIDs = current.signature === selectionSignature ? current.ids : EMPTY_SELECTION;
      const next = new Set(currentIDs);
      if (range && selectionAnchor.current?.signature === selectionSignature) {
        const start = Math.min(selectionAnchor.current.index, index);
        const end = Math.max(selectionAnchor.current.index, index);
        for (let itemIndex = start; itemIndex <= end; itemIndex += 1) {
          const rangeAsset = assets[itemIndex];
          if (rangeAsset) next.add(rangeAsset.id);
        }
      } else if (next.has(asset.id)) {
        next.delete(asset.id);
      } else {
        next.add(asset.id);
      }
      return { signature: selectionSignature, ids: next };
    });
    selectionAnchor.current = { signature: selectionSignature, index };
  }

  function selectIndices(indices: number[], additive: boolean) {
    setSelection((current) => {
      const currentIDs = current.signature === selectionSignature ? current.ids : EMPTY_SELECTION;
      const next = additive ? new Set(currentIDs) : new Set<string>();
      for (const index of indices) {
        const selectedAsset = assets[index];
        if (selectedAsset) next.add(selectedAsset.id);
      }
      return { signature: selectionSignature, ids: next };
    });
    const last = indices.at(-1);
    if (last !== undefined)
      selectionAnchor.current = { signature: selectionSignature, index: last };
  }

  function clearSelection() {
    setSelection({ signature: selectionSignature, ids: new Set() });
    selectionAnchor.current = null;
  }

  async function applyFavorite(assetIDs: string[], isFavorite: boolean) {
    setStatusMessage('');
    try {
      await favoriteMutation.mutateAsync({ assetIDs, isFavorite });
    } catch (error) {
      setStatusMessage(errorMessage(error));
    }
  }

  async function submitGalleryTagDecision(
    tagID: string,
    assetIDs: string[],
    action: TagDecisionAction,
    operationID?: string,
  ): Promise<GalleryTagDecisionResult> {
    setStatusMessage('');
    try {
      const feedback = await tagMutation.mutateAsync({
        tagID,
        assetIDs,
        action,
        operationID: operationID ?? crypto.randomUUID(),
        feedbackScope: tagFeedbackScope,
      });
      if (!feedback.complete) {
        // Some rows may already be committed; surface the receipt but don't resubmit.
        return { applied: false, message: feedback.message, retryable: false };
      }
      return {
        applied: true,
        freshlyConfirmed:
          feedback.undoAction === 'replace' && activeTagFeedbackScope.current === tagFeedbackScope,
      };
    } catch (error) {
      return {
        applied: false,
        message: errorMessage(error),
        retryable: isGalleryTagDecisionRetryable(error),
      };
    }
  }

  async function applyDecision(
    tagID: string,
    assetIDs: string[],
    action: TagDecisionAction,
    operationID?: string,
  ) {
    const result = await submitGalleryTagDecision(tagID, assetIDs, action, operationID);
    if (!result.applied && activeTagFeedbackScope.current === tagFeedbackScope)
      setStatusMessage(result.message);
    return result.applied && result.freshlyConfirmed === true;
  }

  async function createAndApplyTag(name: string, assetIDs: string[], operationID: string) {
    setStatusMessage('');
    await createTagMutation.mutateAsync({ name, assetIDs, operationID });
  }

  function undoLastTagDecision() {
    undoMutation.submit();
  }

  function openAsset(id: string) {
    returnFocusAssetID = id;
    const query = searchParameters.toString();
    void navigate(`/assets/${encodeURIComponent(id)}${query ? `?${query}` : ''}`, {
      state: { fromGallery: true, favoritesOnly },
    });
  }

  function navigateViewer(id: string) {
    returnFocusAssetID = id;
    const query = searchParameters.toString();
    void navigate(`/assets/${encodeURIComponent(id)}${query ? `?${query}` : ''}`, {
      replace: true,
      state: { ...locationState, fromGallery: true, favoritesOnly },
    });
  }

  function closeViewer() {
    if (assetId) returnFocusAssetID = assetId;
    if (locationState.fromGallery) void navigate(-1);
    else void navigate(favoritesOnly ? '/gallery/favorites' : '/gallery', { replace: true });
  }

  function requestSelectionDeletion() {
    if (assetId || deletionMutation.isPending) return;
    setSelectionDeletion(freezeSelectionDeletion(selectionDeletionScope, selectedIDs));
  }

  const submitGalleryTagDecisionRef = useRef(submitGalleryTagDecision);
  const inspectorActionsRef = useRef({
    clear: clearSelection,
    delete: requestSelectionDeletion,
    favorite: applyFavorite,
    open: openAsset,
  });
  useEffect(() => {
    submitGalleryTagDecisionRef.current = submitGalleryTagDecision;
    inspectorActionsRef.current = {
      clear: clearSelection,
      delete: requestSelectionDeletion,
      favorite: applyFavorite,
      open: openAsset,
    };
  });
  const applyInspectorDecision = useCallback(
    (request: FrozenGalleryTagDecision) =>
      submitGalleryTagDecisionRef.current(
        request.tagID,
        [...request.assetIDs],
        request.action,
        request.operationID,
      ),
    [],
  );
  const clearInspectorSelection = useCallback(() => inspectorActionsRef.current.clear(), []);
  const deleteInspectorSelection = useCallback(() => inspectorActionsRef.current.delete(), []);
  const favoriteInspectorSelection = useCallback(
    (assetIDs: string[], isFavorite: boolean) =>
      inspectorActionsRef.current.favorite(assetIDs, isFavorite),
    [],
  );
  const openInspectorAsset = useCallback(
    (assetID: string) => inspectorActionsRef.current.open(assetID),
    [],
  );
  const inspectorDecisionScope = useMemo(
    () =>
      galleryTagDecisionScopeKey(
        location.key,
        selectionSignature,
        selectedAssets.map((asset) => asset.id),
      ),
    [location.key, selectedAssets, selectionSignature],
  );
  const workspaceInspector = useMemo(
    () =>
      selectedAssets.length
        ? {
            eyebrow: '当前选择',
            title:
              selectedAssets.length === 1
                ? '照片信息'
                : `${selectedAssets.length.toLocaleString('zh-CN')} 项选择`,
            content: (
              <GallerySelectionInspector
                key={inspectorDecisionScope}
                aggregates={selectionAggregate.data ?? []}
                assets={selectedAssets}
                mutationPending={mutationPending || selectionAggregate.isFetching}
                onClear={clearInspectorSelection}
                onDelete={deleteInspectorSelection}
                onFavorite={favoriteInspectorSelection}
                onOpen={openInspectorAsset}
                onTagDecision={applyInspectorDecision}
                statusMessage={statusMessage}
                tagCatalog={activeTags}
                tagGroups={activeTagGroups}
              />
            ),
          }
        : null,
    [
      activeTagGroups,
      activeTags,
      applyInspectorDecision,
      clearInspectorSelection,
      deleteInspectorSelection,
      favoriteInspectorSelection,
      inspectorDecisionScope,
      mutationPending,
      openInspectorAsset,
      selectedAssets,
      selectionAggregate.data,
      selectionAggregate.isFetching,
      statusMessage,
    ],
  );
  useWorkspaceInspector(workspaceInspector);

  return (
    <section className="gallery-workspace" aria-labelledby="gallery-title" ref={workspaceRef}>
      <div className="gallery-heading">
        <h2 id="gallery-title" ref={galleryHeadingRef} tabIndex={-1}>
          {favoritesOnly ? '我的收藏' : '全部照片'}
        </h2>
        {thumbnailRecovery.recovering ? (
          <span className="thumbnail-recovery-status" role="status">
            正在恢复可见缩略图…
          </span>
        ) : null}
      </div>

      {worldMapSelection ? (
        <div className="map-gallery-banner">
          <MapPin aria-hidden="true" size={17} />
          <div>
            <strong>{locationState.mapLabel ?? '地图地点范围'}</strong>
            <span>图库结果保持地图聚合边界，可继续叠加筛选。</span>
          </div>
          <button
            className="button"
            onClick={() => {
              if (locationState.fromMap) void navigate(-1);
              else void navigate('/map');
            }}
            type="button"
          >
            返回世界地图
          </button>
        </div>
      ) : null}

      <GalleryToolbar
        supportsVideoQueries={supportsVideoQueries}
        boxSelectionMode={boxSelectionMode}
        folders={sourceFolders.data?.folders ?? []}
        foldersLoading={sourceFolders.isFetching}
        key={filters.searchText}
        favoritesOnly={favoritesOnly}
        filters={filters}
        isRefreshing={assetsQuery.isRefetching}
        loadedCount={assets.length}
        onApply={applyFilters}
        onAnalyzeCurrentFilter={openCurrentFilterAnalysis}
        onRefresh={() => void assetsQuery.refetch()}
        onToggleBoxSelection={() => setBoxSelectionMode((value) => !value)}
        searchQuery={searchParameters.toString()}
        sources={sources.data ?? []}
        tags={activeTags}
      />

      {sources.isError || sourceFolders.isError ? (
        <p className="gallery-scope-error" role="status">
          {errorMessage(sources.error ?? sourceFolders.error)}；图库其余范围仍可使用。
        </p>
      ) : null}

      {visibleFavoriteRetryCount > 0 ? (
        <section className="favorite-sync-banner" aria-label="红心同步状态">
          <div>
            <Heart aria-hidden="true" size={16} />
            <span>
              当前窗口有 {String(visibleFavoriteSyncCounts.pending)} 项等待同步、
              {String(visibleFavoriteSyncCounts.failed)} 项同步失败。
            </span>
          </div>
          <button
            aria-label={`重试红心同步：${String(visibleFavoriteRetryCount)} 项`}
            className="button"
            disabled={favoriteRetryMutation.isPending}
            onClick={() => {
              setStatusMessage('');
              void favoriteRetryMutation.mutateAsync().catch((error: unknown) => {
                setStatusMessage(errorMessage(error));
              });
            }}
            type="button"
          >
            <RotateCcw aria-hidden="true" size={14} />
            {favoriteRetryMutation.isPending ? '正在重试…' : '重试同步'}
          </button>
        </section>
      ) : null}

      {assetsQuery.isPending ? (
        <div className="gallery-loading" role="status">
          <span className="spinner" aria-hidden="true" />
          正在载入图库…
        </div>
      ) : null}
      {assetsQuery.isError ? (
        <div className="gallery-error" role="alert">
          <Images aria-hidden="true" size={24} />
          <div>
            <strong>无法载入图库</strong>
            <p>{errorMessage(assetsQuery.error)}</p>
          </div>
          <button className="button" onClick={() => void assetsQuery.refetch()} type="button">
            重试
          </button>
          {needsVideoQuery && !supportsVideoQueries ? (
            <button
              className="button"
              type="button"
              onClick={() =>
                applyFilters({
                  ...filters,
                  videoDuration: 'any',
                  videoOrientation: 'any',
                  sort: 'newest',
                })
              }
            >
              重置视频条件与排序
            </button>
          ) : null}
        </div>
      ) : null}
      {!assetsQuery.isPending && !assetsQuery.isError && assets.length === 0 ? (
        <div className="gallery-empty">
          <Images aria-hidden="true" size={28} />
          <h3>{favoritesOnly ? '还没有收藏照片' : '没有符合条件的照片'}</h3>
          <p>调整搜索或筛选条件后重试。</p>
        </div>
      ) : null}
      {assets.length > 0 ? (
        <VirtualAssetGrid
          assets={assets}
          boxSelectionMode={boxSelectionMode}
          density={filters.density}
          favoritePending={favoriteMutation.isPending}
          hasNextPage={assetsQuery.hasNextPage}
          isFetchingNextPage={assetsQuery.isFetchingNextPage}
          initialScrollOffset={cachedView?.scrollOffset ?? 0}
          onFavorite={(asset) =>
            void applyFavorite([asset.id], asset.favorite?.isFavorite !== true)
          }
          onFetchNextPage={() => void assetsQuery.fetchNextPage()}
          onOpen={openAsset}
          onClearSelection={clearSelection}
          onSelectAll={() =>
            selectIndices(
              assets.map((_, index) => index),
              false,
            )
          }
          onSelectIndices={selectIndices}
          onScrollOffset={(scrollOffset) => {
            galleryViewCache.set(selectionSignature, {
              ids: new Set(selectedIDs),
              scrollOffset,
            });
          }}
          onThumbnailFailure={thumbnailRecovery.reportFailure}
          onToggleSelection={toggleSelection}
          recoveryGeneration={thumbnailRecovery.generation}
          selectedIDs={selectedIDs}
        />
      ) : null}

      {selectedAssetIDs.length > 0 ? (
        <SelectionBar
          aggregate={selectedAggregate}
          selectedAssetIDs={selectedAssetIDs}
          onClear={() => {
            clearSelection();
          }}
          onFavorite={(isFavorite) => void applyFavorite(selectedAssetIDs, isFavorite)}
          onCreateTag={createAndApplyTag}
          onFindSimilar={openSeedAnalysis}
          onPrepareEmbeddings={() =>
            void embeddingMutation.mutateAsync(selectedAssetIDs).catch((error: unknown) => {
              setStatusMessage(errorMessage(error));
            })
          }
          onDelete={requestSelectionDeletion}
          onSelectedTagChange={setSelectedTagID}
          onTagDecision={(action) =>
            void applyDecision(effectiveSelectedTagID, selectedAssetIDs, action)
          }
          pending={mutationPending || selectionAggregate.isFetching}
          selectedCount={selectedAssetIDs.length}
          selectedTagID={effectiveSelectedTagID}
          tags={activeTags}
        />
      ) : null}

      {activeSelectionDeletion ? (
        <AssetDeletionDialog
          fileName={`${String(activeSelectionDeletion.assetIDs.length)} 个所选项目`}
          onCancel={() => {
            setSelectionDeletion((current) =>
              current === activeSelectionDeletion ? null : current,
            );
          }}
          onConfirm={async () => {
            await deletionMutation.mutateAsync([...activeSelectionDeletion.assetIDs]);
          }}
        />
      ) : null}

      {statusMessage && !assetId ? (
        <ActionToast
          message={statusMessage}
          onDismiss={() => setStatusMessage('')}
          onUndo={undoLastTagDecision}
          undoAvailable={Boolean(undoID)}
          undoPending={undoMutation.isPending}
        />
      ) : null}

      {assetId ? (
        <AssetViewer
          assetID={assetId}
          nextAsset={nextViewerAsset}
          key={assetId}
          mutationPending={mutationPending}
          onClose={closeViewer}
          onCreateTag={createAndApplyTag}
          onDelete={async (id) => {
            await deletionMutation.mutateAsync([id]);
          }}
          onDismissStatus={() => setStatusMessage('')}
          onFavorite={(id, isFavorite) => applyFavorite([id], isFavorite)}
          onNavigate={navigateViewer}
          onTagDecision={(request) =>
            submitGalleryTagDecision(
              request.tagID,
              [...request.assetIDs],
              request.action,
              request.operationID,
            )
          }
          onUndo={undoLastTagDecision}
          previousAsset={previousViewerAsset}
          statusMessage={statusMessage}
          tagCatalog={activeTags}
          tagGroups={tagGroups.data ?? []}
          undoAvailable={Boolean(undoID)}
          undoPending={undoMutation.isPending}
        />
      ) : null}
    </section>
  );
}
