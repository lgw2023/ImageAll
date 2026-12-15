import { useLayoutEffect, useMemo, useRef, type Dispatch, type SetStateAction } from 'react';

import { useMutation, useQueryClient } from '@tanstack/react-query';

import { APIError, errorMessage } from '@/api/errors';
import { undoTagDecision } from '@/api/tags';

type UndoContext = { scope: object; undoID: string | null };
type UndoRequest = { undoID: string; operationID: string; context: UndoContext };

function isUnconfirmed(error: unknown): boolean {
  if (!(error instanceof APIError))
    return error instanceof SyntaxError || error instanceof TypeError;
  const { status } = error;
  return (
    status === 0 ||
    status === 408 ||
    status === 429 ||
    (status >= 200 && status < 300) ||
    (status >= 500 && status < 600)
  );
}

export function useGalleryTagUndo({
  scope,
  undoID,
  setUndoID,
  onFeedback,
}: {
  scope: object;
  undoID: string | null;
  setUndoID: Dispatch<SetStateAction<string | null>>;
  onFeedback: (message: string) => void;
}) {
  const queryClient = useQueryClient();
  const context = useMemo(() => ({ scope, undoID }), [scope, undoID]);
  const currentContext = useRef<UndoContext | null>(null);
  const unconfirmed = useRef<{ undoID: string; operationID: string } | null>(null);
  const inFlight = useRef(false);

  useLayoutEffect(() => {
    currentContext.current = context;
    return () => {
      currentContext.current = null;
    };
  }, [context]);

  function feedback(request: UndoRequest, message: string) {
    if (currentContext.current === request.context) onFeedback(message);
  }

  function retire(request: UndoRequest) {
    if (unconfirmed.current?.undoID === request.undoID) unconfirmed.current = null;
    setUndoID((current) => (current === request.undoID ? null : current));
  }

  async function refreshDecisions() {
    // Fetch active reads from the Host and mark saved pages/details stale.
    // A successful mutation receipt does not guarantee that these reads succeed.
    await Promise.allSettled([
      queryClient.invalidateQueries({ queryKey: ['assets'] }),
      queryClient.invalidateQueries({ queryKey: ['asset'] }),
      queryClient.invalidateQueries({ queryKey: ['tag-selection'] }),
    ]);
  }

  const undo = useMutation({
    retry: false,
    mutationFn: (request: UndoRequest) => undoTagDecision(request.undoID, request.operationID),
    onSuccess: async (response, request) => {
      feedback(
        request,
        response.restoredAssetCount > 0
          ? `已撤销并恢复 ${String(response.restoredAssetCount)} 项。`
          : 'Mac 未确认恢复任何标签决定。',
      );
      retire(request);
      await refreshDecisions();
    },
    onError: async (error, request) => {
      if (isUnconfirmed(error)) {
        feedback(request, `Mac 未确认撤销结果（${errorMessage(error)}）。重试将沿用原请求编号。`);
        return;
      }
      const status = error instanceof APIError ? error.status : undefined;
      feedback(
        request,
        status === 404 || status === 410
          ? '未撤销：这次撤销已过期。'
          : `未撤销：${errorMessage(error)}`,
      );
      retire(request);
      await refreshDecisions();
    },
    onSettled: () => {
      inFlight.current = false;
    },
  });

  function submit() {
    if (!undoID || inFlight.current || currentContext.current !== context) return;
    const saved = unconfirmed.current;
    const operationID = saved?.undoID === undoID ? saved.operationID : crypto.randomUUID();
    unconfirmed.current = { undoID, operationID };
    inFlight.current = true;
    undo.mutate({ undoID, operationID, context });
  }

  return { isPending: undo.isPending, submit };
}
