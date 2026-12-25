// SPDX-License-Identifier: GPL-3.0-or-later
const selection = getSelection(), width = innerWidth, height = innerHeight;
const shown = (rect) => rect.bottom > 0 && rect.top < height && rect.right > 0 && rect.left < width;
// WebKit clears the selection on failure. Keep the range in this document,
// in the isolated find world, until the next search.
const select = range => {
  selection.removeAllRanges();
  if (range) selection.addRange(range.cloneRange());
};
if (restore) {
  if (globalThis.portalFindLast && !selection.toString()) select(globalThis.portalFindLast);
  return;
}
globalThis.portalFindLast = selection.rangeCount && !selection.isCollapsed
  ? selection.getRangeAt(0).cloneRange() : null;

// A refinement always starts at the same point, even after a match
// scrolled the original line out of view.
if (globalThis.portalFindOrigin === origin) {
  select(globalThis.portalFindStart);
  return;
}
globalThis.portalFindOrigin = origin;
globalThis.portalFindStart = null;
const start = () => { globalThis.portalFindStart = selection.getRangeAt(0).cloneRange(); };
if (selection.rangeCount) {
  const range = selection.getRangeAt(0);
  if (range.getClientRects().length) {
    if (shown(range.getBoundingClientRect())) {
      backward ? selection.collapseToStart() : selection.collapseToEnd();
      return start();
    }
  } else if (!range.collapsed) {
    const node = range.commonAncestorContainer;
    const element = node.nodeType === Node.ELEMENT_NODE ? node : node.parentElement;
    if (element && element !== document.body && element !== document.documentElement
        && shown(element.getBoundingClientRect()))
      return;
  }
}
for (let y = backward ? height - 2 : 2; y > 0 && y < height; y += backward ? -8 : 8) {
  const caret = document.caretRangeFromPoint(width / 2, y);
  if (!caret || caret.startContainer.nodeType !== Node.TEXT_NODE) continue;
  const rect = caret.getBoundingClientRect();
  if (!rect.height || rect.bottom <= 0 || rect.top >= height) continue;
  selection.removeAllRanges();
  selection.addRange(caret);
  selection.modify("move", backward ? "forward" : "backward", "lineboundary");
  return start();
}
