require "test_helper"
require "minitest/mock"
require_relative "../../fixtures/pipeline/_harness"
require "react_manifest/pipeline/vendor_shaker"
require "react_manifest/pipeline/store"

class PipelineVendorShakerTest < Minitest::Test # rubocop:disable Metrics/ClassLength
  include PipelineHarness

  P = ReactManifest::Pipeline
  Shaker = P::VendorShaker

  # Copies fixture vendor files into the temp app, writes one app file, and returns { "name" => Result }.
  def report(dir, config, vendors: { "mini/mini.js" => "mini" }, app: nil, store: nil)
    vendors.each { |src, name| FileUtils.cp(fx(src), File.join(dir, "public/vendor/#{name}.js")) }
    write(dir, "app/assets/javascripts/lib/shake_use.jsx", app) if app
    config.vendor_shake = :auto
    Shaker.report(P::Graph.build(config), config, store: store).to_h { |r| [r.name, r] }
  end

  def mini_ctx(code)
    ctx = MiniRacer::Context.new
    ctx.eval("var self = this; var React = {};")
    ctx.eval(code)
    ctx
  end

  def test_trims_a_rollup_umd_to_the_used_members_and_keeps_side_effects
    with_pipeline_app do |dir, config|
      r = report(dir, config, app: "const X = () => Mini.B();\n")["mini"]
      assert_predicate r, :trimmed?, r.reason
      assert_equal 1, r.used
      assert_operator r.raw_after, :<, r.raw_before
      assert_operator r.gzip_after, :<, r.gzip_before
      ctx = mini_ctx(r.code)
      assert_equal "undefinedfunctionundefined", ctx.eval("typeof Mini.A + typeof Mini.B + typeof Mini.C")
      assert_equal "AB", ctx.eval("Mini.B()")
      assert_equal "number", ctx.eval("typeof globalThis.__side"), "safe mode keeps an impure initialiser"
    end
  end

  def test_unrecognised_shapes_ship_untrimmed_with_a_reason
    with_pipeline_app do |dir, config|
      app = "const X = () => [Wp.a, Plain.a, Mini.A];\n"
      out = report(dir, config, app: app, vendors: { "mini/mini.js" => "mini", "mini/not_umd.js" => "not_umd",
                                                     "vendor_shake/webpack.js" => "webpack",
                                                     "vendor_shake/plain_iife.js" => "plain" })
      assert_match(/webpack|not an exports-parameter/, out["webpack"].reason)
      refute_predicate out["plain"], :trimmed?
      refute_nil out["plain"].reason
      refute_predicate out["not_umd"], :trimmed?
      refute_nil out["not_umd"].reason
      out.each_value { |r| assert_equal r.raw_before, r.raw_after unless r.trimmed? }
    end
  end

  def test_a_unit_reading_the_exports_object_ships_untrimmed
    with_pipeline_app do |dir, config|
      r = report(dir, config, vendors: { "mini/mini_hazard.js" => "hazard" },
                              app: "const X = () => Mini.A();\n")["hazard"]
      assert_match(/exports object/, r.reason)
    end
  end

  DYNAMIC = {
    "computed" => "const X = () => Mini[name];",
    "rest" => "const { A, ...others } = Mini;\nconst X = () => A;",
    "alias" => "const M = Mini;\nconst X = () => M.A;",
    "bare" => "const X = () => helper(Mini);",
    "spread" => "const X = () => ({ ...Mini });",
    "keys" => "const X = () => Object.keys(Mini);",
    "window_value" => "const X = () => [Mini.A, Object.keys(window.Mini)];",
    "for_in" => "const X = () => { for (const k in Mini) { use(k); } };",
    "string" => "const X = () => window['Mini'].A;",
    "unparseable" => "const X = Mini.A ;;; }{"
  }.freeze

  def test_every_dynamic_access_disables_trimming_and_names_file_and_line
    DYNAMIC.each do |label, source|
      with_pipeline_app do |dir, config|
        r = report(dir, config, app: "// first\n#{source}\n")["mini"]
        refute_predicate r, :trimmed?, label
        assert_match(%r{app/assets/javascripts/lib/shake_use\.jsx:\d+: }, r.reason, label)
      end
    end
  end

  def test_computed_access_points_at_the_offending_line
    with_pipeline_app do |dir, config|
      r = report(dir, config, app: "const ok = Mini.A;\nconst X = () => Mini[name];\n")["mini"]
      assert_match(/shake_use\.jsx:2: /, r.reason)
    end
  end

  def test_view_reads_keep_their_members_and_other_view_use_disables_trimming
    with_pipeline_app do |dir, config|
      write(dir, "app/views/users/legacy.html.erb", "<%# Mini.Z in a comment %><script>Mini.C();</script>\n")
      r = report(dir, config, app: "const X = () => Mini.A();\n")["mini"]
      assert_predicate r, :trimmed?, r.reason
      assert_equal 2, r.used
      ctx = mini_ctx(r.code)
      assert_equal "functionundefinedfunction", ctx.eval("typeof Mini.A + typeof Mini.B + typeof Mini.C")
    end
    with_pipeline_app do |dir, config|
      write(dir, "app/views/users/legacy.html.erb", "<script>var k = Mini[window.pick];</script>\n")
      r = report(dir, config, app: "const X = () => Mini.A();\n")["mini"]
      refute_predicate r, :trimmed?
      assert_match(%r{app/views/users/legacy\.html\.erb:1: }, r.reason)
    end
  end

  def test_a_file_the_layout_loads_counts_as_a_reader
    with_pipeline_app do |dir, config|
      legacy = "app/javascript/legacy.js"
      write(dir, legacy, "import \"./pack\";\nwindow.legacyC = function () { return Mini.C(); };\n")
      r = report(dir, config, app: "const X = () => Mini.A();\n")["mini"]
      assert_predicate r, :trimmed?, r.reason
      assert_equal "functionundefinedfunction", mini_ctx(r.code).eval("typeof Mini.A + typeof Mini.B + typeof Mini.C")
      write(dir, legacy, "import \"./pack\";\nMini.C( }\n")
      r = report(dir, config, app: "const X = () => Mini.A();\n")["mini"]
      refute_predicate r, :trimmed?
      assert_match(%r{app/javascript/legacy\.js:2: file does not parse}, r.reason)
    end
  end

  def test_assignments_to_names_the_factory_does_not_declare_are_kept
    with_pipeline_app do |dir, config|
      app = "const X = () => Mini.B();\n"
      r = report(dir, config, vendors: { "vendor_shake/attach.js" => "mini" }, app: app)["mini"]
      assert_predicate r, :trimmed?, r.reason
      ctx = mini_ctx(r.code)
      assert_equal "undefinedfunction", ctx.eval("typeof Mini.A + typeof Mini.B")
      assert_equal "functionfunction", ctx.eval("typeof globalThis.miniHelper + typeof [].miniLast")
    end
  end

  def test_config_keep_members_stay
    with_pipeline_app do |dir, config|
      config.keep = ["C"]
      r = report(dir, config, app: "const X = () => Mini.A();\n")["mini"]
      assert_predicate r, :trimmed?, r.reason
      assert_equal "functionundefinedfunction", mini_ctx(r.code).eval("typeof Mini.A + typeof Mini.B + typeof Mini.C")
    end
  end

  def test_setting_false_and_unknown_values_ship_untrimmed
    with_pipeline_app do |dir, config|
      report(dir, config, app: "const X = () => Mini.B();\n")
      [false, {}, :optimistic].each do |value|
        config.vendor_shake = value
        r = Shaker.report(P::Graph.build(config), config).find { |x| x.name == "mini" }
        refute_predicate r, :trimmed?, value.inspect
        assert_match(/vendor_shake/, r.reason)
      end
    end
  end

  def test_verification_falls_back_when_trimming_drops_something_the_namespace_getter_needs
    with_pipeline_app do |dir, config|
      out = report(dir, config, vendors: { "vendor_shake/getter.js" => "getter" }, app: "const X = () => Getter.A;\n")
      r = out["getter"]
      refute_predicate r, :trimmed?
      assert_match(/verification mismatch on A/, r.reason)
      assert_equal r.raw_before, r.raw_after
    end
  end

  def test_second_run_hits_the_store_and_a_changed_member_set_misses_it
    with_pipeline_app do |dir, config|
      Dir.mktmpdir do |cache|
        store = P::Store.new(cache)
        app = "const X = () => Mini.B();\n"
        first = report(dir, config, app: app, store: store)["mini"]
        assert_predicate first, :trimmed?
        ReactManifest::AstExtractor.stub(:shake, ->(*) { flunk "shaker re-ran on a cache hit" }) do
          again = report(dir, config, app: app, store: store)["mini"]
          assert_equal first.code, again.code
        end
        write(dir, "app/assets/javascripts/lib/shake_use.jsx", "const X = () => Mini.A();\n")
        changed = report(dir, config, store: store)["mini"]
        refute_equal first.code, changed.code, "a different member set misses the cache"
      end
    end
  end

  # ---- host corpus (read only) ----------------------------------------------------------------------------

  def host?
    host_dir?("public/vendor")
  end

  def test_host_corpus_every_untrimmed_vendor_states_why_and_material_ui_is_held_by_its_string_use
    skip "host app not present" unless host?
    P::LayoutFiles.stubs(:find).returns({}) # its layouts load every vendor file by script tag
    with_rails_root(HOST) do |config|
      config.vendor_shake = :auto
      results = Shaker.report(P::Graph.build(config), config)
      refute_empty results
      results.reject(&:trimmed?).each { |r| refute_empty r.reason.to_s, r.name }
      mui = results.find { |r| r.name == "material-ui" }
      refute_predicate mui, :trimmed?
      assert_match(/MaterialUI named in a string/, mui.reason, "the view builder hands the namespace to eval'd code")
    end
  end

  # The host's view builder names MaterialUI in a string (a runtime global list), which correctly blocks trimming.
  # Drop only that entry in a throwaway copy to prove the rest of the app trims and verifies.
  def with_host_copy
    Dir.mktmpdir("react_manifest_host") do |dir|
      FileUtils.mkdir_p(File.join(dir, "app"))
      FileUtils.mkdir_p(File.join(dir, "public"))
      FileUtils.cp_r(File.join(HOST, "app/assets"), File.join(dir, "app/assets"))
      FileUtils.cp_r(File.join(HOST, "public/vendor"), File.join(dir, "public/vendor"))
      panes = File.join(dir, "app/assets/javascripts/ux/react_view_builder/rvb_panes.js.jsx")
      File.write(panes, File.read(panes).sub('"MaterialUI", ', ""))
      with_rails_root(dir) { |config| yield dir, config }
    end
  end

  def render_ctx
    server = File.join(P::Sources.react_rails_dir, "lib/assets/react-source/production/react-server.js")
    ctx = MiniRacer::Context.new
    ctx.eval("var self=this, global=this;")
    ctx.eval(File.read(server, encoding: "UTF-8"))
    ctx.eval("var ReactDOM = { createPortal: function(c){ return c; }, flushSync: function(f){ return f(); }, " \
             "version: React.version };")
    ctx
  end

  def render_all(code, names)
    ctx = render_ctx
    ctx.eval(code)
    ctx.eval(File.read(fx("mui_cases.js")))
    ctx.eval("function __render(names) { return JSON.stringify(runCases(MaterialUI, names).out); }")
    JSON.parse(ctx.call("__render", names))
  end

  def test_host_copy_material_ui_trims_in_safe_mode_verifies_and_renders_identically
    skip "host app not present" unless host?
    skip "react-rails gem not installed" unless P::Sources.react_rails_dir
    with_host_copy do |dir, config|
      config.vendor_shake = :auto
      graph = P::Graph.build(config)
      mui = Shaker.report(graph, config).find { |r| r.name == "material-ui" }
      assert_predicate mui, :trimmed?, mui.reason
      assert_operator mui.used, :>=, 60
      assert_operator mui.raw_after, :<, mui.raw_before

      path = File.join(dir, "public/vendor/material-ui.js")
      used, = P::VendorUsage.members(graph, "MaterialUI", graph.files[File.realpath(path)], config)
      original = File.read(path, encoding: "UTF-8")
      base = render_all(original, used)
      rendered = base.reject { |_, v| v == "UNDEFINED" || v.start_with?("ERR") }
      assert_operator rendered.size, :>=, used.size - 3, "baseline renders (non-exports like `styles` may be undefined)"
      assert_equal base, render_all(mui.code, used), "trimming changed the rendering of a used member"
    end
  end
end
