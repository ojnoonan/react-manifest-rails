require "test_helper"
require "mini_racer"

class HotSwapTest < ReactManifestTest
  def setup
    super
    ReactManifest::HotSwap.reset!
    @config = ReactManifest.configuration
    @ux = File.join(@tmpdir, "app/assets/javascripts/ux")
  end

  def write_ux(rel, content)
    path = File.join(@ux, rel)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
    path
  end

  def stub_assets(source: "var X = 1;", error: nil)
    @found = []
    found = @found
    assets = Object.new
    assets.define_singleton_method(:find_asset) do |logical, **opts|
      found << [logical, opts]
      raise error if error

      source && Struct.new(:source).new(source)
    end
    Rails.stubs(:application).returns(stub(assets: assets))
  end

  def events
    ReactManifest::HotSwap.since(0, timeout: 0).last
  end

  # --- change log ---

  def test_push_assigns_increasing_sequence_numbers
    assert_equal 1, ReactManifest::HotSwap.push(kind: "reload", reason: "a")
    assert_equal 2, ReactManifest::HotSwap.push(kind: "reload", reason: "b")
    assert_equal([1, 2], events.map { |e| e[:seq] })
  end

  def test_since_returns_only_newer_events
    ReactManifest::HotSwap.push(kind: "reload", reason: "a")
    ReactManifest::HotSwap.push(kind: "reload", reason: "b")

    seq, fresh = ReactManifest::HotSwap.since(1, timeout: 0)

    assert_equal 2, seq
    assert_equal(["b"], fresh.map { |e| e[:reason] })
  end

  def test_since_wakes_when_an_event_arrives
    waiter = Thread.new { ReactManifest::HotSwap.since(0, timeout: 5) }
    sleep 0.05
    ReactManifest::HotSwap.push(kind: "reload", reason: "late")

    assert_equal(["late"], waiter.value.last.map { |e| e[:reason] })
  end

  # --- middleware ---

  def call(path, query = "")
    app = ->(_env) { [404, {}, ["inner"]] }
    ReactManifest::HotSwap::Middleware.new(app).call("PATH_INFO" => path, "QUERY_STRING" => query)
  end

  def test_middleware_returns_immediately_when_events_exist
    ReactManifest::HotSwap.push(kind: "reload", reason: "now")

    status, headers, body = call("/__react_manifest/changes", "since=0")
    json = JSON.parse(body.first)

    assert_equal 200, status
    assert_match(/json/, headers["content-type"])
    assert_equal 1, json["seq"]
    assert_equal "reload", json["events"].first["kind"]
  end

  def test_middleware_times_out_with_empty_events
    ReactManifest::HotSwap.stubs(:since).with(0).returns([0, []])

    json = JSON.parse(call("/__react_manifest/changes", "since=0")[2].first)

    assert_equal({ "seq" => 0, "events" => [] }, json)
  end

  def test_middleware_hijacks_the_socket_and_answers_from_its_own_thread
    io = StringIO.new
    env = { "PATH_INFO" => "/__react_manifest/changes", "QUERY_STRING" => "since=0", "rack.hijack" => -> { io } }

    ReactManifest::HotSwap::Middleware.new(->(_) {}).call(env)
    ReactManifest::HotSwap.push(kind: "reload", reason: "later")
    sleep 0.01 until io.closed?

    head, body = io.string.split("\r\n\r\n", 2)
    assert_match(%r{\AHTTP/1.1 200 OK}, head)
    assert_match(/content-length: #{body.bytesize}/, head)
    assert_equal "reload", JSON.parse(body)["events"].first["kind"]
  end

  def test_since_times_out_empty
    assert_equal [0, []], ReactManifest::HotSwap.since(0, timeout: 0.05)
  end

  def test_middleware_without_since_bootstraps_current_seq
    ReactManifest::HotSwap.push(kind: "reload", reason: "old")

    json = JSON.parse(call("/__react_manifest/changes")[2].first)

    assert_equal({ "seq" => 1, "events" => [] }, json)
  end

  def test_middleware_serves_client_script
    status, headers, body = call("/__react_manifest/client.js")

    assert_equal 200, status
    assert_match(/javascript/, headers["content-type"])
    assert_includes body.first, "ReactManifestHot"
  end

  def test_middleware_serves_the_overlay_in_front_of_the_client
    body = call("/__react_manifest/client.js")[2].first

    assert_operator body.index("__rmOverlay = {"), :<, body.index("ReactManifestHot = {")
  end

  def test_middleware_passes_other_paths_through
    assert_equal [404, {}, ["inner"]], call("/users")
  end

  # --- watcher change classification ---

  def test_modified_jsx_compiles_only_that_file_to_a_js_event
    stub_assets(source: "var UsersIndex = function () {};")
    file = write_ux("app/users/users_index.js.jsx", "const UsersIndex = () => <div />;\n")

    ReactManifest::HotSwap.publish_modified(file, @config)

    assert_equal [["ux/app/users/users_index.js", { pipeline: :self }]], @found
    event = events.first
    assert_equal "js", event[:kind]
    assert_equal "ux/app/users/users_index", event[:logical]
    assert_equal "app/assets/javascripts/ux/app/users/users_index.js.jsx", event[:path]
    assert_equal "var UsersIndex = function () {};", event[:source]
  end

  def test_raw_js_with_top_level_const_reloads
    stub_assets
    file = write_ux("lib/raw.js", "const LIMIT = 3;\n")

    ReactManifest::HotSwap.publish_modified(file, @config)

    assert_equal(["reload"], events.map { |e| e[:kind] })
    assert_empty @found
  end

  def test_raw_js_with_only_var_and_function_hot_swaps
    stub_assets
    file = write_ux("lib/raw.js", "var limit = 3;\nfunction helper() {}\n")

    ReactManifest::HotSwap.publish_modified(file, @config)

    assert_equal(["js"], events.map { |e| e[:kind] })
  end

  def test_file_outside_ux_tree_reloads
    stub_assets

    ReactManifest::HotSwap.publish_modified(File.join(@tmpdir, "app/other.js"), @config)

    assert_equal(["reload"], events.map { |e| e[:kind] })
  end

  def test_compile_failure_becomes_error_event
    stub_assets(error: StandardError.new("Unexpected token (3:4)"))
    file = write_ux("app/users/users_index.jsx", "const A = (;\n")

    ReactManifest::HotSwap.publish_modified(file, @config)

    event = events.first
    assert_equal "error", event[:kind]
    assert_equal "Unexpected token (3:4)", event[:message]
    assert_match(/users_index\.jsx\z/, event[:path])
  end

  def test_missing_asset_becomes_error_event
    stub_assets(source: nil)
    file = write_ux("app/users/users_index.jsx", "const A = 1;\n")

    ReactManifest::HotSwap.publish_modified(file, @config)

    assert_equal(["error"], events.map { |e| e[:kind] })
  end

  def test_watcher_publishes_reload_only_after_regeneration_for_added_files
    ReactManifest::Watcher.reset_regen_state!
    order = []
    original = ReactManifest::Watcher.method(:regenerate!)
    ReactManifest::Watcher.define_singleton_method(:regenerate!) { |_c| order << :regenerated }
    ReactManifest::Scanner.stubs(:invalidate)
    ReactManifest::Watcher.send(:handle_file_changes, [], ["/x/ux/new.jsx"], [], @config)
    ReactManifest::Watcher.instance_variable_get(:@regen_thread).join(2)

    assert_equal [:regenerated], order
    assert_equal(["reload"], events.map { |e| e[:kind] })
  ensure
    ReactManifest::Watcher.define_singleton_method(:regenerate!, &original)
    ReactManifest::Watcher.reset_regen_state!
  end

  def test_watcher_reloads_when_a_modify_rewrites_a_manifest
    ReactManifest::Watcher.reset_regen_state!
    ReactManifest::Watcher.stubs(:regenerate!).returns(true)
    ReactManifest::Watcher.send(:schedule_regeneration, @config)
    ReactManifest::Watcher.instance_variable_get(:@regen_thread).join(2)

    assert_equal [{ kind: "reload", reason: "manifests rewritten", seq: 1 }], events
  ensure
    ReactManifest::Watcher.reset_regen_state!
  end

  def test_watcher_publishes_js_event_for_modified_file
    stub_assets
    file = write_ux("app/users/users_index.jsx", "const A = 1;\n")
    ReactManifest::Watcher.reset_regen_state!
    ReactManifest::Watcher.stubs(:schedule_regeneration)
    ReactManifest::Scanner.stubs(:invalidate)

    ReactManifest::Watcher.send(:handle_file_changes, [file], [], [], @config)

    assert_equal(["js"], events.map { |e| e[:kind] })
  end

  def test_stylesheet_change_publishes_css_event_with_fresh_digest_path
    assets = stub
    assets.expects(:find_asset).with("application.css").returns(stub(digest_path: "application-abc123.css"))
    Rails.stubs(:application).returns(stub(assets: assets, config: stub(assets: stub(prefix: "/assets"))))

    ReactManifest::HotSwap.publish_stylesheet_changes(["/s/application.scss"], [], [], "/s")

    assert_equal [{ kind: "css", href: "/assets/application-abc123.css", seq: 1 }], events
  end

  def test_stylesheet_change_without_sprockets_reloads_quietly
    Rails.stubs(:application).returns(stub(assets: Object.new, config: stub(assets: stub(prefix: "/assets"))))
    Rails.logger.expects(:warn).never

    ReactManifest::HotSwap.publish_stylesheet_changes(["/s/application.css"], [], [], "/s")

    assert_equal(["reload"], events.map { |e| e[:kind] })
    assert_match(/without Sprockets/, events.first[:reason])
  end

  def test_stylesheet_partial_or_add_reloads
    ReactManifest::HotSwap.publish_stylesheet_changes(["/s/_vars.scss"], [], [], "/s")
    ReactManifest::HotSwap.publish_stylesheet_changes([], ["/s/new.css"], [], "/s")

    assert_equal(%w[reload reload], events.map { |e| e[:kind] })
  end
end

# GET /__react_manifest/frame: the source around an error, for the overlay's code frame.
class HotSwapFrameTest < ReactManifestTest
  def setup
    super
    @config = ReactManifest.configuration
    @ux = File.join(@tmpdir, "app/assets/javascripts/ux")
  end

  def write_ux(rel, content)
    path = File.join(@ux, rel)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
    path
  end

  def call(path, query = "")
    ReactManifest::HotSwap::Middleware.new(lambda { |_env|
      [404, {}, ["inner"]]
    }).call("PATH_INFO" => path, "QUERY_STRING" => query)
  end

  def frame(query)
    status, _, body = call("/__react_manifest/frame", query)
    [status, (JSON.parse(body.first) if status == 200)]
  end

  def test_frame_returns_the_lines_around_the_error_and_an_editor_url
    path = write_ux("app/users/list.jsx", (1..20).map { |n| "line #{n}" }.join("\n"))

    status, json = frame("path=app/assets/javascripts/ux/app/users/list.jsx&line=10&column=3")

    assert_equal 200, status
    assert_equal 6, json["start"]
    assert_equal((6..14).map { |n| "line #{n}" }, json["lines"])
    assert_equal "vscode://file#{File.realpath(path)}:10:3", json["editor"]
    refute json["mbeditor"]
  end

  def test_frame_links_to_mbeditor_when_the_app_has_it
    path = File.realpath(write_ux("app/users/m.js", "x\ny"))
    calls = []
    url = "/mbeditor?file=m.js&line=2"
    Object.const_set(:Mbeditor, Module.new)
    Mbeditor.define_singleton_method(:file_url) { |file, **at| (calls << [file, at]) && url }

    json = frame("path=app/assets/javascripts/ux/app/users/m.js&line=2&column=1")[1]

    assert_equal [url, true], json.values_at("editor", "mbeditor")
    assert_equal [[path, { line: 2, column: 1 }]], calls

    url = nil # outside its workspace, or not served in this environment

    assert_match(/\Avscode:/, frame("path=app/assets/javascripts/ux/app/users/m.js&line=2")[1]["editor"])
  ensure
    Object.send(:remove_const, :Mbeditor)
  end

  def test_frame_clamps_the_line_to_the_file
    write_ux("app/users/short.js", "a\nb\nc")

    _, json = frame("path=app/assets/javascripts/ux/app/users/short.js&line=99")

    assert_equal 1, json["start"]
    assert_equal %w[a b c], json["lines"]
    assert_match(/:3:1\z/, json["editor"])
  end

  def test_frame_uses_the_rails_editor_when_one_is_set
    write_ux("app/users/e.js", "x")
    editor = Object.new
    def editor.url_for(path, line) = "subl://#{path}:#{line}"
    Object.const_set(:ActiveSupport, Module.new) unless defined?(::ActiveSupport)
    ActiveSupport.const_set(:Editor, Class.new { define_singleton_method(:current) { editor } })

    assert_match(%r{\Asubl://.*/e\.js:1\z}, frame("path=app/assets/javascripts/ux/app/users/e.js&line=1")[1]["editor"])
  ensure
    ActiveSupport.send(:remove_const, :Editor)
    Object.send(:remove_const, :ActiveSupport) if ActiveSupport.constants.empty?
  end

  def test_frame_refuses_anything_outside_a_source_dir_or_not_a_script
    write_ux("ok.js", "x")
    File.write(File.join(@tmpdir, "secret.js"), "x")
    File.write(File.join(@ux, "notes.txt"), "x")
    File.symlink(File.join(@tmpdir, "secret.js"), File.join(@ux, "escape.js"))
    ux = "app/assets/javascripts/ux"

    ["path=#{ux}/../../../../secret.js&line=1", "path=#{File.join(@tmpdir, 'secret.js')}&line=1",
     "path=#{ux}/escape.js&line=1", "path=#{ux}/notes.txt&line=1", "path=#{ux}/missing.js&line=1",
     "line=1", "path=#{ux}/ok.js%00.txt&line=1", "path=%ZZ", "path=secret.js"].each do |query|
      assert_equal 404, frame(query).first, query
    end
    assert_equal 200, frame("path=#{ux}/ok.js&line=garbage").first
  end

  def test_frame_in_native_mode_serves_the_source_roots
    @config.pipeline = :native
    File.write(File.join(@tmpdir, "app/assets/javascripts/top.js"), "x")

    assert_equal 200, frame("path=app/assets/javascripts/top.js&line=1").first
    assert_equal 404, frame("path=config/routes.js&line=1").first
  end
end

class HotSwapClientTest < Minitest::Test
  CLIENT = %w[error_overlay.js hot_swap_client.js].map do |f|
    File.read(File.expand_path("../../lib/react_manifest/#{f}", __dir__))
  end.join("\n")

  STUBS = <<~JS.freeze
    var log = [];
    function node(name, hydrate, cacheId) {
      var attrs = { "data-react-class": name, "data-react-props": '{"n":1}', "data-hydrate": hydrate, "data-react-cache-id": cacheId };
      return { getAttribute: function (k) { return attrs[k] || null; } };
    }
    var nodes = [node("Foo", null, "c1"), node("Foo", "true", null)];
    var React = { createElement: function (c, p) { return { c: c, p: p }; } };
    var ReactRailsUJS = {
      CLASS_NAME_ATTR: "data-react-class", PROPS_ATTR: "data-react-props", CACHE_ID_ATTR: "data-react-cache-id",
      components: { c1: "stale" },
      findDOMNodes: function () { return nodes; },
      getConstructor: function (n) { return this[n] || globalThis[n]; },
      findOrCreateRoot: function (n) { return { render: function (el) { log.push([n, el.c(), el.p.n]); } }; }
    };
    var location = { reload: function () { log.push("reload"); } };
  JS

  def client_context
    ctx = MiniRacer::Context.new
    ctx.eval(STUBS)
    ctx.eval(CLIENT)
    ctx
  end

  def test_client_reassigns_global_and_rerenders_only_non_hydrated_nodes
    ctx = client_context
    ctx.eval('var Foo = function () { return "old"; };')

    ctx.eval('ReactManifestHot.apply([{kind: "js", source: "var Foo = function () { return \'new\'; };"}])')

    assert_equal 1, ctx.eval("log.length")
    assert_equal "new", ctx.eval("log[0][1]")
    assert_equal({}, ctx.eval("ReactRailsUJS.components"))
  end

  def test_client_skips_a_native_file_event_for_a_file_this_page_never_ran
    ctx = client_context
    ctx.eval("var __rmR = ['here'];")

    ctx.eval('ReactManifestHot.apply([{kind: "js", id: "elsewhere", source: "var sideFx = 1;"}])')

    assert_equal "undefined", ctx.eval("typeof sideFx")
    assert_equal 0, ctx.eval("log.length")
    ctx.eval('ReactManifestHot.apply([{kind: "js", id: "here", source: "var sideFx = 1;"}])')

    assert_equal 1, ctx.eval("sideFx")
  end

  def test_client_keeps_polling_after_an_answer_that_is_not_json
    ctx = MiniRacer::Context.new
    ctx.eval(STUBS)
    ctx.eval(<<~JS)
      var requests = [], setTimeout = function (f) { f(); };
      function XMLHttpRequest() { requests.push(this); this.open = this.send = function () {}; }
    JS
    ctx.eval(CLIENT)

    ctx.eval("requests[0].status = 200; requests[0].responseText = '<html>'; requests[0].onload();")

    assert_equal 2, ctx.eval("requests.length")
  end

  def test_client_polls_under_the_root_prefix_it_was_served_from
    ctx = MiniRacer::Context.new
    ctx.eval(STUBS)
    ctx.eval(<<~JS)
      var opened = [], window = this;
      var document = { currentScript: { getAttribute: function () { return "https://cdn.test/sub/__react_manifest/client.js"; } } };
      function XMLHttpRequest() { this.open = function (m, u) { opened.push(u); }; this.send = function () {}; }
    JS
    ctx.eval(CLIENT)

    assert_equal ["/sub/__react_manifest/changes"], ctx.eval("opened")
  end

  def test_client_reloads_when_eval_throws
    ctx = client_context

    ctx.eval('ReactManifestHot.apply([{kind: "js", source: "var = ;"}])')

    assert_equal ["reload"], ctx.eval("log")
  end

  def test_client_reloads_on_reload_event
    ctx = client_context

    ctx.eval('ReactManifestHot.apply([{kind: "reload", reason: "x"}])')

    assert_equal ["reload"], ctx.eval("log")
  end
end

# rubocop:disable Layout/LineLength, Style/DocumentDynamicEvalDefinition, Metrics/ClassLength -- JS snippets
# The overlay's state and parsing in MiniRacer, without a DOM and then with stub_dom.js.
class ErrorOverlayTest < Minitest::Test
  OVERLAY = File.read(File.expand_path("../../lib/react_manifest/error_overlay.js", __dir__))

  CHROME = "TypeError: x is undefined\n    at UsersIndex (app/assets/javascripts/ux/app/users/users_index.js.jsx:50:45)\n    " \
           "at renderWithHooks (http://localhost:3000/vendor/react-dom.js:1:2)\n    " \
           "at app/assets/javascripts/ux/lib/util.js:3:7".freeze
  FIREFOX = "UsersIndex@app/assets/javascripts/ux/app/users/users_index.js.jsx:50:45\n" \
            "renderWithHooks@http://localhost:3000/vendor/react-dom.js:1:2\n@app/assets/javascripts/ux/lib/util.js:3:7".freeze
  SAFARI = "UsersIndex@app/assets/javascripts/ux/app/users/users_index.js.jsx:50:45\n" \
           "renderWithHooks@http://localhost:3000/vendor/react-dom.js:1:2\nglobal code@app/assets/javascripts/ux/lib/util.js:3:7".freeze

  def overlay
    ctx = MiniRacer::Context.new
    ctx.eval("var window = this, listeners = {}; window.addEventListener = function (n, f) { listeners[n] = f; };")
    ctx.eval(OVERLAY)
    ctx
  end

  def state(ctx)
    JSON.parse(ctx.eval(<<~JS))
      JSON.stringify((function (s) {
        return { open: s.open, index: s.index, errors: s.errors.map(function (e) {
          return [e.kind, e.message, e.path, e.line, e.column, e.count, e.component || null]; }) };
      })(__rmOverlay.state()))
    JS
  end

  def test_parses_chrome_firefox_and_safari_stacks_alike
    ctx = overlay
    [CHROME, FIREFOX, SAFARI].each do |stack|
      frames = JSON.parse(ctx.eval("JSON.stringify(__rmOverlay.parseStack(#{stack.to_json}))"))

      assert_equal(%w[app/assets/javascripts/ux/app/users/users_index.js.jsx http://localhost:3000/vendor/react-dom.js
                      app/assets/javascripts/ux/lib/util.js], frames.map { |f| f["path"] })
      assert_equal([true, false, true], frames.map { |f| f["app"] })
      assert_equal [50, 45, "UsersIndex"], frames.first.values_at("line", "column", "fn")
    end
  end

  def test_errors_wait_in_the_pill_and_a_render_error_takes_over_its_runtime_entry
    ctx = overlay
    ctx.eval("var boom = { message: 'x is undefined', stack: #{CHROME.to_json} };")

    ctx.eval("listeners.error({ error: boom, message: 'x is undefined' })")

    assert_equal [false, [["runtime", "x is undefined", "app/assets/javascripts/ux/app/users/users_index.js.jsx", 50, 45, 1, nil]]],
                 state(ctx).values_at("open", "errors")

    ctx.eval("__rmOverlay.report(boom, { component: 'UsersIndex', componentStack: '\\n    at UsersIndex' })")

    assert_equal [false, [["render", "x is undefined", "app/assets/javascripts/ux/app/users/users_index.js.jsx", 50, 45, 1, "UsersIndex"]]],
                 state(ctx).values_at("open", "errors")
  end

  def test_repeats_count_and_library_or_cross_origin_errors_are_ignored
    ctx = overlay
    ctx.eval(<<~JS)
      listeners.error({ error: { message: "a", stack: #{CHROME.to_json} } });
      listeners.error({ error: { message: "a", stack: #{CHROME.to_json} } });
      listeners.error({ error: { message: "lib", stack: "at f (http://localhost/vendor/x.js:1:1)" } });
      listeners.error({ error: null, message: "Script error.", filename: "", lineno: 0, colno: 0 });
      listeners.unhandledrejection({ reason: { message: "rejected", stack: #{FIREFOX.to_json} } });
      listeners.unhandledrejection({ reason: "plain string" });
    JS

    assert_equal([["runtime", "a", 2], ["promise", "rejected", 1]], state(ctx)["errors"].map { |e| e.values_at(0, 1, 5) })
    refute state(ctx)["open"]
  end

  def test_a_component_that_never_mounted_is_one_error_and_only_without_a_syntax_error
    ctx = overlay
    ctx.eval(<<~JS)
      __rmOverlay.report({ message: "invalid data-react-props: x", stack: #{CHROME.to_json} }, { component: "Nav", mount: true });
      __rmOverlay.report({ message: "x" }, { component: "Nav", mount: true });
    JS

    assert_equal [["mount", "invalid data-react-props: x", nil, nil, nil, 1, "Nav"]], state(ctx)["errors"]

    ctx = overlay
    ctx.eval(<<~JS)
      __rmOverlay.syntax({ path: "app/a.jsx", line: 3, column: 0, message: "Unexpected token" });
      __rmOverlay.report({ message: "Component lookup failed for Nav" }, { component: "Nav", mount: true });
    JS

    assert_equal(["syntax"], state(ctx)["errors"].map(&:first))
  end

  def test_an_error_in_a_loop_does_not_grow_the_list_without_end
    ctx = overlay
    ctx.eval("for (var i = 0; i < 200; i++) __rmOverlay.report({ message: 'tick ' + i, stack: #{CHROME.to_json} }, {});")

    assert_equal 50, state(ctx)["errors"].size
  end

  def test_syntax_errors_come_first_use_one_based_columns_and_clear_per_file
    ctx = overlay
    ctx.eval(<<~JS)
      __rmOverlay.syntax({ path: "app/a.jsx", line: 3, column: 0, message: "Unexpected token" });
      __rmOverlay.syntax({ path: "app/b.jsx", line: 1, column: 4, message: "Unterminated regular expression" });
      __rmOverlay.syntax({ path: "app/b.jsx", line: 2, column: 4, message: "Unterminated regular expression" });
      listeners.error({ error: { message: "r", stack: #{CHROME.to_json} } });
    JS

    assert_equal [false, 0], state(ctx).values_at("open", "index")
    assert_equal([["syntax", "app/a.jsx", 3, 1], ["syntax", "app/b.jsx", 2, 5], ["runtime", nil, nil, nil]],
                 state(ctx)["errors"].map { |e| [e[0], *(e[0] == "syntax" ? e.values_at(2, 3, 4) : [nil] * 3)] })
    assert_match(/usually a missing \}/, ctx.eval("__rmOverlay.plainText(__rmOverlay.state().errors[1])"))

    ctx.eval("__rmOverlay.clearFile('app/b.jsx')")

    assert_equal([%w[syntax app/a.jsx]], state(ctx)["errors"].map { |e| e.values_at(0, 2) })
    ctx.eval("__rmOverlay.clearFile('app/a.jsx')")

    assert_equal [false, []], state(ctx).values_at("open", "errors")
  end

  # stub_dom.js plus the few shadow DOM, dialog and fetch members the overlay touches.
  def rendered_overlay(src: nil)
    ctx = MiniRacer::Context.new
    ctx.eval(File.read(File.expand_path("runtime/stub_dom.js", __dir__)))
    ctx.eval(<<~JS)
      var listeners = {}, fetched = [];
      window.addEventListener = function (n, f) { listeners[n] = f; };
      window.CSSStyleSheet = function () { this.replaceSync = function (css) { this.css = css; }; };
      Node.prototype.attachShadow = function () { return (this.shadow = new Node("#shadow")); };
      Node.prototype.showModal = function () { this.open = true; };
      Node.prototype.focus = function () {};
      Node.prototype.close = function () { this.open = false; (this.listeners.close || []).forEach(function (f) { f({}); }); };
      Node.prototype.text = function () {
        return (this.textContent || "") + this.children.map(function (c) { return c.text ? c.text() : c.data; }).join("");
      };
      document.documentElement.attachShadow = Node.prototype.attachShadow;
      document.createTextNode = function (t) { return { data: t }; };
      window.fetch = function (url) {
        fetched.push(url);
        return Promise.resolve({ ok: true, json: function () {
          return { start: 48, lines: ["a", "b", "  return <div>{x.y}</div>;", "d"], editor: "vscode://file/x:50:45" }; } });
      };
    JS
    ctx.eval(%(document.currentScript = { getAttribute: function () { return #{src.to_json}; } };)) if src
    ctx.eval(OVERLAY)
    ctx
  end

  def test_the_frame_is_fetched_under_the_root_prefix_the_overlay_was_served_from
    ctx = rendered_overlay(src: "/sub/__react_manifest/client.js")
    ctx.eval("__rmOverlay.report({ message: 'x', stack: #{CHROME.to_json} }, {})")
    ctx.eval("document.documentElement.children[2].shadow.children[1].listeners.click.forEach(function (f) { f({}); })")

    assert_match(%r{\A/sub/__react_manifest/frame\?path=}, ctx.eval("fetched[0]"))
  end

  def test_renders_a_card_with_code_frame_and_folds_it_into_the_pill_on_close
    ctx = rendered_overlay
    ctx.eval("__rmOverlay.report({ message: 'x is undefined', stack: #{CHROME.to_json} }, { component: 'UsersIndex' })")
    ctx.eval("var shadow = document.documentElement.children[2].shadow;")

    refute ctx.eval("!!shadow.children[0].open"), "nothing opens by itself"
    ctx.eval("shadow.children[1].listeners.click.forEach(function (f) { f({}); })")
    ctx.eval("0") # let the fetch promise settle

    text = ctx.eval(<<~JS)
      shadow.children[0].text();
    JS

    assert_includes text, "Render error"
    assert_includes text, "<UsersIndex>"
    assert_includes text, "return <div>{x.y}</div>;"
    assert_includes text, "1 library frame"
    assert_match(/frame\?path=app%2Fassets%2Fjavascripts%2Fux%2Fapp%2Fusers%2Fusers_index\.js\.jsx&line=50&column=45/,
                 ctx.eval("fetched[0]"))
    assert ctx.eval("shadow.children[0].open")

    ctx.eval("shadow.children[0].close()")

    refute ctx.eval("__rmOverlay.state().open")
    assert_equal 1, ctx.eval("__rmOverlay.state().errors.length")
    assert_includes ctx.eval("shadow.children[1].text()"), "1 error"
  end

  # Runs "Open in mbeditor" with the given editors answering; returns what was asked of them and any window opened.
  def open_in_mbeditor(editors)
    ctx = rendered_overlay
    ctx.eval(<<~JS)
      var sent = [], opened = [], timers = [];
      window.location = { href: "http://localhost/users" };
      window.URL = function () { this.searchParams = { get: function (k) { return { file: "a.js", line: "5", column: "2" }[k]; } }; };
      window.open = function (url, name) { opened.push(url); return {}; };
      window.setTimeout = function (f) { timers.push(f); };
      window.BroadcastChannel = function () {
        this.close = function () {};
        this.postMessage = function (m) {
          sent.push(m);
          if (m.type === "find") #{editors.to_json}.forEach(function (e) {
            this.onmessage({ data: Object.assign({ type: "editor", id: m.id, name: "" }, e) });
          }, this);
        };
      };
      window.fetch = function () {
        return Promise.resolve({ ok: true, json: function () {
          return { start: 1, lines: ["a"], editor: "/mbeditor?file=a.js&line=5&column=2", mbeditor: true }; } });
      };
      __rmOverlay.report({ message: "x", stack: #{CHROME.to_json} }, {});
      var shadow = document.documentElement.children[2].shadow;
      shadow.children[1].listeners.click.forEach(function (f) { f({}); });
    JS
    ctx.eval(<<~JS)
      var link;
      (function find(n) {
        if (n.className === "loc") link = n;
        (n.children || []).forEach(find);
      })(shadow.children[0]);
      link.listeners.click[0]({ preventDefault: function () {} });
      timers.forEach(function (f) { f(); });
    JS
    [ctx.eval("sent").select { |m| m["type"] == "open" }, ctx.eval("opened")]
  end

  def test_mbeditor_takes_the_file_in_an_open_editor_or_opens_a_new_one
    assert_equal [[], ["/mbeditor?file=a.js&line=5&column=2"]], open_in_mbeditor([])

    asked, opened = open_in_mbeditor([{ editor: "last used", visible: false, hasFile: false, focusedAt: 9 },
                                      { editor: "has it", visible: false, hasFile: true, focusedAt: 1 }])

    assert_equal [{ "type" => "open", "editor" => "has it", "path" => "a.js", "line" => "5", "column" => "2" }], asked
    assert_empty opened

    asked, = open_in_mbeditor([{ editor: "has it", visible: false, hasFile: true, focusedAt: 1 },
                               { editor: "on screen", visible: true, hasFile: false, focusedAt: 0 }])

    assert_equal(["on screen"], asked.map { |m| m["editor"] })
  end

  def test_tokenize_colours_a_frame_and_never_loses_text
    ctx = overlay
    line = %(const el = <Foo bar="x" n={42} />; // done 'unclosed)

    tokens = JSON.parse(ctx.eval("JSON.stringify(__rmOverlay.tokenize(#{line.to_json}))"))

    assert_equal line, tokens.map(&:last).join
    assert_equal([%w[k const], %w[t <Foo], ["s", '"x"'], %w[n 42], %w[t />], ["c", "// done 'unclosed"]],
                 tokens.reject { |t| t.first.empty? })
    ["", "`open", "/* x", "\\", "é\u{1F600}"].each do |odd|
      assert_equal odd, JSON.parse(ctx.eval("JSON.stringify(__rmOverlay.tokenize(#{odd.to_json}))")).map(&:last).join
    end
  end
end
# rubocop:enable Layout/LineLength, Style/DocumentDynamicEvalDefinition
# rubocop:enable Metrics/ClassLength

class HotSwapCableTest < ReactManifestTest
  def setup
    super
    ReactManifest::HotSwap.reset!
  end

  def with_channel_loaded
    stub_action_cable
    load File.expand_path("../../lib/react_manifest/hot_swap_channel.rb", __dir__)
    yield ReactManifest::HotSwapChannel
  ensure
    ReactManifest.send(:remove_const, :HotSwapChannel) if ReactManifest.const_defined?(:HotSwapChannel, false)
    Object.send(:remove_const, :ActionCable) if @stubbed_cable
  end

  # A minimal ActionCable keeps the real one (and its Rails coupling) out of every other test.
  def stub_action_cable
    return if defined?(::ActionCable)

    @stubbed_cable = true
    Object.const_set(:ActionCable, Module.new)
    ActionCable.const_set(:Channel, Module.new)
    ActionCable::Channel.const_set(:Base, Class.new)
  end

  def test_push_broadcasts_the_event_on_the_stream_when_the_channel_is_loaded
    with_channel_loaded do
      server = mock
      ActionCable.stubs(:server).returns(server)
      server.expects(:broadcast).with(ReactManifest::HotSwap::STREAM,
                                      { seq: 1, events: [{ kind: "reload", reason: "a", seq: 1 }] })

      assert_equal 1, ReactManifest::HotSwap.push(kind: "reload", reason: "a")
    end
  end

  def test_push_survives_a_failing_broadcast_and_logs_once
    with_channel_loaded do
      server = mock
      server.stubs(:broadcast).raises(RuntimeError, "no adapter")
      ActionCable.stubs(:server).returns(server)
      Rails.logger.expects(:warn).once

      assert_equal 1, ReactManifest::HotSwap.push(kind: "reload", reason: "a")
      assert_equal 2, ReactManifest::HotSwap.push(kind: "reload", reason: "b")
    end
  end

  def test_push_does_not_broadcast_without_the_channel
    assert_equal 1, ReactManifest::HotSwap.push(kind: "reload", reason: "a")
    assert_nil ReactManifest::HotSwap.cable_url
  end

  def test_cable_url_is_the_url_else_the_mount_path
    with_channel_loaded do
      config = Struct.new(:url, :mount_path)
      ActionCable.stubs(:server).returns(stub(config: config.new(nil, "/cable")))
      assert_equal "/cable", ReactManifest::HotSwap.cable_url

      ActionCable.stubs(:server).returns(stub(config: config.new("wss://x.test/cable", "/cable")))
      assert_equal "wss://x.test/cable", ReactManifest::HotSwap.cable_url

      ActionCable.stubs(:server).returns(stub(config: config.new(nil, nil)))
      assert_nil ReactManifest::HotSwap.cable_url
    end
  end

  def test_channel_transmits_the_backlog_for_since_and_the_current_seq_without_it
    with_channel_loaded do |channel_class|
      ReactManifest::HotSwap.push(kind: "reload", reason: "a")
      ReactManifest::HotSwap.push(kind: "reload", reason: "b")

      with_since = channel_class.allocate
      with_since.stubs(:params).returns(since: 1)
      with_since.expects(:stream_from).with(ReactManifest::HotSwap::STREAM)
      with_since.expects(:transmit).with({ seq: 2, events: [{ kind: "reload", reason: "b", seq: 2 }] })
      with_since.subscribed

      bare = channel_class.allocate
      bare.stubs(:params).returns({})
      bare.expects(:stream_from).with(ReactManifest::HotSwap::STREAM)
      bare.expects(:transmit).with({ seq: 2, events: [] })
      bare.subscribed
    end
  end
end

# The browser client in a bare V8: a fake WebSocket, XMLHttpRequest, document and timers.
class HotSwapClientTest < Minitest::Test
  HARNESS = <<~JS.freeze
    var sockets = [], xhrs = [], timers = [], log = [], ran = [];
    this.document = { currentScript: CABLE ? { getAttribute: function (n) { return n === "data-cable" ? CABLE : null; } } : null };
    this.location = { protocol: "http:", host: "app.test", reload: function () { log.push("reload"); } };
    this.setTimeout = function (f, ms) { timers.push({ f: f, ms: ms }); };
    this.__rmOverlay = { syntax: function () {}, report: function () {}, clearFile: function () {} };
    this.ReactManifest = { rerender: function () {} };
    function Sock(url, protocols) { this.url = url; this.protocols = protocols; this.sent = []; this.closed = false; sockets.push(this); }
    Sock.prototype.send = function (d) { this.sent.push(d); };
    Sock.prototype.close = function () { this.closed = true; };
    this.WebSocket = Sock;
    this.XMLHttpRequest = function () { xhrs.push(this); };
    XMLHttpRequest.prototype.open = function (m, u) { this.url = u; };
    XMLHttpRequest.prototype.send = function () {};
    function frame(sock, f) { sock.onmessage({ data: JSON.stringify(f) }); }
    function ev(seq) { return { kind: "js", path: "a" + seq + ".js", source: "ran.push(" + seq + ")", seq: seq }; }
  JS

  def boot(cable: "/cable")
    @ctx = MiniRacer::Context.new
    @ctx.eval(["var CABLE = ", cable.to_json, ";\n", HARNESS].join)
    @ctx.eval(File.read(ReactManifest::HotSwap::CLIENT_FILE))
  end

  def js(code) = @ctx.eval(code)

  def confirmed_socket
    js('frame(sockets[0], { type: "welcome" }); frame(sockets[0], { type: "confirm_subscription" })')
  end

  def test_subscribes_after_welcome_without_a_seq
    boot

    assert_equal "ws://app.test/cable", js("sockets[0].url")
    assert_equal %w[actioncable-v1-json actioncable-unsupported], js("sockets[0].protocols")
    assert_equal 0, js("xhrs.length")
    js('frame(sockets[0], { type: "welcome" })')
    sent = JSON.parse(js("sockets[0].sent[0]"))

    assert_equal "subscribe", sent["command"]
    assert_equal({ "channel" => "ReactManifest::HotSwapChannel", "since" => nil }, JSON.parse(sent["identifier"]))
  end

  def test_applies_new_events_and_skips_ones_already_seen
    boot
    confirmed_socket
    js('frame(sockets[0], { type: "ping", message: 1766000000 })')
    js("frame(sockets[0], { message: { seq: 2, events: [ev(1), ev(2)] } })")

    assert_equal [1, 2], js("ran")

    js("frame(sockets[0], { message: { seq: 3, events: [ev(2), ev(3)] } })")

    assert_equal [1, 2, 3], js("ran")
    assert_equal 0, js("log.length")
  end

  def test_reloads_when_the_seq_goes_backwards
    boot
    confirmed_socket
    js("frame(sockets[0], { message: { seq: 5, events: [] } })")
    js("frame(sockets[0], { message: { seq: 1, events: [] } })")

    assert_equal ["reload"], js("log")
  end

  def test_falls_back_to_polling_when_the_socket_closes_before_confirmation
    boot
    js("sockets[0].onclose()")

    assert_equal ["/__react_manifest/changes"], js("xhrs.map(function (x) { return x.url; })")
    assert_equal 0, js("timers.length")
  end

  def test_falls_back_to_polling_on_error_reject_and_a_final_disconnect
    {
      "sockets[0].onerror()" => 1,
      'frame(sockets[0], { type: "reject_subscription" })' => 1,
      'frame(sockets[0], { type: "disconnect", reconnect: false })' => 1
    }.each do |trigger, polls|
      boot
      js(trigger)
      js("sockets[0].onclose()")

      assert_equal polls, js("xhrs.length"), trigger
      assert_equal 1, js("sockets.length"), trigger
    end
  end

  def test_retries_the_cable_after_a_confirmed_socket_closes_with_the_last_seq
    boot
    confirmed_socket
    js("frame(sockets[0], { message: { seq: 4, events: [] } })")
    js("sockets[0].onclose()")

    assert_equal [2000], js("timers.map(function (t) { return t.ms; })")
    assert_equal 0, js("xhrs.length")

    js("timers[0].f()")
    js('frame(sockets[1], { type: "welcome" })')
    identifier = JSON.parse(JSON.parse(js("sockets[1].sent[0]"))["identifier"])

    assert_equal 4, identifier["since"]
    assert_equal 0, js("xhrs.length")
  end

  def test_without_the_attribute_it_polls_as_before
    boot(cable: nil)

    assert_equal 0, js("sockets.length")
    assert_equal ["/__react_manifest/changes"], js("xhrs.map(function (x) { return x.url; })")
  end
end
