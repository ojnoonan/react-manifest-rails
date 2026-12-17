/* react-manifest-rails hot swap client (dev only). Plain ES5, no build step. */
(function (w) {
  if (w.ReactManifestHot) return;

  var overlay = w.__rmOverlay; // error_overlay.js, served in front of this file
  var BASE = ((overlay && overlay.base) || "") + "/__react_manifest/changes";

  function reload() { w.location.reload(); }

  // Sprockets pipeline, react_ujs 3.3: roots live in ReactRailsUJS.roots (React 18, found via findOrCreateRoot);
  // a Turbolinks-permanent element is cached in ReactRailsUJS.components[data-react-cache-id].
  function rerender() {
    if (w.ReactManifest) return w.ReactManifest.rerender(); // native pipeline: one root, the runtime re-resolves
    var U = w.ReactRailsUJS;
    var nodes = U.findDOMNodes();
    for (var i = 0; i < nodes.length; i++) {
      var node = nodes[i];
      if (node.getAttribute("data-hydrate")) continue;
      var cacheId = node.getAttribute(U.CACHE_ID_ATTR);
      if (cacheId) delete U.components[cacheId];
      var ctor = U.getConstructor(node.getAttribute(U.CLASS_NAME_ATTR));
      if (!ctor) throw new Error("component not found: " + node.getAttribute(U.CLASS_NAME_ATTR));
      var props = node.getAttribute(U.PROPS_ATTR);
      U.findOrCreateRoot(node).render(w.React.createElement(ctor, props ? JSON.parse(props) : null));
    }
  }

  function swapCss(href) {
    var key = function (h) { return h.split("?")[0].replace(/-[0-9a-f]{20,}\.css$/, ".css"); };
    var links = w.document.querySelectorAll('link[rel="stylesheet"]');
    for (var i = 0; i < links.length; i++) {
      if (key(links[i].getAttribute("href")) !== key(href)) continue;
      var old = links[i];
      var fresh = old.cloneNode();
      fresh.onload = function () { if (old.parentNode) old.parentNode.removeChild(old); };
      fresh.setAttribute("href", href);
      old.parentNode.insertBefore(fresh, old.nextSibling);
    }
  }

  function apply(events) {
    var swapped = [];
    try {
      for (var i = 0; i < events.length; i++) {
        var ev = events[i];
        if (ev.kind === "reload") return reload();
        if (ev.kind === "error") overlay.syntax(ev);
        else if (ev.kind === "css") swapCss(ev.href);
        else if (ev.kind === "js") {
          // A file this page never ran (native pipeline: its id is in __rmR) is none of its business.
          if (ev.id && (w.__rmR || []).indexOf(ev.id) < 0) continue;
          (0, eval)(ev.source + "\n//# sourceURL=" + ev.path); // errors name the file, not "<anonymous>"
          swapped.push(ev.path);
        }
      }
      // Cleared before the rerender, which reports whatever is still broken.
      swapped.forEach(overlay.clearFile);
      if (swapped.length) rerender();
    } catch (e) {
      if (w.console) w.console.error("[react-manifest] hot swap failed, reloading", e);
      reload();
    }
  }

  function poll(since) {
    var xhr = new XMLHttpRequest();
    var retry = function () { w.setTimeout(function () { poll(since); }, 2000); };
    xhr.open("GET", BASE + (since === null ? "" : "?since=" + since));
    xhr.onerror = retry;
    xhr.onload = function () {
      if (xhr.status !== 200) return retry();
      var data;
      try { data = JSON.parse(xhr.responseText); } catch (e) { return retry(); } // a proxy's page while the server restarts
      if (since !== null && data.seq < since) return reload();
      apply(data.events);
      poll(data.seq);
    };
    xhr.send();
  }

  w.ReactManifestHot = { apply: apply, rerender: rerender, report: overlay.report };
  // Files this page was served that do not compile (native pipeline), and those a Turbolinks visit adds later.
  (w.__rmErrors || []).forEach(overlay.syntax);
  w.__rmErrors = { push: overlay.syntax };
  if (typeof XMLHttpRequest !== "undefined") poll(null);
})(typeof window !== "undefined" ? window : this);
