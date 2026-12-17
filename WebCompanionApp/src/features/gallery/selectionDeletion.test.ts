import { describe, expect, it } from 'vitest';

import { freezeSelectionDeletion, isCurrentSelectionDeletion } from './selectionDeletion';

describe('gallery deletion confirmation', () => {
  it('copies the request IDs instead of reading a later selection with the same count', () => {
    const selection = new Set(['asset-a', 'asset-b']);
    const request = freezeSelectionDeletion('scope-1', selection);
    if (!request) throw new Error('expected a nonempty deletion request');

    selection.delete('asset-a');
    selection.add('asset-c');
    expect(request.assetIDs).toEqual(['asset-a', 'asset-b']);
    expect(isCurrentSelectionDeletion(request, 'scope-1', selection)).toBe(false);
    expect(isCurrentSelectionDeletion(request, 'scope-1', new Set(['asset-b', 'asset-a']))).toBe(
      true,
    );
  });

  it('rejects a different history scope or empty selection', () => {
    const selection = new Set(['asset-a']);
    const request = freezeSelectionDeletion('entry-1:all-photos', selection);
    if (!request) throw new Error('expected a nonempty deletion request');

    expect(isCurrentSelectionDeletion(request, 'entry-2:all-photos', selection)).toBe(false);
    expect(isCurrentSelectionDeletion(request, 'entry-1:all-photos', new Set())).toBe(false);
    expect(freezeSelectionDeletion('entry-1:all-photos', new Set())).toBeNull();
  });
});
