import { describe, expect, it } from 'vitest';

import { resolveAssetViewerShortcut } from './assetViewerShortcuts';

function resolveKey(
  viewer: HTMLDialogElement,
  target: Element,
  options: KeyboardEventInit,
  handled = false,
) {
  const event = new KeyboardEvent('keydown', { bubbles: true, cancelable: true, ...options });
  if (handled) event.preventDefault();

  let result: ReturnType<typeof resolveAssetViewerShortcut> = null;
  target.addEventListener(
    'keydown',
    () => {
      result = resolveAssetViewerShortcut(event, viewer);
    },
    { once: true },
  );
  target.dispatchEvent(event);
  return result;
}

describe('asset viewer keyboard scope', () => {
  it('keeps unclaimed shortcuts for the viewer itself', () => {
    const viewer = document.createElement('dialog');
    const control = viewer.appendChild(document.createElement('button'));

    expect(resolveKey(viewer, control, { key: 'ArrowLeft' })).toBe('previous');
    expect(resolveKey(viewer, control, { key: 'ArrowRight' })).toBe('next');
    expect(resolveKey(viewer, control, { key: '+', shiftKey: true })).toBe('zoomIn');
    expect(resolveKey(viewer, control, { key: '-' })).toBe('zoomOut');
    expect(resolveKey(viewer, control, { key: 'Delete' })).toBe('delete');
  });

  it('leaves navigation, editing and literal keys with inputs and native media controls', () => {
    const viewer = document.createElement('dialog');
    for (const element of ['input', 'textarea', 'select', 'video']) {
      const control = viewer.appendChild(document.createElement(element));
      for (const key of ['ArrowLeft', 'ArrowRight', '+', '-', 'Delete']) {
        expect(resolveKey(viewer, control, { key })).toBeNull();
      }
    }
  });

  it('ignores keys from a nested confirmation or outside the viewer', () => {
    const viewer = document.createElement('dialog');
    const confirmation = viewer.appendChild(document.createElement('dialog'));
    const cancel = confirmation.appendChild(document.createElement('button'));
    const outside = document.createElement('button');

    expect(resolveKey(viewer, cancel, { key: 'ArrowRight' })).toBeNull();
    expect(resolveKey(viewer, cancel, { key: 'Escape' })).toBeNull();
    expect(resolveKey(viewer, outside, { key: 'Delete' })).toBeNull();
  });

  it('respects claimed keys, IME composition and browser modifiers', () => {
    const viewer = document.createElement('dialog');
    const control = viewer.appendChild(document.createElement('button'));

    expect(resolveKey(viewer, control, { key: 'ArrowRight' }, true)).toBeNull();
    expect(resolveKey(viewer, control, { key: 'ArrowLeft', altKey: true })).toBeNull();
    expect(resolveKey(viewer, control, { key: '+', ctrlKey: true })).toBeNull();
    expect(resolveKey(viewer, control, { key: '-', metaKey: true })).toBeNull();
    expect(resolveKey(viewer, control, { key: 'ArrowRight', isComposing: true })).toBeNull();
  });
});
