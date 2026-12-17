export type FrozenSelectionDeletion = Readonly<{
  scope: string;
  assetIDs: readonly string[];
}>;

export function freezeSelectionDeletion(
  scope: string,
  selection: ReadonlySet<string>,
): FrozenSelectionDeletion | null {
  return selection.size ? { scope, assetIDs: [...selection] } : null;
}

export function isCurrentSelectionDeletion(
  request: FrozenSelectionDeletion,
  scope: string,
  selection: ReadonlySet<string>,
): boolean {
  return (
    request.scope === scope &&
    request.assetIDs.length === selection.size &&
    request.assetIDs.every((assetID) => selection.has(assetID))
  );
}
