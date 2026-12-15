import type { TagDecisionAction } from '@/api/contracts/tag';
import { APIError } from '@/api/errors';

export type FrozenGalleryTagDecision = Readonly<{
  tagID: string;
  action: TagDecisionAction;
  assetIDs: readonly string[];
  operationID: string;
}>;

export type GalleryTagDecisionResult =
  { applied: true } | { applied: false; message: string; retryable: boolean };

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
