/* react-manifest-rails self-healing (native pipeline). ES5, no eval and no Function, so a nonce-only Content-Security-Policy
 * runs it. Runs before the app's chunks with window.__rmH = { u: chunk url with % for a file id, f: { file id: [globals
 * it defines] } } and the ids of the files this page's own chunks carry in the script tag's data-rm-files. Every chunk
 * notes each file in window.__rmR before running it. A name that no file has defined yet, and whose file this page does
 * not carry, gets a non-enumerable accessor: a name the static scan missed is fetched by its first read, synchronously,
 * running only the files not yet run. A write just defines a plain property. A load that fails is logged once and the
 * read gives undefined, as it did before healing, so typeof and `in` keep working.
 */
(function (w) {
  var map = w.__rmH;
  var doc = w.document;
  var script = doc.currentScript;
  var nonce = script && (script.nonce || script.getAttribute("nonce"));
  // The path this script was served under (a relative_url_root), without a CDN host: chunks come from the app's own origin.
  var src = ((script && script.getAttribute("src")) || "").replace(/^(?:[a-z][a-z0-9+.-]*:)?\/\/[^\/]*/i, "");
  var prefix = src.slice(0, Math.max(src.indexOf("/rm-assets/"), 0));
  var coming = ((script && script.getAttribute("data-rm-files")) || "").split(",");
  var ran = w.__rmR = w.__rmR || [];
  var id, i;

  function fail(name, why) {
    return new Error("[react-manifest] " + name + " is not on the page and could not be loaded: " + why);
  }

  function run(code) {
    var el = doc.createElement("script");
    if (nonce) el.nonce = nonce;
    el.text = code;
    doc.head.appendChild(el).parentNode.removeChild(el);
  }

  function load(name, file) {
    var url = prefix + map.u.replace("%", file), req = new XMLHttpRequest();
    try { req.open("GET", url, false); req.send(); } catch (e) { throw fail(name, e.message); }
    if (req.status !== 200) throw fail(name, url + " answered " + req.status + " (reload the page after a deploy)");
    w.console.warn("[react-manifest] " + name + " was not linked into this page: the static scan missed it. Loaded " + url + " synchronously.");
    var parts = req.responseText.split(/^\/\/#rm:(\w+)\n/m);
    for (var i = 1; i < parts.length; i += 2) if (ran.indexOf(parts[i]) < 0) { ran.push(parts[i]); run(parts[i + 1]); }
  }

  function plain(name, value) {
    Object.defineProperty(w, name, { value: value, writable: true, enumerable: true, configurable: true });
  }

  function guard(name, file) {
    var busy = false, dead = false;
    function get() {
      if (busy || dead || ran.indexOf(file) >= 0) return undefined;
      busy = true;
      try {
        load(name, file);
        // The file lowers every top-level declaration to var or function, so its code replaced this accessor.
        var value = w[name];
        if (value === undefined) throw fail(name, "its chunk ran but did not define it (it threw, or a Content-Security-Policy blocks inline scripts: pass the nonce)");
        return value;
      } catch (e) {
        dead = true;
        w.console.error(e.message);
        return undefined;
      } finally { busy = false; }
    }
    get.rm = true;
    Object.defineProperty(w, name, { configurable: true, enumerable: false, get: get, set: function (value) { plain(name, value); } });
  }

  // A Turbolinks visit runs this again: accessors the last page left are dropped first, the new page may carry their file.
  function clear(name) {
    var own = Object.getOwnPropertyDescriptor(w, name);
    if (own && own.get && own.get.rm) delete w[name];
  }

  for (id in map.f) {
    for (i = 0; i < map.f[id].length; i++) {
      clear(map.f[id][i]);
      if (ran.indexOf(id) < 0 && coming.indexOf(id) < 0 && !(map.f[id][i] in w)) guard(map.f[id][i], id);
    }
  }
})(window);
