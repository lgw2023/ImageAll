import { fireEvent, render, screen } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

import { assetSummarySchema } from '@/api/contracts/asset';

import { VirtualAssetGrid } from './VirtualAssetGrid';

vi.mock('@tanstack/react-virtual', () => ({
  useVirtualizer: () => ({
    getVirtualItems: () => [{ index: 0, key: 0, start: 0 }],
    getTotalSize: () => 120,
    measure: () => undefined,
  }),
}));

beforeEach(() => {
  vi.stubGlobal(
    'ResizeObserver',
    class {
      observe = vi.fn();
      disconnect = vi.fn();
    },
  );
});

afterEach(() => {
  vi.unstubAllGlobals();
});

const asset = assetSummarySchema.parse({
  id: '00000000-0000-4000-8000-000000000001',
  sourceID: '00000000-0000-4000-8000-000000000002',
  sourceName: 'Synthetic folder',
  fileName: 'fixture.jpg',
  mediaType: 'public.jpeg',
  availability: 'missing',
  contentRevision: 0,
  acceptedTagCount: 0,
  rejectedTagCount: 0,
});

describe('gallery box selection', () => {
  it.each(['pointercancel', 'lostpointercapture'])(
    'abandons a drag on %s without changing selection or suppressing the next click',
    (cancellationType) => {
      const onSelectIndices = vi.fn();
      const onOpen = vi.fn();
      const props = {
        assets: [asset],
        density: 'comfortable' as const,
        selectedIDs: new Set<string>(),
        favoritePending: false,
        recoveryGeneration: 0,
        hasNextPage: false,
        isFetchingNextPage: false,
        initialScrollOffset: 0,
        onFetchNextPage: vi.fn(),
        onOpen,
        onClearSelection: vi.fn(),
        onSelectAll: vi.fn(),
        onSelectIndices,
        onScrollOffset: vi.fn(),
        onToggleSelection: vi.fn(),
        onFavorite: vi.fn(),
        onThumbnailFailure: vi.fn(),
      };
      const { rerender } = render(<VirtualAssetGrid {...props} boxSelectionMode />);
      const grid = screen.getByRole('grid');
      const capture = vi.fn();
      Object.defineProperty(grid, 'setPointerCapture', { value: capture });
      const first = screen.getByRole('button', { name: '查看 fixture.jpg' });

      fireEvent.pointerDown(first, { pointerId: 7, button: 0, clientX: 1, clientY: 1 });
      fireEvent.pointerMove(grid, { pointerId: 7, clientX: 50, clientY: 50 });
      expect(capture).toHaveBeenCalledExactlyOnceWith(7);
      expect(grid.querySelector('.asset-selection-rectangle')).not.toBeNull();

      fireEvent(grid, new PointerEvent(cancellationType, { bubbles: true, pointerId: 8 }));
      expect(grid.querySelector('.asset-selection-rectangle')).not.toBeNull();

      fireEvent(grid, new PointerEvent(cancellationType, { bubbles: true, pointerId: 7 }));
      expect(grid.querySelector('.asset-selection-rectangle')).toBeNull();
      fireEvent.pointerUp(grid, { pointerId: 7, clientX: 50, clientY: 50 });
      expect(onSelectIndices).not.toHaveBeenCalled();

      rerender(<VirtualAssetGrid {...props} boxSelectionMode={false} />);
      fireEvent.click(first);
      expect(onOpen).toHaveBeenCalledExactlyOnceWith(asset.id);
    },
  );
});
