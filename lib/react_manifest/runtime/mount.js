/* react-manifest-rails mount runtime (native pipeline). Replaces react_ujs. Plain ES5, no build step.
 *
 * Every [data-react-class] node becomes a portal in ONE React root (#react-manifest-root), wrapped by the
 * app shell (a context provider) when the config script names one, so useContext works across all mounts.
 * Turbolinks/Turbo body swaps carry live mounts over; React state survives when class and props repeat.
 */
(function (w) {
  if (w.ReactManifest) return;

  var doc = w.document;
  var ROOT_ID = "react-manifest-root";
  var CONFIG_ID = "react-manifest-shell";
  var CLASS_ATTR = "data-react-class";
  var PROPS_ATTR = "data-react-props";
  var PERSIST_ATTR = "data-react-persist";
  var P_CLASS = "data-react-placeholder-class";
  var P_PROPS = "data-react-placeholder-props";
  var P_PERSIST = "data-react-placeholder-persist";
  var SELECTOR = "[" + CLASS_ATTR + "],[" + P_CLASS + "]";

  var mounts = [];
  var nextId = 0;
  var root = null;
  var rootNode = null;
  var gate = null;
  var Boundary = null;
  var seenScripts = [];
  var retired = false;

  function React() { return w.React; }

  // --- configuration (the script react_bundle_tag emits) ---

  function configNode() {
    var nodes = doc.querySelectorAll("script#" + CONFIG_ID);
    return nodes.length ? nodes[nodes.length - 1] : null;
  }

  function config() {
    var node = configNode();
    var props = {};
    if (node && node.textContent) {
      try { props = JSON.parse(node.textContent); } catch (e) { log("shell props are not valid JSON", e); }
    }
    return {
      shell: node && node.getAttribute("data-component"),
      turbolinks: !(node && node.getAttribute("data-turbolinks") === "false"),
      props: props
    };
  }

  function log(message, error) {
    if (w.console && w.console.error) w.console.error("[react-manifest] " + message, error || "");
  }

  // The development error overlay (error_overlay.js), absent in production.
  function overlay(error, extra) {
    if (w.ReactManifestHot && w.ReactManifestHot.report) w.ReactManifestHot.report(error, extra);
  }

  // --- component lookup: window[name], dotted path, then indirect eval for bare const/class declarations ---

  function lookup(name) {
    if (!name || !/^[A-Za-z_$][\w$]*(\.[A-Za-z_$][\w$]*)*$/.test(name)) return undefined;
    var found = w[name];
    if (!found) {
      var parts = name.split(".");
      found = w;
      for (var i = 0; i < parts.length && found; i++) found = found[parts[i]];
    }
    if (!found) {
      try { found = (0, eval)(name); } catch (e) { found = undefined; }
    }
    return found && found["default"] ? found["default"] : found; // like react_ujs: unwrap an ES module's default
  }

  // --- error boundary, one per mount, so a failing component never unmounts its neighbours ---

  function boundary() {
    if (Boundary) return Boundary;
    var Base = React().Component;
    var B = function (props) {
      Base.call(this, props);
      this.state = { error: null };
    };
    B.prototype = Object.create(Base.prototype);
    B.prototype.constructor = B;
    B.getDerivedStateFromError = function (error) { return { error: error }; };
    B.prototype.componentDidCatch = function (error, info) {
      log(this.props.name + " failed to render", error);
      this.props.mount.failed = true;
      overlay(error, { component: this.props.name, componentStack: info && info.componentStack });
    };
    B.prototype.render = function () { return this.state.error ? null : this.props.children; };
    Boundary = B;
    return B;
  }

  // --- mounts ---

  function specOf(node) {
    var className = node.getAttribute(CLASS_ATTR) || node.getAttribute(P_CLASS);
    var props = node.getAttribute(PROPS_ATTR);
    if (props === null || props === undefined) props = node.getAttribute(P_PROPS);
    props = props || "";
    var persist = node.getAttribute(PERSIST_ATTR);
    if (persist === null || persist === undefined) persist = node.getAttribute(P_PERSIST);
    return { className: className, propsJson: props, persist: persist === "true", key: className + "\u0000" + props };
  }

  function tracked(node) {
    for (var i = 0; i < mounts.length; i++) if (mounts[i].placeholder === node) return true;
    return false;
  }

  function untracked(scope) {
    var found = scope.querySelectorAll(SELECTOR);
    var out = [];
    for (var i = 0; i < found.length; i++) if (!tracked(found[i])) out.push(found[i]);
    return out;
  }

  function resolve(mount) {
    mount.error = null;
    try {
      mount.props = mount.propsJson ? JSON.parse(mount.propsJson) : {};
    } catch (e) {
      mount.error = new Error("invalid data-react-props: " + e.message);
    }
    try { mount.Component = ujs.getConstructor(mount.className); } catch (e) { mount.Component = null; mount.error = mount.error || e; } // a missed name fails to load (heal.js)
    if (!mount.Component && !mount.error) {
      mount.error = new Error("Component lookup failed for " + mount.className);
    }
    if (!mount.error) return;
    log(mount.className + " not mounted", mount.error);
    overlay(mount.error, { component: mount.className, mount: true });
  }

  function prune() { mounts = mounts.filter(function (m) { return doc.contains(m.placeholder); }); }

  function mountNodes(nodes) {
    prune(); // a Turbo Frame that loaded has replaced the nodes it held
    for (var i = 0; i < nodes.length; i++) {
      var node = nodes[i];
      var spec = specOf(node);
      if (!spec.className) continue;
      // The element itself is the placeholder (id/class/style stay): its react attributes move to ones
      // nothing else scans, so a Turbolinks cache clone of it is recognised and mounted fresh.
      node.removeAttribute(CLASS_ATTR);
      node.removeAttribute(PROPS_ATTR);
      node.removeAttribute(PERSIST_ATTR);
      node.setAttribute("data-react-placeholder", String(nextId));
      node.setAttribute(P_CLASS, spec.className);
      node.setAttribute(P_PROPS, spec.propsJson);
      if (spec.persist) node.setAttribute(P_PERSIST, "true");
      node.textContent = ""; // server-side children (a helper block) or a cached clone's old DOM
      var mount = { id: nextId++, key: spec.key, className: spec.className, propsJson: spec.propsJson,
                    persist: spec.persist, placeholder: node, props: {}, Component: null, error: null };
      resolve(mount);
      mounts.push(mount);
    }
    renderAll();
  }

  function mountAll() { if (!retired) mountNodes(untracked(doc)); }
  // Asked for by the host, so it works after retire() too: react_ujs lets a host swap the event and keep the handler.
  function mountIn(scope) { mountNodes(untracked(doc).filter(function (node) { return inScope(node, scope); })); }

  function ensureRoot() {
    if (root) return root;
    rootNode = doc.getElementById(ROOT_ID);
    if (!rootNode) {
      rootNode = doc.createElement("div");
      rootNode.setAttribute("id", ROOT_ID);
      doc.body.appendChild(rootNode);
    }
    var DOM = w.ReactDOM;
    // What react-dom/client does: the react-rails build otherwise logs a warning for every createRoot.
    var internals = DOM.__SECRET_INTERNALS_DO_NOT_USE_OR_YOU_WILL_BE_FIRED;
    if (internals) internals.usingClientEntryPoint = true;
    root = DOM.createRoot ? DOM.createRoot(rootNode) : {
      render: function (tree) { DOM.render(tree, rootNode); },
      unmount: function () { DOM.unmountComponentAtNode(rootNode); }
    };
    return root;
  }

  function portal(mount) {
    var R = React();
    var inner = mount.Component && !mount.error ? R.createElement(mount.Component, mount.props) : null;
    var tree = R.createElement(boundary(), { name: mount.className, mount: mount, key: "b" }, inner);
    return w.ReactDOM.createPortal(tree, mount.placeholder, String(mount.id));
  }

  function renderAll() {
    if (!mounts.length && !root) return;
    var R = React();
    var cfg = config();
    var portals = [];
    for (var i = 0; i < mounts.length; i++) portals.push(portal(mounts[i]));
    var shell = cfg.shell ? lookup(cfg.shell) : null;
    if (cfg.shell && !shell) log("app shell " + cfg.shell + " not found, rendering without it");
    ensureRoot().render(shell ? R.createElement(shell, cfg.props, portals) : R.createElement(R.Fragment, null, portals));
  }

  // Re-resolves every constructor (hot swap). A mount whose constructor changed remounts under a new key;
  // the rest, and the shell when unchanged, keep their state.
  function rerender() {
    if (retired && !mounts.length) return w.location.reload(); // the host's own mounter holds the roots
    for (var i = 0; i < mounts.length; i++) {
      var mount = mounts[i];
      var before = mount.Component;
      resolve(mount);
      // A failed one remounts too: the edit may be in a component below it.
      if (mount.Component !== before || mount.failed) mount.id = nextId++;
      mount.failed = false;
    }
    renderAll();
  }

  // As in react_ujs, a scope is nothing (the document), an element, or a selector for the mount nodes or an ancestor.
  function inScope(node, scope) {
    if (!scope || scope === doc) return true;
    var tops = typeof scope === "string" ? doc.querySelectorAll(scope) : [scope];
    for (var i = 0; i < tops.length; i++) if (tops[i] === node || (tops[i].contains && tops[i].contains(node))) return true;
    return false;
  }

  function unmountAll(scope) {
    mounts = mounts.filter(function (m) { return !inScope(m.placeholder, scope); });
    // Done before it returns: the caller usually empties the element next.
    if (w.ReactDOM && w.ReactDOM.flushSync) w.ReactDOM.flushSync(renderAll);
    else renderAll();
  }

  // The host has a mounter of its own (a react_wrapper around react_ujs) and asks for this one to stop, as it would
  // ask react_ujs: give every node back as the server rendered it.
  function retire() {
    if (retired) return;
    retired = true;
    for (var e = 0; e < EVENTS.length; e++) doc.removeEventListener(EVENTS[e][0], EVENTS[e][1]);
    for (var i = 0; i < mounts.length; i++) {
      var node = mounts[i].placeholder;
      node.setAttribute(CLASS_ATTR, mounts[i].className);
      node.setAttribute(PROPS_ATTR, mounts[i].propsJson);
      if (mounts[i].persist) node.setAttribute(PERSIST_ATTR, "true");
      ["data-react-placeholder", P_CLASS, P_PROPS, P_PERSIST].forEach(function (name) { node.removeAttribute(name); });
    }
    mounts = [];
    if (root) root.unmount();
    if (rootNode && rootNode.parentNode) rootNode.parentNode.removeChild(rootNode);
    root = rootNode = null;
  }

  // --- Turbolinks / Turbo ---

  function newBodyOf(event) {
    return (event.data && event.data.newBody) || (event.detail && event.detail.newBody);
  }

  // The body swap would detach every live mount. Carry the live node of each component whose class and
  // props repeat into the new body; a persistent component is also carried when only its props changed.
  function carryOver(event) {
    var newBody = newBodyOf(event);
    if (!newBody) return;
    var unclaimed = mounts.slice();
    var fresh = untracked(newBody);
    for (var n = 0; n < fresh.length; n++) {
      var node = fresh[n];
      var spec = specOf(node);
      var index = -1;
      var i;
      for (i = 0; i < unclaimed.length && index < 0; i++) if (unclaimed[i].key === spec.key) index = i;
      if (index < 0 && spec.persist) {
        for (i = 0; i < unclaimed.length && index < 0; i++) {
          if (unclaimed[i].persist && unclaimed[i].className === spec.className) index = i;
        }
      }
      if (index < 0) continue;
      var mount = unclaimed.splice(index, 1)[0];
      var live = mount.placeholder;
      // The cache clones the old body a tick after this move, so leave a static clone of the live node behind.
      if (live.parentNode) live.parentNode.replaceChild(live.cloneNode(true), live);
      node.parentNode.replaceChild(live, node);
      if (mount.key !== spec.key) {
        mount.key = spec.key;
        mount.propsJson = spec.propsJson;
        live.setAttribute(P_PROPS, spec.propsJson);
        resolve(mount);
      }
    }
    if (!root) return;
    var stale = newBody.querySelector("#" + ROOT_ID);
    if (stale) stale.parentNode.replaceChild(rootNode, stale);
    else newBody.appendChild(rootNode);
  }

  function scriptRan(script) {
    return new Promise(function (done) {
      script.addEventListener("load", done);
      script.addEventListener("error", done);
    });
  }

  // A preview is a cached snapshot: only the real page that follows it mounts.
  function previewing() {
    var html = doc.documentElement;
    return html.hasAttribute("data-turbolinks-preview") || html.hasAttribute("data-turbo-preview");
  }

  // Scripts a visit inserted (new head ones, every body one) are not waited for by Turbolinks.
  function afterRender() {
    if (previewing()) return;
    prune();
    var pending = [];
    var scripts = doc.querySelectorAll("script[src]");
    for (var i = 0; i < scripts.length; i++) {
      if (seenScripts.indexOf(scripts[i]) < 0) {
        seenScripts.push(scripts[i]);
        pending.push(scriptRan(scripts[i]));
      }
    }
    gate = pending.length ? Promise.all(pending).then(mountAll) : null;
    if (!gate) mountAll();
  }

  function afterLoad() {
    if (previewing()) return;
    if (gate) gate.then(mountAll);
    else mountAll();
  }

  var EVENTS = [["turbolinks:before-render", carryOver], ["turbolinks:render", afterRender], ["turbolinks:load", afterLoad],
                ["turbo:before-render", carryOver], ["turbo:render", afterRender], ["turbo:load", afterLoad]];

  function listen() {
    for (var i = 0; i < EVENTS.length; i++) doc.addEventListener(EVENTS[i][0], EVENTS[i][1]);
  }

  // --- public surface ---

  function findDOMNodes(scope) {
    return Array.prototype.slice.call(doc.querySelectorAll(SELECTOR))
      .filter(function (node) { return inScope(node, scope); });
  }

  w.ReactManifest = { lookup: lookup, mount: mountAll, rerender: rerender, unmount: unmountAll, mounts: function () { return mounts; } };

  // Host code that still names ReactRailsUJS keeps working.
  var ujs = {
    CLASS_NAME_ATTR: CLASS_ATTR, PROPS_ATTR: PROPS_ATTR, CACHE_ID_ATTR: "data-react-cache-id",
    getConstructor: lookup, findDOMNodes: findDOMNodes, mountComponents: mountIn, unmountComponents: unmountAll,
    handleMount: function () { mountIn(); }, handleUnmount: function () { unmountAll(); }, detectEvents: function () {},
    handleEvent: function (name, handler) { doc.addEventListener(name, handler); },
    removeEvent: function (name, handler) {
      if (handler === ujs.handleMount) retire();
      else doc.removeEventListener(name, handler);
    }
  };

  // An application.js that still requires the real react_ujs, before or after this file, would mount everything a
  // second time. Its event handlers all go through these two methods.
  function silence(real) {
    if (!real || real === ujs || !real.mountComponents) return;
    if (real.unmountComponents) real.unmountComponents();
    real.mountComponents = real.unmountComponents = function () {};
  }
  silence(w.ReactRailsUJS);
  Object.defineProperty(w, "ReactRailsUJS", { configurable: true, enumerable: true, get: function () { return ujs; }, set: silence });

  // The page's own scripts are only all parsed by the first mount; a visit waits on the ones it adds after that.
  function start() {
    seenScripts = Array.prototype.slice.call(doc.scripts || []);
    mountAll();
  }

  // A deferred script runs while readyState is "interactive", before the chunks that follow it: wait for DOMContentLoaded.
  var deferred = doc.currentScript && doc.currentScript.defer;
  if (config().turbolinks) listen();
  if (doc.readyState === "loading" || (deferred && doc.readyState === "interactive")) doc.addEventListener("DOMContentLoaded", start);
  else start();
})(typeof window !== "undefined" ? window : this);
