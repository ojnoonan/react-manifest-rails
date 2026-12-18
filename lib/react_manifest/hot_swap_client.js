/* react-manifest-rails hot swap client (dev only). Plain ES5, no build step. */
(function (w) {
  if (w.ReactManifestHot) return;

  var script = w.document && w.document.currentScript; // only set while this file runs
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

  // ActionCable spoken by hand (no JS library): one WebSocket in place of the long-poll. Anything that stops it
  // working before it ever subscribed hands over to poll(), for good.
  function cable(path) {
    var last = null, everConfirmed = false, done = false, ws;
    var url = /^wss?:/.test(path) ? path : (/^https?:/.test(path) ? path.replace(/^http/, "ws") :
      (w.location.protocol === "https:" ? "wss://" : "ws://") + w.location.host + path);
    function fallback() {
      if (done) return;
      done = true;
      try { ws.close(); } catch (e) {}
      poll(last);
    }
    function message(data) {
      if (last !== null && data.seq < last) return reload(); // server restarted
      var fresh = [];
      for (var i = 0; i < data.events.length; i++) {
        if (last === null || data.events[i].seq > last) fresh.push(data.events[i]);
      }
      last = data.seq;
      apply(fresh);
    }
    function open() {
      try { ws = new w.WebSocket(url, ["actioncable-v1-json", "actioncable-unsupported"]); } catch (e) { return fallback(); }
      ws.onmessage = function (m) {
        var f;
        try { f = JSON.parse(m.data); } catch (e) { return; }
        if (f.type === "welcome") {
          ws.send(JSON.stringify({ command: "subscribe", identifier: JSON.stringify({ channel: "ReactManifest::HotSwapChannel", since: last }) }));
        } else if (f.type === "confirm_subscription") everConfirmed = true;
        else if (f.type === "reject_subscription" || (f.type === "disconnect" && f.reconnect === false)) fallback();
        else if (!f.type && f.message) message(f.message); // a ping carries a message too: its time
      };
      ws.onerror = function () { if (!everConfirmed) fallback(); };
      ws.onclose = function () {
        if (done) return;
        if (!everConfirmed) return fallback();
        w.setTimeout(open, 2000);
      };
    }
    open();
  }

  w.ReactManifestHot = { apply: apply, rerender: rerender, report: overlay.report };
  // Files this page was served that do not compile (native pipeline), and those a Turbolinks visit adds later.
  (w.__rmErrors || []).forEach(overlay.syntax);
  w.__rmErrors = { push: overlay.syntax };
  var cablePath = script && script.getAttribute && script.getAttribute("data-cable");
  if (cablePath && typeof w.WebSocket !== "undefined") cable(cablePath);
  else if (typeof XMLHttpRequest !== "undefined") poll(null);
})(typeof window !== "undefined" ? window : this);
