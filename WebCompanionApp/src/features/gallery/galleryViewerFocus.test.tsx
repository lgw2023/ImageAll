import { render, screen } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';

import { restoreGalleryViewerFocus } from './galleryViewerFocus';

function fixture({ hasOpener = true, disabled = false } = {}) {
  render(
    <>
      <button data-asset-focus="asset">Other panel item</button>
      <section aria-label="Gallery">
        <h2 tabIndex={-1}>Gallery heading</h2>
        {hasOpener ? (
          <button data-asset-focus="asset" disabled={disabled}>
            Original card
          </button>
        ) : null}
      </section>
    </>,
  );
  const workspace = screen.getByRole('region', { name: 'Gallery' });
  const heading = screen.getByRole<HTMLHeadingElement>('heading', { name: 'Gallery heading' });
  return { workspace, heading };
}

describe('gallery viewer return focus', () => {
  it('focuses the original card inside this gallery without jumping the scroll position', () => {
    const { workspace, heading } = fixture();
    const opener = screen.getByRole('button', { name: 'Original card' });
    const focus = vi.spyOn(opener, 'focus');
    restoreGalleryViewerFocus(workspace, 'asset', heading);
    expect(opener).toHaveFocus();
    expect(focus).toHaveBeenCalledExactlyOnceWith({ preventScroll: true });
  });

  it('uses the stable heading when no opener is mounted, not a similarly marked item elsewhere', () => {
    const { workspace, heading } = fixture({ hasOpener: false });
    const focus = vi.spyOn(heading, 'focus');
    restoreGalleryViewerFocus(workspace, 'asset', heading);
    expect(heading).toHaveFocus();
    expect(heading).toHaveAttribute('tabindex', '-1');
    expect(focus).toHaveBeenCalledExactlyOnceWith({ preventScroll: true });
  });

  it('uses the heading if the original card can no longer receive focus', () => {
    const { workspace, heading } = fixture({ disabled: true });
    restoreGalleryViewerFocus(workspace, 'asset', heading);
    expect(heading).toHaveFocus();
  });
});
