import Foundation

/// A script that every reader page runs in the tests: it keeps a log of what the page did
/// (scroll events with scrollY and the document's height, DOM mutations, loads, fonts, resizes) and
/// sets window.mdrBounced when the page scrolls back to the top after being scrolled down. A test
/// prints the log (SCROLL-TRACE) when a position is off or the page bounced: it says what happened
/// just before the jump, to tell the page's own layout from a scroll sent to it from outside.
enum ScrollTracer {
    static let script = #"""
(function () {
  const t0 = performance.now();
  const log = window.mdrTrace = [];
  let cause = "", causeAt = -1e9, peak = 0;
  window.mdrBounced = false;
  const viewports = window.mdrViewports = {};
  const stamp = () => (performance.now() - t0).toFixed(0) + "ms";
  const rec = (kind, extra) => {
    const y = Math.round(window.scrollY);
    viewports[window.innerHeight] = (viewports[window.innerHeight] || 0) + 1;
    if (log.length > 600) log.shift();
    const recent = (kind === "scroll" && performance.now() - causeAt < 150) ? " after[" + cause + "]" : "";
    log.push(stamp() + " " + kind + " y=" + y + " h=" + document.documentElement.scrollHeight + " vh=" + window.innerHeight + (extra ? " " + extra : "") + recent);
    if (kind === "scroll") {
      peak = Math.max(peak, y);
      if (peak > 100 && y < 2) window.mdrBounced = true;
    }
  };
  const note = (c) => { cause = c; causeAt = performance.now(); };
  new MutationObserver((ms) => {
    const m = ms[0];
    note("mutation " + m.type + " " + (m.target.nodeName || "") + (m.attributeName ? " @" + m.attributeName : "") + " x" + ms.length);
    rec("mutation", "x" + ms.length);
  }).observe(document, { subtree: true, childList: true, attributes: true, characterData: true });
  document.addEventListener("load", (e) => { note("load " + (e.target.nodeName || "")); rec("load", e.target.nodeName); }, true);
  document.addEventListener("error", (e) => { note("error " + (e.target.nodeName || "")); rec("error", e.target.nodeName); }, true);
  window.addEventListener("scroll", () => rec("scroll"), { passive: true });
  window.addEventListener("resize", () => { note("resize"); rec("resize"); });
  document.addEventListener("readystatechange", () => rec("readystate", document.readyState));
  if (document.fonts) document.fonts.addEventListener("loadingdone", () => { note("fonts"); rec("fonts"); });
  document.addEventListener("DOMContentLoaded", () => {
    new ResizeObserver(() => { note("resize-observer"); rec("height"); }).observe(document.documentElement);
    // The body's padding at the page's first layout, and when env(safe-area-inset-top) reaches the page.
    const bodyStyle = getComputedStyle(document.body);
    window.mdrFirstPadding = [parseFloat(bodyStyle.paddingTop), parseFloat(bodyStyle.paddingBottom)];
    const probe = document.createElement("div");
    probe.style.cssText = "position:absolute;visibility:hidden;pointer-events:none;padding-top:env(safe-area-inset-top)";
    document.body.appendChild(probe);
    window.mdrEnvFirst = parseFloat(getComputedStyle(probe).paddingTop);
    let frames = 0;
    const watchEnv = () => {
      if (parseFloat(getComputedStyle(probe).paddingTop) > 0) { window.mdrEnvArrived = Math.round(performance.now() - t0); return; }
      if (++frames < 900) requestAnimationFrame(watchEnv);
    };
    watchEnv();
  });
})();
"""#
}
