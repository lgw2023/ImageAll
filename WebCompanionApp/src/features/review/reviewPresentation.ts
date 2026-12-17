import type { ReviewQueueItem, ReviewTagOverview } from '@/api/contracts/review';

export const reviewOriginLabels: Record<ReviewQueueItem['suggestionOrigin'], string> = {
  featurePrint: '特征向量',
  standardModel: '标准模型',
  personalModel: '个人模型',
  personalAdamW: '超级个人模型',
};

export const reviewTaskStatusLabels: Record<ReviewTagOverview['taskStatus'], string> = {
  notReady: '样本不足',
  ready: '可生成建议',
  waiting: '等待运行',
  running: '正在分析',
  paused: '已暂停',
  retryableFailure: '暂时失败，将重试',
  completed: '本轮已完成',
  terminalFailure: '任务失败',
  cancelled: '已取消',
};

export function reviewItemKey(item: ReviewQueueItem): string {
  return `${item.assetID}:${item.suggestionOrigin}`;
}

export function formatSuggestionScore(score: number | null): string {
  return score === null ? '' : ` · 分数 ${score.toFixed(2)}`;
}

export function reviewTaskStatusText(tag: ReviewTagOverview): string {
  if (tag.taskStatus === 'running' && tag.totalCount && tag.totalCount > 0) {
    return `正在分析 ${tag.checkedCount.toLocaleString('zh-CN')} / ${tag.totalCount.toLocaleString('zh-CN')}，跳过 ${tag.skippedCount.toLocaleString('zh-CN')}`;
  }
  if (tag.taskStatus === 'completed' && tag.pendingSuggestionCount > 0) {
    return '有待审核建议';
  }
  return reviewTaskStatusLabels[tag.taskStatus];
}

type ReviewQueueEmptyState = {
  kind: 'checking' | 'generation' | 'notVisible' | 'unconfirmed' | 'error' | 'empty';
  title: string;
  hint: string;
};

export function reviewQueueEmptyState({
  queueRefresh,
  overviewRead,
  tag,
  hasNextPage,
}: {
  queueRefresh: 'idle' | 'loading' | 'failed';
  overviewRead: 'loading' | 'failed' | 'ready';
  tag: Pick<ReviewTagOverview, 'pendingSuggestionCount' | 'taskStatus'> | undefined;
  hasNextPage: boolean;
}): ReviewQueueEmptyState {
  if (queueRefresh === 'failed') {
    return {
      kind: 'unconfirmed',
      title: '无法确认当前待审建议',
      hint: '上次载入的页面为空；需要重新读取才能确认。',
    };
  }
  if (queueRefresh === 'loading' || overviewRead === 'loading') {
    return {
      kind: 'checking',
      title: '正在确认队列状态',
      hint: '载入完成后再显示当前范围的建议状态。',
    };
  }
  if (overviewRead === 'failed') {
    return {
      kind: 'error',
      title: '无法确认待审建议',
      hint: '无法读取当前范围的审查概览。这不表示没有建议。',
    };
  }
  if (tag?.taskStatus === 'running' || tag?.taskStatus === 'waiting') {
    return {
      kind: 'generation',
      title: '建议仍在生成',
      hint: '任务继续运行时，新建议会进入待审队列。',
    };
  }
  if (hasNextPage || (tag?.pendingSuggestionCount ?? 0) > 0) {
    return {
      kind: 'notVisible',
      title: '当前已载入页面没有可见项目',
      hint: hasNextPage ? '可载入更多待审建议。' : '概览仍有待审计数，可返回概览或刷新队列。',
    };
  }
  if (!tag) {
    return {
      kind: 'unconfirmed',
      title: '无法确认此标签的待审状态',
      hint: '当前审查概览没有返回此标签。请返回概览核对标签及来源范围。',
    };
  }
  return {
    kind: 'empty',
    title: '当前没有待审建议',
    hint: '仅限当前标签和来源范围，不代表其他照片已接受或拒绝。',
  };
}

// Group the loaded window only. Host cursors and origin order remain authoritative.
export function presentReviewItems(
  rows: ReviewQueueItem[],
  groupPhotos: boolean,
): ReviewQueueItem[] {
  const seen = new Set<string>();
  return rows.filter((row) => {
    const key = groupPhotos ? row.assetID.toLowerCase() : reviewItemKey(row);
    if (seen.has(key)) return false;
    seen.add(key);
    return true;
  });
}

export function reviewEmptyDescription(
  tag: ReviewTagOverview | null,
  sources: string[] | null,
): string {
  if (sources?.length === 0) return '选择至少一个来源以查看建议。';
  if (!tag) return '可调整来源范围，或返回建议总览生成建议。';
  switch (tag.taskStatus) {
    case 'notReady':
      return `还需确认 ${String(tag.missingPositiveCount)} 张、标记不属于 ${String(tag.missingNegativeCount)} 张；请到图库补充样本。`;
    case 'running':
    case 'waiting':
      return '建议正在生成，可以返回总览查看任务。';
    case 'paused':
      return '生成任务已暂停，请返回总览继续任务。';
    case 'terminalFailure':
    case 'retryableFailure':
      return '生成任务未完成，请返回总览检查并重试。';
    default:
      return '当前来源范围没有待审建议，可返回总览审核其他标签或更新建议。';
  }
}
