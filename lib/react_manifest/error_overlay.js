/* react-manifest-rails error overlay (dev only). Plain ES5, no build step. Served in front of hot_swap_client.js.
 *
 * Every error adds to a button in the bottom right corner; clicking it opens the card. Nothing is drawn in the page
 * itself. Everything lives in a shadow root on <html>, so page CSS stays out, a Turbolinks body swap keeps it, and a strict CSP allows it.
 */
(function (w) {
  if (w.__rmOverlay) return;

  var doc = w.document;
  // The path this script was served under (a relative_url_root); the endpoints sit beside it.
  var script = doc && doc.currentScript;
  var base = ((script && script.getAttribute("src")) || "").replace(/^(?:[a-z][a-z0-9+.-]*:)?\/\/[^\/]*/i, "");
  base = base.slice(0, Math.max(base.indexOf("/__react_manifest/"), 0));
  var KINDS = { syntax: "Syntax error", mount: "Mount error", render: "Render error", runtime: "Runtime error", promise: "Unhandled promise" };
  var APP_FILE = /^(app|lib|vendor)\//;
  var KEYWORDS = /^(var|let|const|function|return|if|else|for|while|do|switch|case|default|break|continue|new|class|extends|import|export|from|try|catch|finally|throw|typeof|instanceof|in|of|this|null|undefined|true|false|async|await|yield|delete|void|super)$/;
  var TOKEN = /(\/\/.*|\/\*.*?(?:\*\/|$))|("(?:[^"\\]|\\.)*"?|'(?:[^'\\]|\\.)*'?|`(?:[^`\\]|\\.)*`?)|(<\/?[A-Za-z][\w.:-]*|\/?>)|(\b\d[\d_]*(?:\.\d+)?(?:e[+-]?\d+)?\b|\b0x[\da-fA-F]+\b)|([A-Za-z_$][\w$]*|=>)/g;

  var errors = [];
  var index = 0;
  var open = false;
  var frames = {}; // "path:line:column" -> {start, lines, editor}, or "pending"/"missing"

  // --- pure parts ---

  // Chrome "    at fn (file:1:2)" and "    at file:1:2"; Firefox and Safari "fn@file:1:2".
  function parseStack(stack) {
    var out = [];
    String(stack || "").split("\n").forEach(function (text) {
      var m = /^\s*at (?:(.*?) \()?(.+?):(\d+):(\d+)\)?\s*$/.exec(text) || /^\s*([^@]*)@(.+?):(\d+):(\d+)\s*$/.exec(text);
      if (m) out.push({ fn: m[1] || "", path: m[2], line: +m[3], column: +m[4], app: APP_FILE.test(m[2]) });
    });
    return out;
  }

  // The first frame in the app's own code, vendor/ only when there is nothing else.
  function locate(stack) {
    var app = stack.filter(function (f) { return f.app; });
    return app.filter(function (f) { return !/^vendor\//.test(f.path); })[0] || app[0] || null;
  }

  // [[className, text], ...] for one source line. Good enough on a frame and never throws.
  function tokenize(text) {
    var out = [];
    var last = 0;
    var m;
    text = String(text);
    TOKEN.lastIndex = 0;
    while ((m = TOKEN.exec(text))) {
      if (m.index > last) out.push(["", text.slice(last, m.index)]);
      var cls = m[1] ? "c" : m[2] ? "s" : m[3] ? "t" : m[4] ? "n" : KEYWORDS.test(m[5]) ? "k" : "";
      out.push([cls, m[0]]);
      last = TOKEN.lastIndex;
    }
    if (last < text.length) out.push(["", text.slice(last)]);
    return out;
  }

  function where(e) { return e.path ? e.path + (e.line ? ":" + e.line + ":" + e.column : "") : ""; }

  function hint(e) {
    return /Unterminated regular expression/.test(e.message) && /\.jsx(\.erb)?$/.test(e.path || "")
      ? "In a .jsx file this is usually a missing } or an unclosed tag just before this line." : "";
  }

  // --- state ---

  // A repeat counts; the same Error object arriving again (window event, then the React boundary) merges instead.
  function add(e) {
    var same = null;
    for (var i = 0; i < errors.length && !same; i++) {
      var o = errors[i];
      if (e.kind === "syntax" ? o.kind === "syntax" && o.path === e.path : o.kind !== "syntax" &&
          ((e.error && o.error === e.error) || (o.message === e.message && where(o) === where(e)))) same = o;
    }
    if (!same) {
      if (errors.length >= 50 && e.kind !== "syntax") return; // an error in a loop: the first ones tell
      errors.push(e);
      same = e;
    } else if (e.kind === "syntax") {
      errors[errors.indexOf(same)] = same = e;
    } else {
      if (!(e.error && same.error === e.error)) same.count++;
      if (e.kind === "render") same.kind = "render";
      same.component = same.component || e.component;
      same.componentStack = same.componentStack || e.componentStack;
    }
    // The button opens on the latest, or on a syntax error: what follows one is usually its consequence.
    var syntaxError = same.kind === "syntax" ? same : errors.filter(function (o) { return o.kind === "syntax"; })[0];
    if (!open) index = errors.indexOf(syntaxError || same);
    render();
  }

  function entry(kind, error, message, extra) {
    var stack = parseStack(error && error.stack);
    var at = locate(stack) || {};
    return { kind: kind, error: error, message: message, stack: stack, path: at.path, line: at.line, column: at.column,
             component: extra && extra.component, componentStack: extra && extra.componentStack, count: 1 };
  }

  function messageOf(error) {
    return error && error.message ? error.message : String(error);
  }

  // A syntax error from the server: acorn columns are 0-based.
  function syntax(ev) {
    frames = {}; // the file was just edited
    add({ kind: "syntax", message: ev.message, path: ev.path, line: ev.line, column: ev.line ? (ev.column || 0) + 1 : null,
          stack: [], count: 1 });
  }

  // extra.mount: the component never rendered (no such name, bad props JSON). The stack is the mounter's, so it is
  // left out, and next to a syntax error it is only that error's consequence. An app with its own mounter reports
  // what the gem's runtime already has: one entry per component.
  function report(error, extra) {
    if (!extra || !extra.mount) return add(entry("render", error, messageOf(error), extra));
    if (errors.some(function (e) { return e.kind === "syntax" || (e.kind === "mount" && e.component === extra.component); })) return;
    add(entry("mount", null, messageOf(error), extra));
  }

  // Only errors thrown by the app's own code: a library's noise and a cross-origin "Script error." (no stack, no
  // filename) stay out.
  function runtime(kind, error, message, fallback) {
    var e = entry(kind, error, message);
    if (!e.path && fallback) e = entry(kind, { stack: fallback }, message);
    if (e.path) add(e);
  }

  function keep(test) {
    var current = errors[index];
    errors = errors.filter(test);
    index = Math.max(0, errors.indexOf(current));
    if (!errors.length) open = false;
    render();
  }

  // A good save of +path+: its syntax error and every runtime error are gone (the rerender reports any still there).
  function clearFile(path) {
    frames = {};
    keep(function (e) { return e.kind === "syntax" && e.path !== path; });
  }
  function clearRuntime() { keep(function (e) { return e.kind === "syntax"; }); }

  function go(step) {
    index = (index + step + errors.length) % errors.length;
    render();
  }

  // --- source frames ---

  function frameKey(f) { return f.path + ":" + f.line + ":" + f.column; }

  function fetchFrame(f) {
    var key = frameKey(f);
    if (frames[key] || !w.fetch) return;
    frames[key] = "pending";
    w.fetch(base + "/__react_manifest/frame?path=" + encodeURIComponent(f.path) + "&line=" + f.line + "&column=" + (f.column || 1))
      .then(function (r) { return r.ok ? r.json() : "missing"; })
      .then(function (data) { frames[key] = data; render(); }, function () { frames[key] = "missing"; });
  }

  function frameOf(f) {
    var data = frames[frameKey(f)];
    return data && typeof data === "object" ? data : null;
  }

  function plainFrame(e) {
    var data = e.line && frameOf(e);
    if (!data) return "";
    return data.lines.map(function (text, i) {
      var n = data.start + i;
      var row = (n === e.line ? "> " : "  ") + n + " | " + text;
      return n === e.line ? row + "\n" + caretLine(text, e.column, "  " + String(n).replace(/./g, " ") + " | ") : row;
    }).join("\n");
  }

  function caretLine(text, column, prefix) {
    return prefix + String(text).slice(0, Math.max(0, (column || 1) - 1)).replace(/[^\t]/g, " ") + "^";
  }

  function plainText(e) {
    return [KINDS[e.kind] + ": " + e.message, e.component ? "in <" + e.component + ">" : "", hint(e), where(e), plainFrame(e),
            e.error && e.error.stack ? e.error.stack : "", e.componentStack ? "Component stack:" + e.componentStack : ""]
      .filter(Boolean).join("\n\n");
  }

  // --- mbeditor ---

  // This page's name for the editor tab it opens, kept over reloads so a later click can bring that tab forward.
  function editorName() {
    try {
      return w.sessionStorage.rmEditor = w.sessionStorage.rmEditor || "mbeditor-" + String(Math.random()).slice(2);
    } catch (e) { return "mbeditor"; }
  }

  // Asks the mbeditor tabs that are open for one to take the file: a visible one first (beside this page, or around it
  // as its live site), then one that has the file open, then the last used. None answers: a new tab.
  // A browser lets a page bring forward only a tab it opened itself, hence the message for the others.
  function openInMbeditor(url) {
    var query = new w.URL(url, w.location.href).searchParams;
    var path = query.get("file");
    var id = String(Math.random());
    var found = [];
    var channel = w.BroadcastChannel && new w.BroadcastChannel("mbeditor");
    if (!channel) return w.open(url, editorName());
    channel.onmessage = function (ev) { if (ev.data && ev.data.type === "editor" && ev.data.id === id) found.push(ev.data); };
    channel.postMessage({ type: "find", id: id, path: path });
    w.setTimeout(function () {
      var best = found.sort(function (a, b) { return b.visible - a.visible || b.hasFile - a.hasFile || b.focusedAt - a.focusedAt; })[0];
      if (best) {
        channel.postMessage({ type: "open", editor: best.editor, path: path, line: query.get("line"), column: query.get("column") });
        if (best.name && best.name === editorName()) w.open("", best.name);
        else say("Opened in your mbeditor tab");
      } else if (!w.open(url, editorName())) say("Allow pop-ups to open mbeditor");
      channel.close();
    }, 200);
  }

  // --- DOM ---

  var ui = null;

  function make(tag, cls, text) {
    var node = doc.createElement(tag);
    if (cls) node.className = cls;
    if (text !== undefined && text !== null) node.textContent = text;
    return node;
  }

  function button(cls, label, text, onClick) {
    var b = make("button", cls, text);
    b.type = "button";
    if (label) b.setAttribute("aria-label", label);
    b.addEventListener("click", onClick);
    return b;
  }

  function say(text) {
    ui.status.textContent = text;
    w.setTimeout(function () { ui.status.textContent = ""; }, 2500);
  }

  var CSS = [
    ":host{all:initial}",
    "[hidden]{display:none!important}",
    "*{box-sizing:border-box}",
    "dialog{width:min(960px,calc(100vw - 32px));max-width:none;max-height:calc(100dvh - 32px);margin:auto;padding:0;" +
      "border:1px solid #3f3f46;border-radius:10px;background:#18181b;color:#e4e4e7;overflow:auto;overscroll-behavior:contain;" +
      "font:14px/1.5 system-ui,-apple-system,'Segoe UI',Roboto,sans-serif;box-shadow:0 24px 64px rgba(0,0,0,.5)}",
    "dialog::backdrop{background:rgba(9,9,11,.72);overflow:hidden;overscroll-behavior:contain}",
    "@media (prefers-reduced-motion:no-preference){dialog[open]{animation:rm-in .16s ease-out}}",
    "@keyframes rm-in{from{opacity:0;transform:translateY(8px)}}",
    ".bar{height:4px;background:#ef4444}",
    ".head{display:flex;flex-wrap:wrap;align-items:center;gap:8px;padding:14px 20px 0}",
    ".badge{font-size:12px;font-weight:600;letter-spacing:.02em;text-transform:uppercase;color:#fca5a5;" +
      "background:rgba(239,68,68,.14);border:1px solid rgba(239,68,68,.4);border-radius:999px;padding:2px 10px}",
    ".count{font-size:12px;color:#a1a1aa}",
    ".spacer{flex:1}",
    "button{font:inherit;font-size:13px;color:#e4e4e7;background:#27272a;border:1px solid #3f3f46;border-radius:6px;" +
      "padding:4px 10px;min-height:28px;min-width:28px;cursor:pointer}",
    "button:hover{background:#3f3f46}",
    "button:disabled{opacity:.4;cursor:default}",
    "button:focus-visible,a:focus-visible,summary:focus-visible{outline:2px solid #60a5fa;outline-offset:2px}",
    ".nav{font-variant-numeric:tabular-nums;color:#a1a1aa;font-size:13px}",
    ".status{font-size:12px;color:#86efac;min-width:4em}",
    ".body{padding:12px 20px 20px}",
    "h1{margin:4px 0 6px;font-size:20px;line-height:1.35;font-weight:600;color:#fafafa;overflow-wrap:anywhere;white-space:pre-wrap}",
    ".component{margin:0 0 6px;color:#a1a1aa}",
    ".component code{color:#c4b5fd}",
    ".hint{margin:8px 0;padding:8px 12px;border-left:3px solid #f59e0b;background:rgba(245,158,11,.08);color:#fde68a}",
    "a{color:#93c5fd;text-decoration:none}",
    "a:hover{text-decoration:underline}",
    "code,pre,.loc,.frames{font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;font-size:13px}",
    ".loc{display:flex;flex-wrap:wrap;justify-content:space-between;gap:2px 16px;margin-top:14px;padding:9px 16px;overflow-wrap:anywhere;" +
      "background:#27272a;border:1px solid #3f3f46;border-radius:8px;color:#e4e4e7}",
    "a.loc:hover{background:#3f3f46;text-decoration:none}",
    ".open{color:#93c5fd;font-family:system-ui,-apple-system,'Segoe UI',Roboto,sans-serif}",
    ".loc:has(+ pre){border-radius:8px 8px 0 0}",
    ".loc + pre{border-top:0;border-radius:0 0 8px 8px}",
    "pre{margin:0;padding:12px 0;background:#09090b;border:1px solid #27272a;border-radius:8px;overflow:auto;tab-size:2;line-height:1.6}",
    ".row{display:block;padding:0 16px 0 0;white-space:pre;min-width:max-content}",
    ".row.hit{background:rgba(239,68,68,.16)}",
    ".gutter{display:inline-block;width:5ch;margin-right:16px;padding-right:8px;text-align:right;color:#52525b;" +
      "border-right:1px solid #27272a;user-select:none}",
    ".hit .gutter{color:#fca5a5}",
    ".caret{color:#f87171;font-weight:700}",
    ".k{color:#c084fc}.s{color:#86efac}.c{color:#71717a;font-style:italic}.n{color:#fdba74}.t{color:#7dd3fc}",
    "h2{margin:18px 0 6px;font-size:12px;font-weight:600;text-transform:uppercase;letter-spacing:.04em;color:#a1a1aa}",
    ".frames{margin:0;padding:0;list-style:none}",
    ".frames li{padding:3px 0;overflow-wrap:anywhere}",
    ".frames .fn{color:#e4e4e7;margin-right:8px}",
    ".frames .lib{color:#71717a}",
    "details{margin-top:6px}",
    "summary{cursor:pointer;color:#a1a1aa;font-size:13px}",
    ".stack{padding:12px 16px;white-space:pre-wrap;color:#a1a1aa}",
    ".pill{position:fixed;right:16px;bottom:16px;z-index:2147483647;display:flex;align-items:center;gap:8px;padding:8px 14px;" +
      "border-radius:999px;border-color:#7f1d1d;background:#450a0a;color:#fecaca;font:600 13px system-ui,sans-serif;" +
      "box-shadow:0 8px 24px rgba(0,0,0,.35)}",
    ".pill:hover{background:#7f1d1d}",
    ".dot{width:8px;height:8px;border-radius:50%;background:#ef4444}",
    "@media (max-width:480px){.head,.body{padding-left:12px;padding-right:12px}h1{font-size:17px}}"
  ].join("\n");

  function build() {
    var host = make("react-manifest-overlay");
    var shadow = host.attachShadow({ mode: "open" });
    var sheet = new w.CSSStyleSheet();
    sheet.replaceSync(CSS);
    shadow.adoptedStyleSheets = [sheet];

    var dialog = make("dialog");
    dialog.setAttribute("aria-labelledby", "rm-title");
    dialog.setAttribute("closedby", "any");
    var head = make("div", "head");
    var badge = make("span", "badge");
    var count = make("span", "count");
    var prev = button("", "Previous error", "←", function () { go(-1); });
    var nav = make("span", "nav");
    var next = button("", "Next error", "→", function () { go(1); });
    var status = make("span", "status");
    status.setAttribute("role", "status");
    var copy = button("", null, "Copy", function () {
      var text = plainText(errors[index]);
      // No clipboard API on a plain http:// host that is not localhost, or when the browser denies it.
      var old = function () {
        var area = make("textarea");
        area.value = text;
        dialog.appendChild(area); // inside the modal: the rest of the page is inert
        area.select();
        var ok = doc.execCommand("copy");
        dialog.removeChild(area);
        copy.focus();
        say(ok ? "Copied" : "Copy failed");
      };
      if (w.navigator.clipboard) w.navigator.clipboard.writeText(text).then(function () { say("Copied"); }, old);
      else old();
    });
    var close = button("", "Close", "✕", function () { dialog.close(); });
    close.autofocus = true;
    [badge, count, make("span", "spacer"), prev, nav, next, status, copy, close].forEach(function (n) { head.appendChild(n); });
    var body = make("div", "body");
    dialog.appendChild(make("div", "bar"));
    dialog.appendChild(head);
    dialog.appendChild(body);

    // Esc, the close button and a backdrop click all end here: the card folds into the pill, the errors stay.
    dialog.addEventListener("close", function () {
      open = false;
      render();
      if (errors.length) pill.focus(); // it was hidden while the card was open, so the browser cannot return focus to it
    });
    dialog.addEventListener("keydown", function (ev) {
      if (errors.length < 2) return;
      if (ev.key === "ArrowLeft") go(-1);
      else if (ev.key === "ArrowRight") go(1);
    });
    if (!("closedBy" in dialog)) { // Safari: no closedby, so the backdrop click is ours
      dialog.addEventListener("click", function (ev) {
        var r = dialog.getBoundingClientRect();
        if (ev.target === dialog && (ev.clientX < r.left || ev.clientX > r.right || ev.clientY < r.top || ev.clientY > r.bottom)) dialog.close();
      });
    }

    var pill = button("pill", null, "", function () { open = true; render(); });
    shadow.appendChild(dialog);
    shadow.appendChild(pill);
    doc.documentElement.appendChild(host); // there is no body yet when a page loads with a broken file
    return { host: host, dialog: dialog, badge: badge, count: count, prev: prev, nav: nav, next: next, body: body, pill: pill, status: status };
  }

  function link(f, text) {
    var data = frameOf(f);
    var a = make("a", "", text);
    if (data && data.editor) a.href = data.editor;
    if (data && data.mbeditor) {
      a.target = "_blank"; // for a middle or modified click
      a.addEventListener("click", function (ev) {
        if (ev.metaKey || ev.ctrlKey || ev.shiftKey) return;
        ev.preventDefault();
        openInMbeditor(data.editor);
      });
    }
    a.title = data && data.mbeditor ? "Open in mbeditor" : "Open in editor";
    return a;
  }

  function codeFrame(e) {
    var data = frameOf(e);
    if (!data || !data.lines.length) return null;
    var pre = make("pre");
    data.lines.forEach(function (text, i) {
      var n = data.start + i;
      var row = make("span", n === e.line ? "row hit" : "row");
      row.appendChild(make("span", "gutter", String(n)));
      tokenize(text).forEach(function (t) { row.appendChild(t[0] ? make("span", t[0], t[1]) : doc.createTextNode(t[1])); });
      pre.appendChild(row);
      if (n === e.line && e.column) {
        var caret = make("span", "row");
        caret.appendChild(make("span", "gutter", ""));
        caret.appendChild(make("span", "caret", caretLine(text, e.column, "")));
        pre.appendChild(caret);
      }
    });
    return pre;
  }

  function stackSection(e, body) {
    var app = e.stack.filter(function (f) { return f.app; });
    var lib = e.stack.filter(function (f) { return !f.app; });
    if (!e.stack.length) return;
    body.appendChild(make("h2", "", "Stack"));
    var list = make("ul", "frames");
    app.forEach(function (f) {
      fetchFrame(f);
      var li = make("li");
      if (f.fn) li.appendChild(make("span", "fn", f.fn));
      li.appendChild(link(f, frameKey(f)));
      list.appendChild(li);
    });
    body.appendChild(list);
    if (!lib.length) return;
    var details = make("details");
    details.appendChild(make("summary", "", lib.length + " library frame" + (lib.length === 1 ? "" : "s")));
    var libs = make("ul", "frames");
    lib.forEach(function (f) { libs.appendChild(make("li", "lib", (f.fn ? f.fn + "  " : "") + frameKey(f))); });
    details.appendChild(libs);
    body.appendChild(details);
  }

  function card(e) {
    var body = ui.body;
    body.textContent = "";
    ui.badge.textContent = KINDS[e.kind];
    ui.count.textContent = e.count > 1 ? "×" + e.count : "";
    ui.nav.textContent = errors.length > 1 ? index + 1 + " of " + errors.length : "";
    ui.prev.hidden = ui.next.hidden = errors.length < 2;

    var title = make("h1", "", e.message);
    title.id = "rm-title";
    body.appendChild(title);
    if (e.component) {
      var comp = make("p", "component", "in ");
      comp.appendChild(make("code", "", "<" + e.component + ">"));
      body.appendChild(comp);
    }
    if (hint(e)) body.appendChild(make("p", "hint", hint(e)));
    if (e.path) {
      if (e.line) fetchFrame(e);
      var loc = e.line ? link(e, where(e)) : make("span", "", e.path);
      loc.className = "loc";
      if (loc.href) loc.appendChild(make("span", "open", loc.title + " ↗"));
      body.appendChild(loc);
    }
    var frame = codeFrame(e);
    if (frame) body.appendChild(frame);
    stackSection(e, body);
    if (e.componentStack) {
      var details = make("details");
      details.appendChild(make("summary", "", "Component stack"));
      details.appendChild(make("pre", "stack", String(e.componentStack).replace(/^\n+/, "")));
      body.appendChild(details);
    }
  }

  function render() {
    if (!doc || !doc.documentElement || !w.CSSStyleSheet || !doc.documentElement.attachShadow) return;
    if (!errors.length) {
      if (ui) {
        if (ui.dialog.open) ui.dialog.close();
        ui.pill.hidden = true;
      }
      return;
    }
    ui = ui || build();
    if (!ui.host.isConnected) doc.documentElement.appendChild(ui.host);
    ui.pill.textContent = "";
    ui.pill.appendChild(make("span", "dot"));
    ui.pill.appendChild(doc.createTextNode(errors.length + (errors.length === 1 ? " error" : " errors")));
    ui.pill.hidden = open;
    card(errors[index]);
    if (open && !ui.dialog.open) ui.dialog.showModal();
    else if (!open && ui.dialog.open) ui.dialog.close();
  }

  // --- wiring ---

  if (w.addEventListener) {
    w.addEventListener("error", function (ev) {
      runtime("runtime", ev.error, ev.error ? messageOf(ev.error) : String(ev.message || ""),
              ev.filename ? "@" + ev.filename + ":" + ev.lineno + ":" + ev.colno : "");
    });
    w.addEventListener("unhandledrejection", function (ev) {
      runtime("promise", ev.reason, messageOf(ev.reason));
    });
  }
  if (doc && doc.addEventListener) {
    ["turbolinks:visit", "turbo:visit"].forEach(function (name) { doc.addEventListener(name, clearRuntime); });
  }

  w.__rmOverlay = {
    syntax: syntax, report: report, clearFile: clearFile, clearRuntime: clearRuntime,
    parseStack: parseStack, tokenize: tokenize, plainText: plainText, base: base,
    state: function () { return { errors: errors, index: index, open: open }; }
  };
})(typeof window !== "undefined" ? window : this);
