# rubocop:disable Metrics/ClassLength, Layout/LineLength, Style/DocumentDynamicEvalDefinition -- JS snippets as heredocs
require "test_helper"
require "json"
require "mini_racer"

# lib/react_manifest/runtime/mount.js in MiniRacer against the stub DOM/React in stub_dom.js.
class RuntimeMountTest < Minitest::Test
  RUNTIME = File.expand_path("../../../lib/react_manifest/runtime/mount.js", __dir__)
  STUB = File.expand_path("stub_dom.js", __dir__)

  PRELUDE = <<~JS.freeze
    function reactNode(cls, props, extra) {
      var n = el("div", { "data-react-class": cls, "data-react-props": props || "" });
      for (var k in (extra || {})) n.attrs[k] = extra[k];
      return n;
    }
    function shellScript(name, props, extra) {
      var s = el("script", { id: "react-manifest-shell", "data-component": name }, JSON.stringify(props || {}));
      for (var k in (extra || {})) s.attrs[k] = extra[k];
      document.head.appendChild(s);
    }
    function text(node) { return node.rendered; }
  JS

  # A context with the stub, PRELUDE, +setup+ (build the page) and then the runtime.
  def start(setup)
    ctx = MiniRacer::Context.new
    ctx.eval(File.read(STUB))
    ctx.eval(PRELUDE)
    ctx.eval("#{setup}\n0;") # a trailing Node value is cyclic and cannot cross into Ruby
    ctx.eval(File.read(RUNTIME))
    ctx
  end

  def js(ctx, script)
    JSON.parse(ctx.eval("JSON.stringify((function(){ #{script} })())") || "null")
  end

  def page(setup, script)
    js(start(setup), script)
  end

  def test_lookup_order_window_then_dotted_path_then_bare_binding_then_default
    out = page(<<~JS, <<~JS)
      window.Plain = function Plain() {};
      window.Forms = { Input: function Input() {} };
      window.Both = function WindowBoth() {};
      const Bare = function Bare() {};
      window.Esm = { "default": function Wrapped() {} };
    JS
      var L = ReactManifest.lookup;
      return [L("Plain").name, L("Forms.Input").name, L("Bare").name, L("Esm").name, String(L("Missing")),
              String(L("alert(1)")), String(L("Forms.Nope"))];
    JS

    assert_equal %w[Plain Input Bare Wrapped undefined undefined undefined], out
  end

  def test_a_node_becomes_a_placeholder_that_keeps_its_own_attributes_and_ignores_ujs_attrs
    out = page(<<~JS, <<~JS)
      window.Hello = function () { return "hi"; };
      var n = reactNode("Hello", '{"a":1}', { id: "react-app", "class": "x", "data-react-persist": "true" });
      n.textContent = "server content";
      document.body.appendChild(n);
    JS
      var n = document.body.children[0];
      return { attrs: n.attrs, scanned: document.querySelectorAll("[data-react-class]").length, text: text(n) };
    JS

    assert_equal %w[Hello {"a":1} true react-app x], out["attrs"].values_at("data-react-placeholder-class", "data-react-placeholder-props",
                                                                            "data-react-placeholder-persist", "id", "class")
    refute out["attrs"].key?("data-react-class")
    assert_equal 0, out["scanned"]
    assert_equal "hi", out["text"]
  end

  def test_all_mounts_share_one_root_one_portal_each
    out = page(<<~JS, <<~JS)
      window.A = function () { return "a"; };
      window.B = function () { return "b"; };
      document.body.appendChild(reactNode("A"));
      document.body.appendChild(reactNode("B"));
      document.body.appendChild(reactNode("A"));
    JS
      var tree = roots[0].trees[0];
      return { roots: roots.length, rootNode: roots[0].node.attrs.id, rootInBody: document.body.children.indexOf(roots[0].node),
               type: tree.type, portals: tree.props.children.length, keys: tree.props.children.map(function (p) { return p.key; }),
               shown: document.body.children.slice(0, 3).map(text) };
    JS

    assert_equal 1, out["roots"]
    assert_equal "react-manifest-root", out["rootNode"]
    assert_equal 3, out["rootInBody"]
    assert_equal "Fragment", out["type"]
    assert_equal %w[0 1 2], out["keys"]
    assert_equal %w[a b a], out["shown"]
  end

  def test_the_app_shell_wraps_every_portal_with_its_props
    out = page(<<~JS, <<~JS)
      window.Shell = function Shell(p) { return p.children; };
      window.A = function () { return "a"; };
      shellScript("Shell", { label: "ctx" });
      document.body.appendChild(reactNode("A"));
    JS
      var tree = roots[0].trees[0];
      return { shell: tree.type.name, label: tree.props.label, portals: tree.props.children.length, a: text(document.body.children[0]) };
    JS

    assert_equal({ "shell" => "Shell", "label" => "ctx", "portals" => 1, "a" => "a" }, out)
  end

  def test_a_missing_shell_is_logged_and_mounts_still_render
    out = page(<<~JS, <<~JS)
      window.A = function () { return "a"; };
      shellScript("Nope");
      document.body.appendChild(reactNode("A"));
    JS
      return { type: roots[0].trees[0].type, a: text(document.body.children[0]), logged: errors.length };
    JS

    assert_equal({ "type" => "Fragment", "a" => "a", "logged" => 1 }, out)
  end

  def test_failures_go_to_the_error_overlay_and_never_into_the_page
    out = page(<<~JS, <<~JS)
      window.reported = [];
      window.ReactManifestHot = { report: function (e, extra) { reported.push([e.message.split(":")[0], extra.component, !!extra.mount]); } };
      window.Good = function () { return "good"; };
      window.Bad = function () { throw new Error("boom"); };
      document.body.appendChild(reactNode("Good"));
      document.body.appendChild(reactNode("Bad"));
      document.body.appendChild(reactNode("Missing"));
      document.body.appendChild(reactNode("Good", "{bad json"));
    JS
      return { shown: document.body.children.slice(0, 4).map(text), reported: reported };
    JS

    assert_equal ["good", "", "", ""], out["shown"]
    assert_equal [["Component lookup failed for Missing", "Missing", true], ["invalid data-react-props", "Good", true],
                  ["boom", "Bad", false]], out["reported"]
  end

  def test_rerender_gives_a_failed_component_another_try
    out = page(<<~JS, <<~JS)
      window.broken = true;
      window.Parent = function () { if (window.broken) throw new Error("boom"); return "fixed"; };
      document.body.appendChild(reactNode("Parent"));
    JS
      window.broken = false;
      ReactManifest.rerender();
      return text(document.body.children[0]);
    JS

    assert_equal "fixed", out
  end

  def test_in_production_a_failing_component_renders_nothing_and_logs
    out = page(<<~JS, <<~JS)
      window.Good = function () { return "good"; };
      window.Bad = function () { throw new Error("boom"); };
      document.body.appendChild(reactNode("Good"));
      document.body.appendChild(reactNode("Bad"));
      document.body.appendChild(reactNode("Missing"));
    JS
      return { shown: document.body.children.slice(0, 3).map(text), logged: errors.length };
    JS

    assert_equal ["good", "", ""], out["shown"]
    assert_equal 2, out["logged"] # Bad (componentDidCatch) and Missing (lookup)
  end

  def test_rerender_remounts_only_components_whose_constructor_changed
    out = page(<<~JS, <<~JS)
      window.Shell = function Shell(p) { return p.children; };
      window.A = function () { return "a1"; };
      window.B = function () { return "b1"; };
      shellScript("Shell");
      document.body.appendChild(reactNode("A"));
      document.body.appendChild(reactNode("B"));
    JS
      var keys = function () { return roots[0].trees[roots[0].trees.length - 1].props.children.map(function (p) { return p.key; }); };
      var before = keys();
      window.A = function () { return "a2"; };
      ReactManifest.rerender();
      var after = keys();
      var shell = roots[0].trees[0].type === roots[0].trees[roots[0].trees.length - 1].type;
      return { before: before, after: after, shown: document.body.children.slice(0, 2).map(text), roots: roots.length, sameShell: shell };
    JS

    assert_equal %w[0 1], out["before"]
    assert_equal %w[2 1], out["after"]
    assert_equal %w[a2 b1], out["shown"]
    assert_equal 1, out["roots"]
    assert out["sameShell"]
  end

  def test_turbolinks_carries_live_mounts_by_class_and_props_and_persistent_ones_when_props_change
    out = page(<<~JS, <<~JS)
      window.Same = function (p) { return "same"; };
      window.Nav = function (p) { return "nav:" + p.n; };
      window.Gone = function () { return "gone"; };
      document.body.appendChild(reactNode("Same", '{"a":1}'));
      document.body.appendChild(reactNode("Nav", '{"n":1}', { "data-react-persist": "true" }));
      document.body.appendChild(reactNode("Gone"));
    JS
      var oldBody = document.body, live = oldBody.children.slice(0, 3), ids = ReactManifest.mounts().map(function (m) { return m.id; });
      var newBody = new Node("body");
      var sameNode = reactNode("Same", '{"a":1}'), navNode = reactNode("Nav", '{"n":2}', { "data-react-persist": "true" });
      var freshNode = reactNode("Same", '{"a":2}');
      [sameNode, navNode, freshNode].forEach(function (n) { newBody.appendChild(n); });
      document.fire("turbolinks:before-render", { data: { newBody: newBody } });
      var out = {
        carried: [newBody.children[0] === live[0], newBody.children[1] === live[1]],
        cloneLeft: [oldBody.children[0] !== live[0] && oldBody.children[0].attrs["data-react-placeholder-class"],
                    oldBody.children[1] !== live[1]],
        rootMoved: newBody.children[newBody.children.length - 1] === roots[0].node,
        freshStillRaw: newBody.children[2].attrs["data-react-class"]
      };
      document.body = newBody;
      document.fire("turbolinks:render", {});
      document.fire("turbolinks:load", {});
      var mounts = ReactManifest.mounts();
      out.ids = mounts.map(function (m) { return m.id; });
      out.oldIds = ids;
      out.shown = newBody.children.slice(0, 3).map(text);
      out.rootCount = roots.length;
      return out;
    JS

    assert_equal [true, true], out["carried"]
    assert_equal ["Same", true], out["cloneLeft"]
    assert out["rootMoved"]
    assert_equal "Same", out["freshStillRaw"]
    assert_equal [0, 1, 3], out["ids"] # Same and Nav kept their identity; Gone dropped; the new node got a fresh id
    assert_equal %w[same nav:2 same], out["shown"]
    assert_equal 1, out["rootCount"]
  end

  def test_mounting_after_a_visit_waits_for_newly_inserted_scripts
    ctx = start("")
    js(ctx, <<~JS)
      window.script = el("script", { src: "/page.js" });
      document.head.appendChild(script);
      window.newBody = new Node("body");
      newBody.appendChild(reactNode("Late"));
      document.fire("turbolinks:before-render", { data: { newBody: newBody } });
      document.body = newBody;
      document.fire("turbolinks:render", {});
      document.fire("turbolinks:load", {});
    JS

    assert_equal "Late", js(ctx, "return newBody.children[0].attrs['data-react-class']"),
                 "mounted before the script ran"

    js(ctx, 'window.Late = function () { return "late"; }; script.fire("load");')

    assert_equal "late", js(ctx, "return text(newBody.children[0])")
  end

  def test_scripts_parsed_after_the_runtime_on_first_load_are_not_waited_for_on_a_visit
    ctx = MiniRacer::Context.new
    ctx.eval(File.read(STUB))
    ctx.eval(PRELUDE)
    ctx.eval('document.readyState = "loading"; 0;')
    ctx.eval(File.read(RUNTIME))
    js(ctx, <<~JS)
      document.head.appendChild(el("script", { src: "/shared.js" }));
      document.readyState = "complete";
      document.fire("DOMContentLoaded", {});
      window.Next = function () { return "next"; };
      window.newBody = new Node("body");
      newBody.appendChild(reactNode("Next"));
      document.fire("turbolinks:before-render", { data: { newBody: newBody } });
      document.body = newBody;
      document.fire("turbolinks:render", {});
      document.fire("turbolinks:load", {});
    JS

    assert_equal "next", js(ctx, "return text(newBody.children[0])")
  end

  def test_turbo_events_carry_over_too
    out = page(<<~JS, <<~JS)
      window.A = function () { return "a"; };
      document.body.appendChild(reactNode("A", '{"x":1}'));
    JS
      var live = document.body.children[0], newBody = new Node("body");
      newBody.appendChild(reactNode("A", '{"x":1}'));
      document.fire("turbo:before-render", { detail: { newBody: newBody } });
      return newBody.children[0] === live;
    JS

    assert out
  end

  def test_a_turbo_preview_mounts_nothing
    out = page("window.A = function () { return 'a'; };", <<~JS)
      document.documentElement.setAttribute("data-turbo-preview", "");
      document.body.appendChild(reactNode("A"));
      document.fire("turbo:render", {});
      document.fire("turbo:load", {});
      var previewed = ReactManifest.mounts().length;
      document.documentElement.removeAttribute("data-turbo-preview");
      document.fire("turbo:render", {});
      return [previewed, ReactManifest.mounts().length];
    JS

    assert_equal [0, 1], out
  end

  def test_mounting_a_loaded_frame_lets_go_of_the_nodes_it_replaced
    out = page(<<~JS, <<~JS)
      window.A = function (p) { return "a" + p.n; };
      document.body.appendChild(reactNode("A", '{"n":1}'));
    JS
      document.body.removeChild(document.body.children[0]);
      document.body.appendChild(reactNode("A", '{"n":2}'));
      ReactRailsUJS.handleMount();
      return ReactManifest.mounts().map(function (m) { return m.props.n; });
    JS

    assert_equal [2], out
  end

  def test_retiring_unmounts_the_tree_without_create_root
    out = page(<<~JS, <<~JS)
      window.calls = [];
      window.A = function () { return "a"; };
      delete ReactDOM.createRoot;
      ReactDOM.render = function () { calls.push("render"); };
      ReactDOM.unmountComponentAtNode = function () { calls.push("unmount"); };
      document.body.appendChild(reactNode("A"));
    JS
      ReactRailsUJS.removeEvent("turbolinks:load", ReactRailsUJS.handleMount);
      return calls;
    JS

    assert_equal %w[render unmount], out
  end

  def test_turbolinks_false_registers_no_visit_listeners
    out = page(<<~JS, "return Object.keys(document.listeners);")
      shellScript(null, {}, { "data-turbolinks": "false" });
    JS

    assert_empty out
  end

  def test_the_ujs_shim_keeps_host_references_working
    out = page(<<~JS, <<~JS)
      window.A = function A() { return "a"; };
      document.body.appendChild(reactNode("A"));
    JS
      var U = window.ReactRailsUJS;
      document.body.appendChild(reactNode("A"));
      U.mountComponents();
      return { ctor: U.getConstructor("A").name, nodes: U.findDOMNodes().length, mounts: ReactManifest.mounts().length };
    JS

    assert_equal({ "ctor" => "A", "nodes" => 2, "mounts" => 2 }, out)
  end

  def test_a_host_mounter_that_removes_handle_mount_gets_every_node_back
    out = page(<<~JS, <<~JS)
      window.A = function A() { return "a"; };
      document.body.appendChild(reactNode("A", '{"n":1}', { "data-react-persist": "true" }));
    JS
      var U = window.ReactRailsUJS;
      var before = ReactManifest.mounts().length;
      U.removeEvent("turbolinks:load", U.handleMount);
      var node = U.findDOMNodes()[0];
      var attrs = Object.keys(node.attrs).sort().join(" ");
      document.fire("turbolinks:load", {});
      return { before: before, after: ReactManifest.mounts().length, attrs: attrs, props: node.attrs["data-react-props"],
               pending: U.findDOMNodes().length, root: !!document.getElementById("react-manifest-root") };
    JS

    assert_equal({ "before" => 1, "after" => 0, "attrs" => "data-react-class data-react-persist data-react-props",
                   "props" => '{"n":1}', "pending" => 1, "root" => false }, out)
  end

  REAL_UJS = <<~JS.freeze
    function realUjs() {
      var U = { calls: 0, mountComponents: function () { U.calls++; }, unmountComponents: function () { U.unmounted = true; },
                handleMount: function () { U.mountComponents(); } };
      document.addEventListener("turbolinks:load", U.handleMount);
      return U;
    }
  JS

  def test_the_real_react_ujs_never_mounts_whichever_loads_first
    out = page(<<~JS, <<~JS)
      #{REAL_UJS}
      window.A = function A() { return "a"; };
      document.body.appendChild(reactNode("A"));
      var first = window.ReactRailsUJS = realUjs();
    JS
      var second = window.ReactRailsUJS = realUjs();
      document.fire("turbolinks:load", {});
      return { calls: first.calls + second.calls, cleared: first.unmounted, mounts: ReactManifest.mounts().length,
               shim: window.ReactRailsUJS !== first && window.ReactRailsUJS !== second };
    JS

    assert_equal({ "calls" => 0, "cleared" => true, "mounts" => 1, "shim" => true }, out)
  end

  def test_mount_and_unmount_take_react_ujs_scopes
    out = page(<<~JS, <<~JS)
      window.A = function A() { return "a"; };
      document.body.appendChild(reactNode("A"));
    JS
      var U = window.ReactRailsUJS;
      var count = function () { return ReactManifest.mounts().length; };
      var boxes = ["modal", "other"].map(function (id) {
        var box = document.body.appendChild(el("div", { id: id }));
        box.contains = function (n) { while (n) { if (n === box) return true; n = n.parentNode; } return false; };
        box.appendChild(reactNode("A"));
        return box;
      });
      var out = [count()];
      U.mountComponents("#modal"); out.push(count(), U.findDOMNodes().length, U.findDOMNodes(boxes[0]).length);
      U.unmountComponents("#modal"); out.push(count());
      U.mountComponents(boxes[1]); out.push(count());
      U.unmountComponents(); out.push(count());
      return out;
    JS

    assert_equal [1, 2, 3, 1, 1, 2, 0], out
  end

  def test_a_host_can_swap_the_event_and_the_constructor_lookup_as_in_react_ujs
    out = page(<<~JS, <<~JS)
      window.A = function A() { return "a"; };
      document.body.appendChild(reactNode("A"));
    JS
      var U = window.ReactRailsUJS;
      U.removeEvent("turbolinks:load", U.handleMount);
      U.unmountComponents();
      var out = [ReactManifest.mounts().length];
      var Mine = function Mine() { return "mine"; };
      U.getConstructor = function () { return Mine; };
      U.handleEvent("my:load", U.handleMount);
      document.fire("my:load", {});
      out.push(ReactManifest.mounts().length, ReactManifest.mounts()[0].Component === Mine);
      return out;
    JS

    assert_equal [0, 1, true], out
  end

  CLIENT = %w[error_overlay.js hot_swap_client.js].map { |f| File.expand_path("../../../lib/react_manifest/#{f}", __dir__) }

  def test_the_hot_swap_client_delegates_to_the_runtime_when_it_is_present
    ctx = MiniRacer::Context.new
    ctx.eval(File.read(STUB))
    ctx.eval("window.calls = 0; window.ReactManifest = { rerender: function () { calls++; } };")
    CLIENT.each { |f| ctx.eval(File.read(f)) }
    ctx.eval("ReactManifestHot.rerender()")

    assert_equal 1, ctx.eval("calls")
  end
end
# rubocop:enable Metrics/ClassLength, Layout/LineLength, Style/DocumentDynamicEvalDefinition
