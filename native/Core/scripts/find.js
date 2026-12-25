// SPDX-License-Identifier: GPL-3.0-or-later
// WebKit selects a subframe match in the child document. Follow the
// focused frame chain as far as the page's origin permits.
function selectedDocument() {
  let doc = document;
  while (doc.activeElement?.contentDocument) doc = doc.activeElement.contentDocument;
  return doc;
}

const select = range => {
  const doc = range.startContainer.ownerDocument;
  if (!doc?.defaultView || !range.startContainer.isConnected) return;
  const selection = doc.getSelection();
  selection.removeAllRanges();
  selection.addRange(range.cloneRange());
};
const current = selectedDocument().getSelection();
if (restore) {
  // Never undo a later search, another document or a new selection.
  if (globalThis.portalFindAttempt === attempt && globalThis.portalFindLast && current.isCollapsed)
    select(globalThis.portalFindLast);
  return;
}
globalThis.portalFindAttempt = attempt;
globalThis.portalFindLast = current.rangeCount && !current.isCollapsed
  ? current.getRangeAt(0).cloneRange() : null;

// A refinement always starts at the same point, even after a match
// scrolled the original line out of view.
if (globalThis.portalFindOrigin === origin) {
  if (globalThis.portalFindStart) select(globalThis.portalFindStart);
  else current.removeAllRanges();
  return;
}
globalThis.portalFindOrigin = origin;
// If the viewport scan finds no caret, WebKit starts from the original
// selection. An empty selection is also a start we must reproduce.
globalThis.portalFindStart = current.rangeCount ? current.getRangeAt(0).cloneRange() : null;
const selection = current;
const width = innerWidth, height = innerHeight;
const shown = (rect) => rect.bottom > 0 && rect.top < height && rect.right > 0 && rect.left < width;
const start = () => { globalThis.portalFindStart = selection.getRangeAt(0).cloneRange(); };
if (selection.rangeCount) {
  const range = selection.getRangeAt(0);
  if (range.startContainer.ownerDocument !== document) {
    backward ? selection.collapseToStart() : selection.collapseToEnd();
    return start();
  }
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
if (selection !== getSelection()) return;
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
