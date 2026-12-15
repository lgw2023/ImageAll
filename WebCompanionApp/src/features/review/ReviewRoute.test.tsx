import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { Link, MemoryRouter } from 'react-router-dom';
import { afterEach, describe, expect, it, vi } from 'vitest';

import type { ReviewQueueItem, ReviewTagOverview } from '@/api/contracts/review';

import { ReviewRoute } from './ReviewRoute';

const tagA = '10000000-0000-4000-8000-000000000001';
const tagB = '10000000-0000-4000-8000-000000000002';
const sourceB = '10000000-0000-4000-8000-000000000003';

function item(assetID: string, fileName: string): ReviewQueueItem {
  return {
    assetID,
    fileName,
    availability: 'available',
    contentRevision: 1,
    acceptedTagCount: 0,
    rejectedTagCount: 0,
    suggestionOrigin: 'standardModel',
    score: 0.8,
    width: 600,
    height: 400,
    favorite: null,
  };
}

const oldItem = item('20000000-0000-4000-8000-000000000001', 'old.jpg');
const newItem = item('20000000-0000-4000-8000-000000000002', 'new.jpg');

function queueResult(items: ReviewQueueItem[] = [], nextCursor: string | null = null) {
  return Response.json({ items, nextCursor });
}

function overviewResult(tagID = tagA, count = 0) {
  const tag: ReviewTagOverview = {
    id: tagID,
    displayName: '风景',
    acceptedSampleCount: 0,
    rejectedSampleCount: 0,
    pendingSuggestionCount: count,
    pendingSuggestionCounts: {
      featurePrint: 0,
      standardModel: count,
      personalModel: 0,
      personalAdamW: 0,
    },
    taskStatus: 'completed',
    checkedCount: 2,
    totalCount: 2,
    skippedCount: 0,
    missingPositiveCount: 0,
    missingNegativeCount: 0,
    canGenerate: false,
    canUpdate: false,
    canGeneratePersonalModel: false,
    canReview: count > 0,
    canPause: false,
    canResume: false,
    canCancel: false,
    activeJobID: null,
  };
  return Response.json({ tags: [tag], totalPendingSuggestionCount: count });
}

function unavailable(message: string) {
  return Response.json({ code: 'unavailable', message }, { status: 503 });
}

function deferredResponse() {
  let finish!: (response: Response) => void;
  const promise = new Promise<Response>((resolve) => {
    finish = resolve;
  });
  return { promise, finish };
}

function renderReview({
  queue = () => queueResult(),
  overview = () => overviewResult(),
}: {
  queue?: (url: URL) => Response | Promise<Response>;
  overview?: (url: URL) => Response | Promise<Response>;
} = {}) {
  const writes = vi.fn();
  const fetchMock = vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
    const href = typeof input === 'string' ? input : input instanceof URL ? input.href : input.url;
    const url = new URL(href, 'https://imageall.test');
    if (init?.method === 'POST') {
      writes(url.pathname, init.body);
      return unavailable('测试中不允许写入');
    }
    if (url.pathname === '/v1/review/queue') return queue(url);
    if (url.pathname === '/v1/review/overview') return overview(url);
    if (url.pathname === '/v1/sources') return Response.json([]);
    throw new Error('Unexpected test request: ' + url.pathname);
  });
  vi.stubGlobal('fetch', fetchMock);
  const client = new QueryClient({
    defaultOptions: {
      queries: { retry: false, refetchOnWindowFocus: false },
      mutations: { retry: false },
    },
  });
  render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={['/review/queue?tag=' + tagA]}>
        <Link to={'/review/queue?tag=' + tagB + '&source=' + sourceB}>切换测试范围</Link>
        <ReviewRoute />
      </MemoryRouter>
    </QueryClientProvider>,
  );
  return { client, writes };
}

const emptyText = '当前没有待审建议';
afterEach(() => vi.unstubAllGlobals());

