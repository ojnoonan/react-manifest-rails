require "test_helper"
require_relative "../../fixtures/pipeline/_harness"
require "react_manifest/pipeline/graph"

class PipelineGraphTest < Minitest::Test # rubocop:disable Metrics/ClassLength
  include PipelineHarness

  P = ReactManifest::Pipeline
  JS = "app/assets/javascripts".freeze

  def graph(config)
    P::Graph.build(config)
  end

  # relative, host-independent names of a closure bucket
  def names(dir, paths)
    paths.map { |p| p.delete_prefix("#{File.realpath(dir)}/").delete_prefix("#{JS}/") }
  end

  def test_closure_follows_names_transitively_including_lowercase_lib_functions_and_hooks
    with_pipeline_app do |dir, config|
      app = names(dir, graph(config).closure(["UsersIndex"])[:app])
      assert_includes app, "ux/app/users/users_index.jsx"
      assert_includes app, "ux/components/button.jsx"
      assert_includes app, "lib/format.js", "formatDate is referenced as a plain identifier"
      assert_includes app, "ux/hooks/use_counter.js"
      refute_includes app, "ux/components/unused.jsx"
      refute_includes app, "ux/app/users/users_show.jsx"
    end
  end

  def test_transitive_chain_orders_dependencies_first
    with_pipeline_app do |dir, config|
      app = names(dir, graph(config).closure(["UsersShow"])[:app])
      assert_operator app.index("ux/components/button.jsx"), :<, app.index("ux/components/panel.jsx")
      assert_operator app.index("ux/components/panel.jsx"), :<, app.index("ux/app/users/users_show.jsx")
    end
  end

  def test_extends_at_load_time_gets_base_first
    with_pipeline_app do |dir, config|
      app = names(dir, graph(config).closure(["Child"])[:app])
      assert_operator app.index("lib/base.jsx"), :<, app.index("lib/child.jsx")
    end
  end

  def test_pinned_files_are_in_every_closure_with_what_they_use
    with_pipeline_app do |dir, config|
      closure = graph(config).closure([])
      app = names(dir, closure[:app])
      assert_includes app, "lib/boot.js"
      assert_includes app, "lib/asset.js.erb"
      assert_includes app, "ux/components/panel.jsx", "boot.js references Panel"
      assert_includes app, "ux/components/button.jsx"
      refute_includes app, "application.js", "a code-less manifest is not pinned"
      assert(closure[:vendor].any? { |p| p.end_with?("lib_unknown.js") }, "vendor with unknown exports is always kept")
    end
  end

  def test_cycles_terminate_and_are_reported
    with_pipeline_app do |dir, config|
      g = graph(config)
      app = names(dir, g.closure(["CycleA"])[:app])
      assert_equal %w[lib/cycle_a.jsx lib/cycle_b.jsx], app.grep(/cycle_/).sort
      cycle = g.cycles.find { |c| c.any? { |p| p.end_with?("cycle_a.jsx") } }
      assert_equal %w[lib/cycle_a.jsx lib/cycle_b.jsx], names(dir, cycle).sort
    end
  end

  def test_duplicate_definitions_are_reported_and_all_definers_are_kept
    with_pipeline_app do |dir, config|
      g = graph(config)
      assert_equal %w[lib/dup_one.js lib/dup_two.js], names(dir, g.duplicates.fetch("sharedHelper"))
      assert_equal "lib/dup_one.js", names(dir, [g.defined_in("sharedHelper")]).first, "first writer by sorted path"
      assert_equal %w[lib/dup_one.js lib/dup_two.js], names(dir, g.closure(["sharedHelper"])[:app]).grep(/dup_/)
      assert_nil g.defined_in("NoSuchThing")
    end
  end

  def test_keep_list_forces_names_in
    with_pipeline_app do |dir, config|
      g = graph(config)
      refute_includes names(dir, g.closure(["UsersShow"])[:app]), "ux/components/unused.jsx"
      assert_includes names(dir, g.closure(["UsersShow"], keep: ["Unused"])[:app]), "ux/components/unused.jsx"
      config.keep = ["Unused"]
      assert_includes names(dir, g.closure(["UsersShow"])[:app]), "ux/components/unused.jsx",
                      "config.keep is the default"
    end
  end

  def test_unresolved_names_are_ignored_by_closure_and_reported
    with_pipeline_app do |_dir, config|
      g = graph(config)
      assert_equal %w[Nope Toast], g.unresolved(%w[UsersIndex Toast Nope Toast]).sort
      refute_nil g.closure(%w[Toast Nope])
    end
  end

  def test_directive_edges_pull_files_in
    with_pipeline_app do |dir, config|
      app = names(dir, graph(config).closure(["dirA"])[:app])
      %w[lib/dir_b.js lib/tree/t1.js lib/tree/deep/t2.js lib/flat/f1.js].each { |f| assert_includes app, f }
      refute_includes app, "lib/flat/deeper/f2.js"
      assert_operator app.index("lib/dir_b.js"), :<, app.index("lib/dir_a.js")
      assert_includes names(dir, graph(config).closure(["dirC"])[:app]), "ux/components/button.jsx"
    end
  end

  def test_vendor_follows_usage_in_load_order_externals_first
    with_pipeline_app do |dir, config|
      write(dir, "app/assets/javascripts/lib/uses_b.jsx", "const UsesB = () => <i>{LibB.b}</i>;\n")
      vendor = graph(config).closure(["UsesB"])[:vendor].map { |p| File.basename(p) }
      assert_operator vendor.index("lib_a.js"), :<, vendor.index("lib_b.js"), "LibB reads LibA"
      refute_includes vendor, "lib_c.js", "nothing uses LibC"
      refute_includes graph(config).closure(["Button"])[:vendor].map { |p| File.basename(p) }, "lib_b.js"
    end
  end

  def test_window_property_reference_counts_as_a_usage
    with_pipeline_app do |dir, config|
      write(dir, "app/assets/javascripts/lib/uses_c.jsx", "const UsesC = () => <i>{window.LibC.c}</i>;\n")
      assert(graph(config).closure(["UsesC"])[:vendor].any? { |p| p.end_with?("lib_c.js") })
    end
  end

  def test_a_lazy_vendor_file_is_never_pulled_by_linking_but_app_definers_still_are
    with_pipeline_app do |dir, config|
      config.lazy_vendor = %w[LibB]
      write(dir, "app/assets/javascripts/lib/uses_b.jsx", "const UsesB = () => <i>{LibB.b}</i>;\n")
      g = graph(config)
      closure = g.closure(["UsesB"])

      refute(closure[:vendor].any? { |p| p.end_with?("lib_b.js") })
      assert_equal(%w[lib_b.js], g.lazy_files.map { |p| File.basename(p) })
      assert_equal g.lazy_files.first, g.lazy_path("LibB")
      assert_nil g.lazy_path("LibA")
      write(dir, "app/assets/javascripts/lib/app_b.js", "window.LibB = 1;\n")
      assert(graph(config).closure(["UsesB"])[:app].any? { |p| p.end_with?("lib/app_b.js") })
    end
  end

  def test_the_vendor_bundle_leaves_a_lazy_vendor_file_out
    with_pipeline_app do |dir, config|
      config.lazy_vendor = %w[LibB]
      write(dir, "app/assets/javascripts/lib/uses_b.jsx", "const UsesB = () => <i>{LibB.b}</i>;\n")
      bundler = P::Bundler.new(graph(config), { "x#y" => ["UsesB"] }, target: 0, salt: %w[s], root: dir)
      shipped = bundler.bundles_for(["UsesB"]).flat_map(&:files)

      refute(shipped.any? { |f| f.path.end_with?("lib_b.js") })
      lazy = bundler.lazy_bundle("LibB")
      assert_equal "lib_b", lazy.name
      assert_equal File.read(lazy.files.first.path), lazy.files.first.code
      assert_nil bundler.lazy_bundle("Nope")
    end
  end

  def test_closure_is_closed_under_usage
    with_pipeline_app do |_dir, config|
      g = graph(config)
      %w[UsersIndex UsersShow dirA Child CycleA].each do |root|
        closure = g.closure([root])
        included = closure.values.flatten
        included.each do |path|
          g.files[path].usages.each do |name|
            definers = g.duplicates.fetch(name) { [g.defined_in(name)].compact }
            assert(definers.empty? || definers.any? { |d| included.include?(d) }, "#{root}: #{name} used by #{path}")
          end
        end
      end
    end
  end

  def test_rebuild_after_edit_sees_the_change
    with_pipeline_app do |dir, config|
      refute_includes names(dir, graph(config).closure(["UsersShow"])[:app]), "ux/components/unused.jsx"
      write(dir, "app/assets/javascripts/ux/app/users/users_show.jsx", "function UsersShow() { return <Unused />; }\n")
      assert_includes names(dir, graph(config).closure(["UsersShow"])[:app]), "ux/components/unused.jsx"
    end
  end

  def test_same_shape_ignores_content_but_not_definitions_or_usages
    with_pipeline_app do |dir, config|
      path = write(dir, "app/assets/javascripts/lib/shape.js", "function shapeFn() { return 'a'; }\n")
      before = graph(config)
      File.write(path, "function shapeFn() { return 'b'; }\n")
      File.utime(Time.now + 60, Time.now + 60, path)

      assert before.same_shape?(graph(config)), "a string literal edit changes no edge"
      File.write(path, "function shapeFn() { return formatDate(1); }\n")
      File.utime(Time.now + 120, Time.now + 120, path)

      refute before.same_shape?(graph(config)), "a new usage is a new edge"
    end
  end

  def test_window_assignments_and_member_reads_are_edges
    with_pipeline_app do |dir, config|
      write(dir, "app/assets/javascripts/lib/lk_page.js",
            "function lkPage() { return window.LkExposed + window['LkQuoted']; }\n")
      write(dir, "app/assets/javascripts/lib/lk_a.js", "(function () { window.LkExposed = 1; })();\n")
      write(dir, "app/assets/javascripts/lib/lk_b.js", "Object.assign(window, { LkQuoted: 2 });\n")
      app = names(dir, graph(config).closure(["lkPage"])[:app])
      page = app.index("lib/lk_page.js")
      assert_operator app.index("lib/lk_a.js"), :<, page, "window.X = defines X"
      assert_operator app.index("lib/lk_b.js"), :<, page, "Object.assign(window, {X}) defines X"
    end
  end

  def test_typeof_guarded_name_is_weak_pulls_its_definer_and_may_be_missing
    with_pipeline_app do |dir, config|
      write(dir, "app/assets/javascripts/lib/wk_page.js",
            "function wkPage() { return typeof WkOpt !== 'undefined' ? WkOpt : typeof WkGone; }\n")
      write(dir, "app/assets/javascripts/lib/wk_opt.js", "var WkOpt = 1;\n")
      g = graph(config)
      page = g.files.values.find { |f| f.path.end_with?("wk_page.js") }
      assert_equal %w[WkGone WkOpt], page.weak_imports.sort
      assert_empty page.usages
      assert_includes names(dir, g.closure(["wkPage"])[:app]), "lib/wk_opt.js"
      assert_empty g.unresolved(["wkPage"])
    end
  end

  def test_any_casing_top_level_binding_is_an_export_and_a_shadowed_name_is_not_an_import
    with_pipeline_app do |dir, config|
      write(dir, "app/assets/javascripts/lib/sh_page.js",
            "function shPage(shDep) { var shLocal = shDep; return shLocal + shLib(); }\n")
      write(dir, "app/assets/javascripts/lib/sh_lib.js", "const shLib = () => 1;\n")
      write(dir, "app/assets/javascripts/lib/sh_dep.js", "function shDep() {}\n")
      app = names(dir, graph(config).closure(["shPage"])[:app])
      assert_includes app, "lib/sh_lib.js"
      refute_includes app, "lib/sh_dep.js", "the parameter shadows the global"
    end
  end

  def test_weak_imports_are_part_of_the_shape
    with_pipeline_app do |dir, config|
      path = write(dir, "app/assets/javascripts/lib/shape_weak.js", "function shapeWeak() { return 1; }\n")
      before = graph(config)
      File.write(path, "function shapeWeak() { return typeof formatDate; }\n")
      File.utime(Time.now + 60, Time.now + 60, path)

      refute before.same_shape?(graph(config))
    end
  end

  def test_a_typeof_guard_still_pulls_its_vendor_library
    with_pipeline_app do |dir, config|
      write(dir, "app/assets/javascripts/lib/guard.js",
            "function guarded() { return typeof LibC !== 'undefined' && LibC; }\n")
      assert_includes graph(config).closure(["guarded"])[:vendor].map { |p| File.basename(p) }, "lib_c.js",
                      "a defensive typeof check still expects the library"
    end
  end

  def test_patching_a_platform_global_does_not_link_its_readers_but_a_binding_still_does
    with_pipeline_app do |dir, config|
      write(dir, "app/assets/javascripts/lib/fetch_patch.js",
            "function installFetch() { window.fetch = function () {}; }\n")
      write(dir, "app/assets/javascripts/lib/reader.js", "function reader() { return fetch('/x'); }\n")
      write(dir, "app/assets/javascripts/lib/comment.jsx", "const Comment = () => <i />;\n")
      write(dir, "app/assets/javascripts/lib/thread.jsx", "const Thread = () => <Comment />;\n")
      g = graph(config)
      refute_includes names(dir, g.closure(["reader"])[:app]), "lib/fetch_patch.js"
      assert_includes names(dir, g.closure(["Thread"])[:app]), "lib/comment.jsx",
                      "a top-level Comment shadows the DOM's"
    end
  end
end
