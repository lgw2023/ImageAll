import type { BatchTagDecisionResponse, TagDecisionAction } from '@/api/contracts/tag';
import { APIError } from '@/api/errors';

export type FrozenGalleryTagDecision = Readonly<{
  tagID: string;
  action: TagDecisionAction;
  assetIDs: readonly string[];
  operationID: string;
}>;

export type GalleryTagDecisionResult =
  | { applied: true; freshlyConfirmed?: boolean }
  | { applied: false; message: string; retryable: boolean };

export function freezeGalleryTagDecision(
  tagID: string,
  action: TagDecisionAction,
  assetIDs: readonly string[],
  operationID: string = crypto.randomUUID(),
): FrozenGalleryTagDecision {
  return { tagID, action, assetIDs: [...assetIDs], operationID };
}

export function galleryTagDecisionScopeKey(
  historyKey: string,
  querySignature: string,
  assetIDs: readonly string[],
): string {
  return JSON.stringify([historyKey, querySignature, [...assetIDs].sort()]);
}

export function isGalleryTagDecisionRetryable(error: unknown): boolean {
  if (error instanceof DOMException && error.name === 'AbortError') return false;
  if (!(error instanceof APIError)) return true;
  // A response could not be decoded after a successful write, or transport may have
  // failed after delivery. Retry only using the same captured operation in those cases.
  if (error.status === 0 || (error.status >= 200 && error.status < 300)) return true;
  if (error.status >= 400 && error.status < 500) {
    return error.status === 408 || error.status === 429;
  }
  return error.retryable;
}

type GalleryTagReceiptFeedback = {
  complete: boolean;
  message: string;
  undoID: string | null;
  undoAction: 'keep' | 'replace' | 'offerIfEmpty';
};

export function galleryTagReceiptFeedback(
  response: BatchTagDecisionResponse,
  request: { operationID: string; assetIDs: readonly string[] },
): GalleryTagReceiptFeedback {
  const requested = new Set(request.assetIDs.map((id) => id.toLowerCase())).size;
  const count = response.appliedAssetCount;
  if (
    response.operationID.toLowerCase() !== request.operationID.toLowerCase() ||
    count > requested
  ) {
    return {
      complete: false,
      message: 'Mac 回执与本次请求不匹配，无法确认更新结果；已请求重新读取标签状态。',
      undoID: null,
      undoAction: 'keep',
    };
  }
  if (count === 0) {
    return {
      complete: false,
      message: 'Mac 未确认更新任何标签决定；已请求重新读取标签状态。',
      undoID: null,
      undoAction: 'keep',
    };
  }

  // The current Host writes an entire unique selection transactionally, but a
  // count-only reply is not proof of current per-asset decisions or of all rows.
  const countText = `${String(count)}/${String(requested)}`;
  let message = `已更新 ${String(count)} 项标签决定。`;
  if (count < requested) {
    message = response.replayed
      ? `Mac 回执仅确认先前处理 ${countText} 项；已请求重新读取标签状态。`
      : `Mac 回执仅确认处理 ${countText} 项；已请求重新读取标签状态。`;
  } else if (response.replayed) {
    message = `Mac 已确认先前处理 ${String(count)} 项标签决定（未重复提交）。`;
  }
  return {
    complete: count === requested,
    message,
    undoID: response.undoID,
    undoAction: response.replayed ? 'offerIfEmpty' : 'replace',
  };
}

export function nextGalleryTagUndoID(
  current: string | null,
  feedback: GalleryTagReceiptFeedback,
  isCurrentScope: boolean,
): string | null {
  if (feedback.undoAction === 'replace') return feedback.undoID;
  // Replays may omit a token after another write, or even carry an old token
  // from a delayed reply. They must not erase or replace a newer local token.
  if (feedback.undoAction === 'offerIfEmpty' && isCurrentScope) return current ?? feedback.undoID;
  return current;
}
