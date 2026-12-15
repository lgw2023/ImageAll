import { describe, expect, it } from 'vitest';

import { APIError } from '@/api/errors';

import {
  freezeGalleryTagDecision,
  galleryTagDecisionScopeKey,
  isGalleryTagDecisionRetryable,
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
