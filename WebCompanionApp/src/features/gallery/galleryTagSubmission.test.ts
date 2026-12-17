import { describe, expect, it } from 'vitest';

import { APIError } from '@/api/errors';

import {
  freezeGalleryTagDecision,
  galleryTagDecisionScopeKey,
  galleryTagReceiptFeedback,
  isGalleryTagDecisionRetryable,
  nextGalleryTagUndoID,
} from './galleryTagSubmission';

describe('gallery tag decision retry', () => {
  it('keeps the requested action, ID and exact asset snapshot after the caller changes selection', () => {
    const selected = ['a', 'b'];
    const request = freezeGalleryTagDecision('tag', 'reject', selected, 'operation-1');
    selected.splice(0, 1, 'c');

    expect(request).toEqual({
      tagID: 'tag',
      action: 'reject',
      assetIDs: ['a', 'b'],
      operationID: 'operation-1',
    });
  });

  it('preserves the retry scope through reorder only; membership, filter and history are distinct', () => {
    const key = galleryTagDecisionScopeKey('entry-1', 'query-1', ['a', 'b']);
    expect(galleryTagDecisionScopeKey('entry-1', 'query-1', ['b', 'a'])).toBe(key);
    expect(galleryTagDecisionScopeKey('entry-1', 'query-1', ['a', 'c'])).not.toBe(key);
    expect(galleryTagDecisionScopeKey('entry-1', 'query-2', ['a', 'b'])).not.toBe(key);
    expect(galleryTagDecisionScopeKey('entry-2', 'query-1', ['a', 'b'])).not.toBe(key);
  });

  it.each([400, 401, 403, 404, 409, 422])(
    'does not retry a definitive HTTP %s refusal',
    (status) => {
      expect(isGalleryTagDecisionRetryable(new APIError(status, 'refused', undefined, true))).toBe(
        false,
      );
    },
  );

  it.each([0, 200, 408, 429, 503])(
    'can retry an uncertain or transient HTTP %s result',
    (status) => {
      expect(
        isGalleryTagDecisionRetryable(new APIError(status, 'unconfirmed', undefined, true)),
      ).toBe(true);
    },
  );

  it('does not retry cancellation or a Host error explicitly marked terminal', () => {
    expect(isGalleryTagDecisionRetryable(new DOMException('cancelled', 'AbortError'))).toBe(false);
    expect(isGalleryTagDecisionRetryable(new APIError(500, 'terminal'))).toBe(false);
  });
});

describe('gallery tag receipts', () => {
  const request = { operationID: 'operation-A', assetIDs: ['one', 'ONE', 'two'] };
  const complete = {
    operationID: 'OPERATION-A',
    appliedAssetCount: 2,
    replayed: false,
    undoID: 'undo-A',
  };

  it('recognizes a full receipt for the unique asset IDs and accepts the fresh undo token', () => {
    const feedback = galleryTagReceiptFeedback(complete, request);
    expect(feedback.complete).toBe(true);
    expect(feedback.message).toBe('已更新 2 项标签决定。');
    expect(nextGalleryTagUndoID('older', feedback, true)).toBe('undo-A');
  });

  it('reports a short count as not fully confirmed but preserves the reported undo for its effects', () => {
    const feedback = galleryTagReceiptFeedback({ ...complete, appliedAssetCount: 1 }, request);
    expect(feedback.complete).toBe(false);
    expect(feedback.message).toContain('仅确认处理 1/2 项');
    expect(nextGalleryTagUndoID('older', feedback, true)).toBe('undo-A');
  });

  it.each([
    { ...complete, appliedAssetCount: 0 },
    { ...complete, appliedAssetCount: 3 },
    { ...complete, operationID: 'different' },
  ])(
    'does not report a success or replace undo for an empty or inconsistent receipt',
    (response) => {
      const feedback = galleryTagReceiptFeedback(response, request);
      expect(feedback.complete).toBe(false);
      expect(feedback.message).not.toContain('已更新');
      expect(feedback.message).toContain('重新读取');
      expect(nextGalleryTagUndoID('existing', feedback, true)).toBe('existing');
    },
  );

  it('never lets a replay erase or replace an existing undo token', () => {
    for (const undoID of [null, 'undo-A']) {
      const feedback = galleryTagReceiptFeedback({ ...complete, replayed: true, undoID }, request);
      expect(feedback.message).toContain('先前处理');
      expect(nextGalleryTagUndoID('undo-B', feedback, true)).toBe('undo-B');
    }
    const feedback = galleryTagReceiptFeedback({ ...complete, replayed: true }, request);
    expect(nextGalleryTagUndoID(null, feedback, true)).toBe('undo-A');
    expect(nextGalleryTagUndoID(null, feedback, false)).toBeNull();
  });
});