describe('ReviewRoute queue state', () => {
  it('reports a verified empty scope only after both queue and overview load', async () => {
    const queue = deferredResponse();
    const overview = deferredResponse();
    renderReview({ queue: () => queue.promise, overview: () => overview.promise });
    expect(await screen.findByText('正在载入审查队列…')).toBeVisible();
    expect(screen.queryByText(emptyText)).not.toBeInTheDocument();
    queue.finish(queueResult());
    expect(await screen.findByText('正在确认队列状态')).toBeVisible();
    expect(screen.queryByText(emptyText)).not.toBeInTheDocument();
    overview.finish(overviewResult());
    expect(await screen.findByText(emptyText)).toBeVisible();
  });

  it('does not show an empty queue when the queue HTTP request fails', async () => {
    let fail = true;
    renderReview({ queue: () => (fail ? unavailable('合成 Host 暂不可用') : queueResult()) });
    expect(await screen.findByRole('alert')).toHaveTextContent('无法载入审查队列');
    expect(screen.queryByText(emptyText)).not.toBeInTheDocument();
    fail = false;
    fireEvent.click(screen.getByRole('button', { name: '重试' }));
    expect(await screen.findByText(emptyText)).toBeVisible();
  });

  it('offers an overview retry instead of treating its HTTP failure as zero suggestions', async () => {
    let fail = true;
    renderReview({
      overview: () => (fail ? unavailable('选择范围未确认') : overviewResult()),
    });
    expect(await screen.findByRole('alert')).toHaveTextContent('无法确认待审建议');
    expect(screen.queryByText(emptyText)).not.toBeInTheDocument();
    fail = false;
    fireEvent.click(screen.getByRole('button', { name: '重试读取概览' }));
    expect(await screen.findByText(emptyText)).toBeVisible();
  });

  it('does not trust cached zero counts after an overview refresh fails', async () => {
    let fail = false;
    const { client } = renderReview({
      overview: () => (fail ? unavailable('概览刷新失败') : overviewResult()),
    });
    expect(await screen.findByText(emptyText)).toBeVisible();
    fail = true;
    void client.invalidateQueries({ queryKey: ['review-overview'] });
    expect(await screen.findByRole('alert')).toHaveTextContent('无法确认待审建议');
    expect(screen.queryByText(emptyText)).not.toBeInTheDocument();
  });

  it('does not claim an empty scope if the active tag is missing or a later page exists', async () => {
    let hasNextPage = false;
    const { client } = renderReview({
      queue: () => queueResult([], hasNextPage ? 'next:fixture' : null),
      overview: () => overviewResult(tagB),
    });
    expect(await screen.findByText('无法确认此标签的待审状态')).toBeVisible();
    expect(screen.queryByText(emptyText)).not.toBeInTheDocument();
    hasNextPage = true;
    void client.invalidateQueries({ queryKey: ['review-queue'] });
    expect(await screen.findByText('当前已载入页面没有可见项目')).toBeVisible();
    expect(screen.getByRole('button', { name: '载入更多' })).toBeEnabled();
  });

  it('keeps same-scope cached rows read-only after HTTP refresh fails until retry succeeds', async () => {
    let fail = false;
    const { client, writes } = renderReview({
      queue: () => (fail ? unavailable('未能读取较新队列') : queueResult([oldItem])),
      overview: () => overviewResult(tagA, 1),
    });
    const name = '接受 old.jpg';
    expect(await screen.findByRole('button', { name })).toBeEnabled();
    fail = true;
    void client.invalidateQueries({ queryKey: ['review-queue'] });
    expect(await screen.findByRole('alert')).toHaveTextContent('审查队列刷新失败');
    expect(screen.getByText('old.jpg')).toBeVisible();
    expect(screen.getByRole('button', { name })).toBeDisabled();
    fireEvent.keyDown(document.body, { key: 'p' });
    fireEvent.keyDown(document.body, { key: 'x' });
    expect(writes).not.toHaveBeenCalled();
    fail = false;
    fireEvent.click(screen.getByRole('button', { name: '重试刷新' }));
    await waitFor(() => expect(screen.getByRole('button', { name })).toBeEnabled());
  });

  it('never shows or submits prior-scope rows after the tag and source switch; defer stays undecided', async () => {
    const nextQueue = deferredResponse();
    const nextRequested = vi.fn();
    const { writes } = renderReview({
      queue: (url) => {
        if (url.searchParams.get('tagID') !== tagB) return queueResult([oldItem]);
        nextRequested(url.searchParams.get('sourceIDs'));
        return nextQueue.promise;
      },
      overview: (url) => overviewResult(url.searchParams.has('sourceIDs') ? tagB : tagA, 1),
    });
    expect(await screen.findByRole('button', { name: '接受 old.jpg' })).toBeEnabled();
    fireEvent.click(screen.getByRole('link', { name: '切换测试范围' }));
    await waitFor(() => expect(nextRequested).toHaveBeenCalledWith(sourceB));
    expect(await screen.findByText('正在载入审查队列…')).toBeVisible();
    expect(screen.queryByRole('button', { name: '接受 old.jpg' })).not.toBeInTheDocument();
    fireEvent.keyDown(document.body, { key: 'p' });
    fireEvent.keyDown(document.body, { key: 'x' });
    expect(writes).not.toHaveBeenCalled();
    nextQueue.finish(queueResult([newItem]));
    fireEvent.click(await screen.findByRole('button', { name: '稍后处理 new.jpg' }));
    expect(screen.getByText('稍后处理：本项仍待审核，未提交接受或拒绝。')).toBeVisible();
    expect(screen.getByRole('button', { name: '接受 new.jpg' })).toBeEnabled();
    expect(writes).not.toHaveBeenCalled();
  });
});
