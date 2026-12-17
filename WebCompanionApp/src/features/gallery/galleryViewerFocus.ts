/** Restore the mounted opener without scrolling; the heading remains even in an empty gallery. */
export function restoreGalleryViewerFocus(
  workspace: HTMLElement,
  assetID: string,
  heading: HTMLHeadingElement,
): void {
  const opener = Array.from(workspace.querySelectorAll<HTMLElement>('[data-asset-focus]')).find(
    (element) => element.dataset.assetFocus === assetID,
  );
  if (opener) {
    opener.focus({ preventScroll: true });
    if (workspace.ownerDocument.activeElement === opener) return;
  }
  heading.focus({ preventScroll: true });
}
