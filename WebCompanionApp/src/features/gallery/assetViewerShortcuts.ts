type AssetViewerShortcut = 'previous' | 'next' | 'zoomIn' | 'zoomOut' | 'delete';

/** Viewer commands must not consume an editor, media control, or child dialog's keys. */
export function resolveAssetViewerShortcut(
  event: KeyboardEvent,
  viewer: HTMLDialogElement,
): AssetViewerShortcut | null {
  if (event.defaultPrevented || event.isComposing || event.altKey || event.ctrlKey || event.metaKey)
    return null;

  const target = event.target;
  if (!(target instanceof Element) || target.closest('dialog') !== viewer) return null;
  if (
    target.closest('input, textarea, select, [role="textbox"], video, audio') ||
    (target instanceof HTMLElement && target.isContentEditable)
  )
    return null;

  switch (event.key) {
    case 'ArrowLeft':
      return 'previous';
    case 'ArrowRight':
      return 'next';
    case '+':
    case '=':
      return 'zoomIn';
    case '-':
      return 'zoomOut';
    case 'Delete':
      return 'delete';
    default:
      return null;
  }
}
