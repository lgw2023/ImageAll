import { useLayoutEffect, useMemo, useRef, useState } from 'react';

import type { TagDecisionAction } from '@/api/contracts/tag';
import { errorMessage } from '@/api/errors';

import {
  freezeGalleryTagDecision,
  isGalleryTagDecisionRetryable,
  type FrozenGalleryTagDecision,
  type GalleryTagDecisionResult,
} from './galleryTagSubmission';

type ViewerTagScope = { assetID: string };
type Request = {
  decision: FrozenGalleryTagDecision;
  onApplied: (() => void) | undefined;
};
type Feedback = { scope: ViewerTagScope; message: string; retry: Request | null };

export function useViewerTagDecision({
  assetID,
  disabled,
  submit,
}: {
  assetID: string;
  disabled: boolean;
  submit: (request: FrozenGalleryTagDecision) => Promise<GalleryTagDecisionResult>;
}) {
  const scope = useMemo(() => ({ assetID }), [assetID]);
  const activeScope = useRef<ViewerTagScope | null>(null);
  const pending = useRef(false);
  const unconfirmed = useRef(new Map<string, FrozenGalleryTagDecision>());
  const [storedFeedback, setFeedback] = useState<Feedback | null>(null);
  const feedback = storedFeedback?.scope === scope ? storedFeedback : null;

  useLayoutEffect(() => {
    activeScope.current = scope;
    const saved = unconfirmed.current;
    return () => {
      activeScope.current = null;
      pending.current = false;
      saved.clear();
    };
  }, [scope]);

  function canSubmit() {
    return !disabled && !pending.current && activeScope.current === scope;
  }

  async function run(request: Request) {
    if (!canSubmit()) return;
    pending.current = true;
    setFeedback(null);
    let result: GalleryTagDecisionResult;
    try {
      result = await submit(request.decision);
    } catch (error) {
      result = {
        applied: false,
        message: errorMessage(error),
        retryable: isGalleryTagDecisionRetryable(error),
      };
    }

    // A callback from a former viewer must not move focus, remove a suggestion,
    // or bring a retry prompt back even if the same asset is opened again.
    if (activeScope.current !== scope) return;
    pending.current = false;
    const { tagID, action } = request.decision;
    const key = JSON.stringify([tagID, action]);
    if (result.applied) {
      unconfirmed.current.delete(key);
      // A historical replay ends this attempt without proving the current label.
      if (result.freshlyConfirmed ?? false) {
        for (const [oldKey, old] of unconfirmed.current) {
          if (old.tagID === tagID) unconfirmed.current.delete(oldKey);
        }
        request.onApplied?.();
      }
      return;
    }
    if (result.retryable) unconfirmed.current.set(key, request.decision);
    else unconfirmed.current.delete(key);
    setFeedback({
      scope,
      message: result.retryable
        ? `Mac 未确认标签决定：${result.message}。重试沿用原请求编号。`
        : result.message,
      retry: result.retryable ? request : null,
    });
  }

  function apply(tagID: string, action: TagDecisionAction, onApplied?: () => void) {
    if (!canSubmit()) return;
    const key = JSON.stringify([tagID, action]);
    const decision =
      unconfirmed.current.get(key) ?? freezeGalleryTagDecision(tagID, action, [assetID]);
    return run({ decision, onApplied });
  }

  function retry() {
    const request = feedback?.retry;
    if (request) return run(request);
  }

  return { apply, feedback, retry };
}
