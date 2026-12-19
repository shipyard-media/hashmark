// Runs in the app's isolated content world, never in the page world.
// Page (author) JavaScript is disabled entirely; this script is the only code
// that runs in the preview. It must not trust anything in the DOM.
(() => {
  "use strict";
  const doc = document;
  const getById = Document.prototype.getElementById;
  const querySelectorAll = Document.prototype.querySelectorAll;
  const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.mdr;
  const post = (message) => { if (handler) handler.postMessage(message); };
  const content = () => getById.call(doc, "mdr-content");

  // ---- Table cells you can edit in place --------------------------------
  // A clicked cell shows its markdown source and becomes editable (plain text only).
  // Tab / Shift-Tab move between cells (Tab on the last cell adds a row), Return
  // finishes, Escape cancels. The app rewrites the table source, keeping it aligned.
  const tableHandler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.mdrTable;
  const mathHandler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.mdrMath;

  // Math past the first thousand expressions arrives as placeholders (holding their TeX). As
  // the view moves, the placeholders within a few screens of it are found by binary search
  // (they're in document order) and rendered by the app, in batches. (An IntersectionObserver
  // watching 16,000 placeholders cost WebKit time on every frame.)
  let mathNodes = [];
  const mathQueue = new Set();
  let mathInFlight = false;
  let mathCheckScheduled = false;
  const mathMargin = 4000;
  const mathStats = { batches: 0, nodes: 0, ms: 0, max: 0 };
  function observeMath() {
    mathQueue.clear();
    mathNodes = mathHandler ? Array.from(doc.querySelectorAll("#mdr-content .mdr-math-pending")) : [];
    if (mathNodes.length) checkMath();
  }
  function checkMath() {
    if (!mathNodes.length || mathInFlight) return;
    let lo = 0, hi = mathNodes.length;
    while (lo < hi) {
      const mid = (lo + hi) >> 1;
      if (mathNodes[mid].getBoundingClientRect().bottom < -mathMargin) lo = mid + 1; else hi = mid;
    }
    const limit = window.innerHeight + mathMargin;
    for (let k = lo; k < mathNodes.length && mathQueue.size < 150; k++) {
      const node = mathNodes[k];
      if (!node.classList.contains("mdr-math-pending")) continue;
      if (node.getBoundingClientRect().top > limit) break;
      mathQueue.add(node);
    }
    requestMath();
  }
  doc.addEventListener("scroll", () => {
    if (mathCheckScheduled || !mathNodes.length) return;
    mathCheckScheduled = true;
    setTimeout(() => { mathCheckScheduled = false; checkMath(); }, 100);
  }, { passive: true, capture: true });
  // Blocks above the view holding math about to render, with their heights: when the math
  // renders they may change height, and the view is moved by as much so it doesn't jump.
  // (Hit-testing for the block at the top of the view took seconds on a 10 MB page.)
  function blocksAbove(nodes) {
    const blocks = new Map();
    for (const node of nodes) {
      const block = node.closest("[data-line]") || node;
      if (blocks.has(block)) continue;
      const rect = block.getBoundingClientRect();
      if (rect.top < 0) blocks.set(block, rect.height);
    }
    return blocks;
  }
  function requestMath() {
    if (mathInFlight || !mathQueue.size) return;
    const batch = [];
    for (const node of mathQueue) { batch.push(node); if (batch.length >= 150) break; }
    for (const node of batch) mathQueue.delete(node);
    mathInFlight = true;
    const items = batch.map((node) => ({ tex: node.getAttribute("data-tex") || "", display: node.classList.contains("mdr-math-display") }));
    Promise.resolve(mathHandler.postMessage({ items })).then((results) => {
      if (!Array.isArray(results)) return;
      const t0 = performance.now();
      const above = blocksAbove(batch);
      batch.forEach((node, i) => {
        const html = results[i];
        if (typeof html !== "string" || !node.isConnected) return;
        node.innerHTML = html; // sanitized MathML from the app's renderer
        node.classList.remove("mdr-math-pending");
        node.removeAttribute("data-tex");
      });
      let moved = 0;
      for (const [block, height] of above) if (block.isConnected) moved += block.getBoundingClientRect().height - height;
      if (Math.abs(moved) >= 1) window.scrollBy(0, moved);
      if (findState) refreshFindHighlights();
      const ms = performance.now() - t0;
      mathStats.batches++; mathStats.nodes += batch.length; mathStats.ms += ms; mathStats.max = Math.max(mathStats.max, ms);
    }).catch(() => {}).finally(() => { mathInFlight = false; checkMath(); });
  }
  const ask = (message) => tableHandler ? tableHandler.postMessage(message) : Promise.resolve(null);
  let editing = null;      // { cell, line, row, col, original, html }
  let pendingFocus = null; // { line, row, col } to start editing after the next update

  const cellPosition = (cell) => {
    const table = cell.closest("table");
    const root = content();
    if (!table || !root || !root.contains(table)) return null;
    const line = parseInt(table.getAttribute("data-line"), 10);
    if (!(line > 0)) return null;
    const tr = cell.parentElement;
    const row = Array.prototype.indexOf.call(table.rows, tr);
    const col = Array.prototype.indexOf.call(tr.cells, cell);
    return row < 0 || col < 0 ? null : { table, line, row, col };
  };
  const findTable = (line) => {
    const root = content();
    return root ? root.querySelector('table[data-line="' + line + '"]') : null;
  };
  const cellAt = (table, row, col) => (table && table.rows[row] && table.rows[row].cells[col]) || null;

  const beginEdit = async (cell, carryText) => {
    const pos = cellPosition(cell);
    if (!pos || (editing && editing.cell === cell)) return;
    if (editing) await commit();
    const source = await ask({ type: "cellSource", line: pos.line, row: pos.row, col: pos.col });
    if (typeof source !== "string" || editing) return;
    // The preview may have re-rendered while we waited: find the same cell again.
    if (!cell.isConnected) cell = cellAt(findTable(pos.line), pos.row, pos.col);
    if (!cell) return;
    if (pendingFocus && pendingFocus.line === pos.line && pendingFocus.row === pos.row && pendingFocus.col === pos.col) {
      pendingFocus = null;
    }
    enterEdit(cell, pos, source, carryText != null ? carryText : source);
  };

  // Puts `cell` in edit mode showing `text` (its markdown source is `source`), caret at the end.
  const enterEdit = (cell, pos, source, text) => {
    editing = { cell, line: pos.line, row: pos.row, col: pos.col, original: source, html: cell.innerHTML };
    cell.textContent = text;
    cell.setAttribute("contenteditable", "plaintext-only");
    cell.classList.add("mdr-editing");
    cell.focus();
    const range = doc.createRange();
    range.selectNodeContents(cell);
    range.collapse(false);
    const selection = window.getSelection();
    selection.removeAllRanges();
    selection.addRange(range);
  };

  const finish = (e, restore) => {
    e.cell.removeAttribute("contenteditable");
    e.cell.classList.remove("mdr-editing");
    if (restore) e.cell.innerHTML = e.html; // unchanged: show the rendered cell again
  };

  const commit = async () => {
    if (!editing) return false;
    const e = editing;
    editing = null;
    const text = e.cell.innerText.replace(/[\r\n]+/g, " ").trim();
    const changed = text !== e.original.trim();
    finish(e, !changed);
    if (changed) await ask({ type: "setCell", line: e.line, row: e.row, col: e.col, text });
    return changed;
  };

  const cancel = () => {
    if (!editing) return;
    const e = editing;
    editing = null;
    finish(e, true);
  };

  const move = async (delta) => {
    if (!editing) return;
    const { line, row, col, cell } = editing;
    const table = cell.closest("table");
    const width = table.rows[0] ? table.rows[0].cells.length : 1;
    let index = row * width + col + delta;
    const rowCount = table.rows.length;
    await commit();
    if (index < 0) return;
    if (index >= rowCount * width) {
      await ask({ type: "addRow", line });
      pendingFocus = { line, row: rowCount, col: 0 };
      return;
    }
    const target = { line, row: Math.floor(index / width), col: index % width };
    pendingFocus = target; // survives a re-render
    const next = cellAt(findTable(line), target.row, target.col);
    if (next) beginEdit(next);
  };

  doc.addEventListener("keydown", (event) => {
    if (!editing || event.target !== editing.cell) return;
    if (event.key === "Tab") { event.preventDefault(); move(event.shiftKey ? -1 : 1); }
    else if (event.key === "Enter") { event.preventDefault(); commit(); }
    else if (event.key === "Escape") { event.preventDefault(); cancel(); }
  }, true);

  doc.addEventListener("focusout", (event) => {
    if (editing && event.target === editing.cell) commit();
  }, true);

  let pending = null; // pieces of a large page being handed over (receivePart)
  // ---- Find highlights in the preview ---------------------------------------------
  // The app draws every find match (and the current one) from rectangles WebKit reports for
  // the page as it was when the search ran. When the page's content is replaced (a background
  // reload, a re-render after an edit) or reflows (math, diagrams), those rectangles are stale,
  // so the matches are found again here, in the new content. The current match is the new
  // match nearest to where the old current match was, mapped through the text change.
  // (The same rules as FindMatchLogic.swift.)
  let findState = null; // { query, caseInsensitive, matching, current: offset|null, text, matches }
  let findRefreshQueued = false;
  const CURRENT_BOX = "position:absolute;border-radius:4px;background:rgba(255,149,0,0.55);box-shadow:0 0 0 2px rgba(230,120,0,0.9)";

  // The content's text nodes in order, with where each starts in the joined text (UTF-16).
  function pageText() {
    const root = content();
    const nodes = [];
    let text = "";
    if (!root) return { nodes, text };
    const walker = doc.createTreeWalker(root, NodeFilter.SHOW_TEXT);
    let node;
    while ((node = walker.nextNode())) {
      nodes.push({ node, start: text.length });
      text += node.nodeValue;
    }
    return { nodes, text };
  }

  function nodeAt(index, nodes) {
    let lo = 0, hi = nodes.length - 1;
    while (lo < hi) {
      const mid = (lo + hi + 1) >> 1;
      if (nodes[mid].start <= index) lo = mid; else hi = mid - 1;
    }
    return nodes[lo];
  }

  function rangeFor(start, end, nodes) {
    if (!nodes.length) return null;
    const a = nodeAt(start, nodes), b = nodeAt(Math.max(start, end - 1), nodes);
    const range = doc.createRange();
    try {
      range.setStart(a.node, start - a.start);
      range.setEnd(b.node, end - b.start);
    } catch (_) { return null; }
    return range;
  }

  const wordChar = /[\p{L}\p{N}_]/u;
  function isWordAt(text, i) {
    if (i < 0 || i >= text.length) return false;
    let c = text[i];
    const code = text.charCodeAt(i);
    if (code >= 0xDC00 && code <= 0xDFFF && i > 0) c = text.slice(i - 1, i + 1);
    else if (code >= 0xD800 && code <= 0xDBFF && i + 1 < text.length) c = text.slice(i, i + 2);
    return wordChar.test(c);
  }

  // Case- and accent-folded text, for a search that ignores case: WebKit's own find then also
  // ignores accents (it compares at the collator's primary strength), so "cafe" finds "Café".
  // `startAt(i)` is where the folded text's unit i came from in `s`. Runs without accents fold one
  // unit for one (a 10 MB page is mostly such runs); other characters are decomposed, their accents
  // dropped.
  const combiningMark = /^\p{M}$/u;
  function foldedWithMap(s) {
    if (!/[^\x00-\x7F]/.test(s)) return { text: s.toLowerCase(), startAt: (i) => i };
    const parts = [], segments = []; // [start in the folded text, start in s, per-unit starts or null]
    const runs = /[\x00-\x7F]+|[^\x00-\x7F]+/g;
    let folded = 0, run;
    while ((run = runs.exec(s))) {
      const chunk = run[0];
      const lower = chunk.toLowerCase();
      if (chunk.charCodeAt(0) < 0x80 ||
          (lower.length === chunk.length && lower.normalize("NFD") === lower && !/\p{M}/u.test(lower))) {
        // ASCII, or characters with no accent to drop (dashes, quotes, emoji…): one unit for one.
        parts.push(lower);
        const previous = segments[segments.length - 1];
        if (!previous || previous[2]) segments.push([folded, run.index, null]);
        folded += chunk.length;
        continue;
      }
      const starts = [];
      let out = "";
      for (let k = 0; k < chunk.length;) {
        const width = chunk.codePointAt(k) > 0xFFFF ? 2 : 1;
        const ch = chunk.slice(k, k + width);
        let f = ch.normalize("NFD").replace(/\p{M}/gu, "").toLowerCase();
        if (!f && !combiningMark.test(ch)) f = ch;
        for (let j = 0; j < f.length; j++) starts.push(run.index + k);
        out += f;
        k += width;
      }
      parts.push(out);
      segments.push([folded, run.index, starts]);
      folded += out.length;
    }
    const startAt = (i) => {
      let lo = 0, hi = segments.length - 1;
      while (lo < hi) {
        const mid = (lo + hi + 1) >> 1;
        if (segments[mid][0] <= i) lo = mid; else hi = mid - 1;
      }
      const [f, o, starts] = segments[lo];
      return starts ? starts[i - f] : o + (i - f);
    };
    return { text: parts.join(""), startAt };
  }

  function isMarkAt(text, i) {
    return i < text.length && combiningMark.test(String.fromCodePoint(text.codePointAt(i)));
  }

  // Non-overlapping matches of `query` in `text`, in order: [{ start, end }] (offsets in `text`).
  // A match never ends between a letter and its accent: ignoring case, the accent is part of the
  // match ("cafe" finds "cafe\u0301" whole); matching case, it's no match, as in WebKit.
  function findInText(text, query, caseInsensitive, matching) {
    const result = [];
    if (!query) return result;
    let hay = text, q = query, startAt = (i) => i;
    if (caseInsensitive) {
      const f = foldedWithMap(text);
      hay = f.text; startAt = f.startAt;
      q = foldedWithMap(query).text;
      if (!q) return result;
    }
    let from = 0;
    while (from + q.length <= hay.length) {
      const at = hay.indexOf(q, from);
      if (at < 0) break;
      from = at + q.length;
      const start = startAt(at);
      const last = startAt(at + q.length - 1);
      let end = caseInsensitive ? last + (text.codePointAt(last) > 0xFFFF ? 2 : 1) : at + q.length;
      if (isMarkAt(text, end)) {
        if (!caseInsensitive) continue;
        while (isMarkAt(text, end)) end += text.codePointAt(end) > 0xFFFF ? 2 : 1;
      }
      const startsWord = start === 0 || !isWordAt(text, start - 1);
      const endsWord = end >= text.length || !isWordAt(text, end);
      const ok = matching === 1 ? startsWord : matching === 3 ? endsWord : matching === 2 ? startsWord && endsWord : true;
      if (ok) result.push({ start, end });
    }
    return result;
  }

  function commonAffixes(a, b) {
    const limit = Math.min(a.length, b.length);
    let prefix = 0;
    while (prefix < limit && a.charCodeAt(prefix) === b.charCodeAt(prefix)) prefix++;
    if (prefix > 0 && prefix < limit) {
      const c = a.charCodeAt(prefix - 1);
      if (c >= 0xD800 && c <= 0xDBFF) prefix--;
    }
    let suffix = 0;
    while (suffix < limit - prefix && a.charCodeAt(a.length - 1 - suffix) === b.charCodeAt(b.length - 1 - suffix)) suffix++;
    if (suffix > 0 && suffix < limit - prefix) {
      const c = a.charCodeAt(a.length - suffix);
      if (c >= 0xDC00 && c <= 0xDFFF) suffix--;
    }
    return { prefix, suffix };
  }

  function mapOffset(offset, oldText, newText) {
    const { prefix, suffix } = commonAffixes(oldText, newText);
    if (offset <= prefix) return offset;
    const oldEnd = oldText.length - suffix, newEnd = newText.length - suffix;
    if (offset >= oldEnd) return offset + (newEnd - oldEnd);
    return newEnd;
  }

  function nearestMatch(offset, matches) {
    let best = -1;
    matches.forEach((m, i) => {
      if (best < 0 || Math.abs(m.start - offset) < Math.abs(matches[best].start - offset)) best = i;
    });
    return best;
  }

  // The match (index) under a highlight box WebKit reported, or -1.
  function matchUnderBox(box, page, matches) {
    const x = box[0] + Math.min(3, box[2] / 2), y = box[1] + box[3] / 2;
    let pos = null;
    if (doc.caretPositionFromPoint) {
      const p = doc.caretPositionFromPoint(x - window.scrollX, y - window.scrollY);
      if (p && p.offsetNode && p.offsetNode.nodeType === 3) pos = { node: p.offsetNode, offset: p.offset };
    } else if (doc.caretRangeFromPoint) {
      const p = doc.caretRangeFromPoint(x - window.scrollX, y - window.scrollY);
      if (p && p.startContainer.nodeType === 3) pos = { node: p.startContainer, offset: p.startOffset };
    }
    if (!pos) return -1;
    const entry = page.nodes.find((e) => e.node === pos.node);
    if (!entry) return -1;
    const offset = entry.start + pos.offset;
    let inside = matches.findIndex((m) => m.start <= offset && offset < m.end);
    if (inside >= 0) return inside;
    // Just past the match's end (the point is at the box's left edge plus a little).
    inside = matches.findIndex((m) => m.end === offset);
    return inside;
  }

  function findLayer() {
    let layer = getById.call(doc, "mdr-find-layer");
    if (!layer) {
      layer = doc.createElement("div");
      layer.id = "mdr-find-layer";
      layer.style.cssText = "position:absolute;left:0;top:0;width:0;height:0;pointer-events:none;z-index:2147483646";
      doc.documentElement.appendChild(layer);
    }
    return layer;
  }

  function unionOf(rects) {
    return rects.reduce((u, r) => ({
      left: Math.min(u.left, r.left), top: Math.min(u.top, r.top),
      right: Math.max(u.right, r.right), bottom: Math.max(u.bottom, r.bottom),
    }), { left: Infinity, top: Infinity, right: -Infinity, bottom: -Infinity });
  }

  function boxStyle(rect, pad) {
    return `position:absolute;left:${rect.left + window.scrollX - pad}px;top:${rect.top + window.scrollY - pad}px;` +
      `width:${rect.width + 2 * pad}px;height:${rect.height + 2 * pad}px;`;
  }

  // Draws the matches from ranges in the page; `boxes` (WebKit's rectangles) are used instead
  // when given.
  function drawFindHighlights(page, boxes) {
    const state = findState;
    if (!state || (!state.matches.length && !boxes)) {
      const old = getById.call(doc, "mdr-find-layer");
      if (old) old.remove();
      return;
    }
    const layer = findLayer();
    const children = [];
    const add = (rects, pad, style, id) => {
      rects.forEach((r) => {
        if (!(r.width > 0 || r.height > 0)) return;
        const box = doc.createElement("div");
        if (id) box.id = id;
        box.style.cssText = boxStyle(r, pad) + style;
        children.push(box);
      });
    };
    if (boxes) {
      boxes.forEach(([x, y, w, h]) => {
        const box = doc.createElement("div");
        box.style.cssText = `position:absolute;left:${x - 1}px;top:${y - 1}px;width:${w + 2}px;height:${h + 2}px;` +
          "border-radius:3px;background:rgba(255,212,0,0.40)";
        children.push(box);
      });
    } else {
      state.matches.forEach((m) => {
        const range = rangeFor(m.start, m.end, page.nodes);
        if (range) add(Array.from(range.getClientRects()), 1, "border-radius:3px;background:rgba(255,212,0,0.40)");
      });
    }
    if (state.current !== null && state.matches[state.current]) {
      const m = state.matches[state.current];
      const range = rangeFor(m.start, m.end, page.nodes);
      if (range) {
        const rects = Array.from(range.getClientRects());
        if (rects.length) {
          const union = unionOf(rects);
          add([{ left: union.left, top: union.top, width: union.right - union.left, height: union.bottom - union.top }],
              2, "border-radius:4px;background:rgba(255,149,0,0.55);box-shadow:0 0 0 2px rgba(230,120,0,0.9)", "mdr-find-current");
        }
      }
    }
    layer.replaceChildren(...children);
  }

  // Picks the current match among `matches` (in `page`): the same one if the text is unchanged,
  // otherwise the new match nearest to where the old current match was, mapped through the change.
  function pickCurrent(state, page, matches) {
    if (!state.hadCurrent || !matches.length) return null;
    if (state.text === page.text && state.current !== null && state.current < matches.length) return state.current;
    const i = nearestMatch(mapOffset(state.currentOffset, state.text, page.text), matches);
    return i >= 0 ? i : null;
  }

  function rememberCurrent(state, page, matches, current) {
    state.current = current;
    if (current !== null) {
      state.hadCurrent = true;
      state.currentOffset = matches[current].start;
      state.text = page.text;
    } else if (matches.length || !state.hadCurrent) {
      // Matches, none current: nothing to remember. No matches: keep the old position.
      state.text = page.text;
    }
  }

  // Finds the matches again in the current content and redraws them.
  function refreshFindHighlights() {
    if (!findState) return;
    const page = pageText();
    const state = findState;
    const matches = findInText(page.text, state.query, state.caseInsensitive, state.matching);
    const current = pickCurrent(state, page, matches);
    state.matches = matches;
    rememberCurrent(state, page, matches, current);
    drawFindHighlights(page, null);
  }

  function queueFindRefresh() {
    if (!findState || findRefreshQueued) return;
    findRefreshQueued = true;
    requestAnimationFrame(() => {
      findRefreshQueued = false;
      refreshFindHighlights();
    });
  }
  window.addEventListener("resize", queueFindRefresh);

  const api = {
    // shift (optional, for external reloads): { after, delta } — source lines after `after`
    // moved by `delta`; the block at the top of the view stays at the top.
    update(html, shift) {
      const container = content();
      if (!container) return false;
      let anchor = null;
      if (shift) {
        for (const node of querySelectorAll.call(doc, "#mdr-content [data-line]")) {
          const top = node.getBoundingClientRect().top;
          if (top >= -1) { anchor = { line: parseInt(node.getAttribute("data-line"), 10), top }; break; }
        }
      }
      // Keep an in-progress cell edit across re-renders.
      const carry = editing ? { line: editing.line, row: editing.row, col: editing.col, text: editing.cell.innerText,
                                original: editing.original } : null;
      editing = null;
      // See .mdr-large in preview.css.
      container.classList.toggle("mdr-large", html.length > 2000000);
      // A selection left in the page (e.g. by Find) made replacing a large page very slow in WebKit.
      const selection = window.getSelection();
      if (selection && selection.rangeCount) selection.removeAllRanges();
      container.innerHTML = html;
      observeMath();
      if (anchor && anchor.line > 0) {
        const line = anchor.line > shift.after ? anchor.line + shift.delta : anchor.line;
        let best = null;
        for (const node of querySelectorAll.call(doc, "#mdr-content [data-line]")) {
          const n = parseInt(node.getAttribute("data-line"), 10);
          if (n <= line && (!best || n > best.n)) best = { node, n };
        }
        if (best) window.scrollBy(0, best.node.getBoundingClientRect().top - anchor.top);
      }
      if (findState) refreshFindHighlights();
      const target = carry || pendingFocus;
      if (target) {
        const cell = cellAt(findTable(target.line), target.row, target.col);
        if (!cell) pendingFocus = null;
        // The cell being edited carries on at once (its source is already known): asking the app
        // for it again left a moment with no cell in edit mode, and keys typed then were lost.
        else if (carry && target === carry) enterEdit(cell, carry, carry.original, carry.text);
        else beginEdit(cell, null);
      }
      return true;
    },

    // A very large page arrives in pieces (so handing it over never holds up the app): each
    // piece is kept until the last one, then the page is updated with them joined.
    receivePart(id, index, part) {
      if (!pending || pending.id !== id) pending = { id, parts: [] };
      pending.parts[index] = part;
      return true;
    },
    updateFromParts(id, count, shift) {
      if (!pending || pending.id !== id || pending.parts.length !== count) { pending = null; return false; }
      const html = pending.parts.join("");
      pending = null;
      return api.update(html, shift);
    },

    mathStats() { return mathStats; },

    // Finished diagrams replace their placeholders in place (items: [{key, html}], made by
    // the app's sanitizer), so the rest of the page is left alone.
    replaceDiagrams(items) {
      let replaced = 0;
      for (const item of items) {
        const old = doc.querySelector('[data-diagram-key="' + item.key + '"]');
        if (!old) continue;
        const template = doc.createElement("template");
        template.innerHTML = item.html;
        const node = template.content.firstElementChild;
        if (!node) continue;
        const line = old.getAttribute("data-line");
        if (line) node.setAttribute("data-line", line);
        old.replaceWith(node);
        replaced++;
      }
      if (replaced && findState) refreshFindHighlights();
      return replaced;
    },

    // Scroll so that the given (fractional) source line is at the top.
    scrollToLine(line) {
      const nodes = querySelectorAll.call(doc, "#mdr-content [data-line]");
      let before = null, after = null;
      for (const node of nodes) {
        const n = parseInt(node.getAttribute("data-line"), 10);
        if (!(n > 0)) continue;
        if (n <= line) {
          if (!before || n >= before.line) before = { node, line: n };
        } else if (!after || n < after.line) {
          after = { node, line: n };
        }
      }
      const top = (node) => node.getBoundingClientRect().top + window.scrollY;
      let y = 0;
      if (before) {
        y = top(before.node);
        if (after && after.line > before.line) {
          const fraction = (line - before.line) / (after.line - before.line);
          y += (top(after.node) - y) * Math.max(0, Math.min(1, fraction));
        }
        y -= 16;
      }
      window.scrollTo(0, Math.max(0, y));
    },

    // Briefly highlights the blocks covering source lines first…last (changed on disk).
    // With Reduce Motion the CSS shows nothing: the content just updates.
    flash(first, last) {
      const root = content();
      if (!root) return 0;
      const nodes = Array.from(querySelectorAll.call(doc, "#mdr-content [data-line]"));
      let picked = nodes.filter((n) => {
        const line = parseInt(n.getAttribute("data-line"), 10);
        return line >= first && line <= last;
      });
      if (picked.length === 0) {
        // The change is inside a block that starts earlier (a long paragraph, a table row…).
        let best = null;
        for (const n of nodes) {
          const line = parseInt(n.getAttribute("data-line"), 10);
          if (line <= first && (!best || line >= parseInt(best.getAttribute("data-line"), 10))) best = n;
        }
        if (best) picked = [best];
      }
      // Outermost blocks only (a list, not each of its items as well).
      picked = picked.filter((n) => !picked.some((other) => other !== n && other.contains(n)));
      for (const n of picked) {
        n.classList.remove("mdr-changed");
        void n.offsetWidth; // restart the animation if it's already running
        n.classList.add("mdr-changed");
        setTimeout(() => n.classList.remove("mdr-changed"), 1700);
      }
      return picked.length;
    },

    // The preview's find highlights, as the app draws them from WebKit's matches (page
    // rectangles; `current` is the current match's, or null). Kept so they can be found again
    // when the content changes (see findState).
    setFindHighlights(boxes, current, query, caseInsensitive, matching) {
      const layer = getById.call(doc, "mdr-find-layer");
      if (!query) {
        // Nothing is searched (the field is empty, or the bar closed).
        findState = null;
        if (layer) layer.remove();
        return;
      }
      const page = pageText();
      const previous = findState && findState.query === query ? findState : null;
      if (!boxes.length) {
        // No matches now, but the search goes on: keep it (and where the current match was), so
        // matches that come with a later change to the content are highlighted.
        if (layer) layer.remove();
        if (previous) { previous.matches = []; previous.current = null; return; }
        findState = { query, caseInsensitive, matching, matches: [], text: page.text, current: null,
                      currentOffset: 0, hadCurrent: false };
        return;
      }
      const matches = findInText(page.text, query, caseInsensitive, matching);
      const state = { query, caseInsensitive, matching, matches, text: page.text, current: null,
                      currentOffset: 0, hadCurrent: false };
      // The same search's matches again (WebKit reports them anew): keep the current match.
      let index = previous ? pickCurrent(previous, page, matches) : null;
      if (previous && index === null && previous.hadCurrent && !matches.length) {
        state.hadCurrent = true;
        state.currentOffset = previous.currentOffset;
        state.text = previous.text;
      }
      if (current) {
        const i = matchUnderBox(current, page, matches);
        if (i >= 0) index = i;
      }
      findState = state;
      rememberCurrent(state, page, matches, index);
      // WebKit's list can be short of the page's own: the current match alone (setCurrentFindMatch
      // when it comes first), or rectangles WebKit didn't report for every match. The page's text
      // is the authority then: draw every match from it, so none goes unmarked and the app never
      // has to redraw them.
      drawFindHighlights(page, boxes.length < matches.length ? null : boxes);
    },

    // The current find match (page rectangle): marked, and scrolled into view, a third of the
    // way down (unless it's in view already).
    setCurrentFindMatch(current, query, caseInsensitive, matching) {
      if (query && (!findState || findState.query !== query)) api.setFindHighlights([current], null, query, caseInsensitive, matching);
      // Into view first: the match is found under the rectangle by hit-testing, which only
      // reaches what's on screen (Find Next often goes to a match far down the page).
      const view = window.innerHeight;
      if (current[1] < window.scrollY + 24 || current[1] + current[3] > window.scrollY + view - 24) {
        window.scrollTo(window.scrollX, Math.max(0, current[1] - view / 3));
      }
      const state = findState;
      const page = pageText();
      let rects = null;
      if (state && query) {
        const i = matchUnderBox(current, page, state.matches);
        if (i >= 0) {
          state.current = i;
          state.currentOffset = state.matches[i].start;
          state.hadCurrent = true;
          state.text = page.text;
          const m = state.matches[i];
          const range = rangeFor(m.start, m.end, page.nodes);
          if (range) rects = Array.from(range.getClientRects());
        }
      }
      const layer = getById.call(doc, "mdr-find-layer");
      if (layer) {
        const old = getById.call(doc, "mdr-find-current");
        if (old) old.remove();
        // The match's own text when it's known, so the mark sits on the words.
        let [x, y, w, h] = current;
        if (rects && rects.length) {
          const u = unionOf(rects);
          [x, y, w, h] = [u.left + window.scrollX, u.top + window.scrollY, u.right - u.left, u.bottom - u.top];
        }
        const box = doc.createElement("div");
        box.id = "mdr-find-current";
        box.style.cssText = `position:absolute;left:${x - 2}px;top:${y - 2}px;width:${w + 4}px;height:${h + 4}px;` + CURRENT_BOX;
        layer.appendChild(box);
      }
    },

    snapshot() {
      const container = content();
      return {
        text: container ? container.innerText : "",
        html: container ? container.innerHTML : "",
        title: doc.title,
        scripts: querySelectorAll.call(doc, "script").length,
      };
    },
  };
  Object.freeze(api);
  Object.defineProperty(window, "__mdr", { value: api, writable: false, configurable: false });

  doc.addEventListener("click", (event) => {
    const target = event.target;
    if (!target || target.nodeType !== 1) return;

    if (target.tagName === "INPUT" && target.type === "checkbox" &&
        target.classList.contains("task-list-item-checkbox")) {
      const line = parseInt(target.getAttribute("data-task-line"), 10);
      if (line > 0) post({ type: "toggleTask", line, checked: !!target.checked });
      return;
    }

    const cell = target.closest("td, th");
    if (cell && !target.closest("a[href], input") && cellPosition(cell)) {
      if (!editing || editing.cell !== cell) { event.preventDefault(); beginEdit(cell); }
      return;
    }

    const anchor = target.closest("a[href]");
    if (anchor) {
      const href = anchor.getAttribute("href") || "";
      if (href.startsWith("#")) {
        event.preventDefault();
        let id = href.slice(1);
        try { id = decodeURIComponent(id); } catch (_) {}
        const el = getById.call(doc, id) || doc.getElementsByName(id)[0];
        if (el) el.scrollIntoView({ block: "start" });
      }
    }
  }, true);

  post({ type: "ready" });
})();
