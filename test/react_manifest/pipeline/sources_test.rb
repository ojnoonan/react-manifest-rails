require "test_helper"
require_relative "../../fixtures/pipeline/_harness"
require "react_manifest/pipeline/sources"

class PipelineSourcesTest < Minitest::Test
  include PipelineHarness

  P = ReactManifest::Pipeline

  def scan(dir, config)
    root = File.realpath(dir)
    files = P::Sources.scan(config)
    [files, files.transform_keys { |p| p.delete_prefix("#{root}/") }]
  end

  def test_every_format_in_every_root_is_a_source
    with_pipeline_app do |dir, config|
      _, by_rel = scan(dir, config)
      %w[ux/app/users/users_index.jsx lib/format.js lib/legacy.es6 lib/mixed.js.jsx lib/asset.js.erb].each do |name|
        assert by_rel.key?("app/assets/javascripts/#{name}"), "#{name} missing"
      end
      assert by_rel.key?("app/javascript/pack.jsx"), "second source root not scanned"
    end
  end

  def test_non_sources_generated_manifests_and_excluded_dirs_are_skipped
    with_pipeline_app do |dir, config|
      _, by_rel = scan(dir, config)
      refute(by_rel.keys.any? { |p| p.end_with?("notes.txt") })
      refute(by_rel.keys.any? { |p| p.include?("ux_manifests") }, "legacy generated manifest scanned")
      refute(by_rel.keys.any? { |p| p.include?("lib/vendor/skipped") }, "exclude_paths ignored")
    end
  end

  def test_definitions_include_lowercase_and_usages_include_lowercase_globals
    with_pipeline_app do |dir, config|
      _, by_rel = scan(dir, config)
      js = "app/assets/javascripts"
      assert_equal ["formatDate"], by_rel["#{js}/lib/format.js"].definitions
      assert_equal ["useCounter"], by_rel["#{js}/ux/hooks/use_counter.js"].definitions
      assert_equal ["legacyHelper"], by_rel["#{js}/lib/legacy.es6"].definitions
      assert_equal ["Mixed"], by_rel["#{js}/lib/mixed.js.jsx"].definitions
      index = by_rel["#{js}/ux/app/users/users_index.jsx"]
      assert_equal ["UsersIndex"], index.definitions
      assert_includes index.usages, "Button"
      assert_includes index.usages, "formatDate", "plain lowercase call reference must be a usage"
      assert_includes index.usages, "useCounter"
      refute_includes index.usages, "UsersIndex"
    end
  end

  def test_pinned_rules
    with_pipeline_app do |dir, config|
      _, by_rel = scan(dir, config)
      js = "app/assets/javascripts"
      assert by_rel["#{js}/lib/boot.js"].pinned, "top-level expression statement"
      assert by_rel["#{js}/lib/asset.js.erb"].pinned, ".js.erb"
      refute by_rel["#{js}/ux/components/panel.jsx"].pinned, "propTypes/defaultProps attach to a local declaration"
      refute by_rel["#{js}/ux/components/button.jsx"].pinned
      refute by_rel["#{js}/application.js"].pinned, "a manifest with only comments is not code"
    end
  end

  def test_impure_initializer_pins_only_a_file_without_component_names
    with_pipeline_app do |dir, config|
      write(dir, "app/assets/javascripts/lib/boot_var.js", "var _boot = (function () { window.booted = true; })();\n")
      write(dir, "app/assets/javascripts/lib/ctx.jsx", "const Ctx = React.createContext();\nconst t = track();\n")
      _, by_rel = scan(dir, config)
      assert by_rel["app/assets/javascripts/lib/boot_var.js"].pinned, "side-effect initializer, no component name"
      refute by_rel["app/assets/javascripts/lib/ctx.jsx"].pinned, "a file defining a component name stays unpinned"
    end
  end

  def test_pinned_when_no_definitions_or_unparseable
    with_pipeline_app do |dir, config|
      write(dir, "app/assets/javascripts/lib/empty_call.js", "doSomething();\n")
      write(dir, "app/assets/javascripts/lib/broken.jsx", "const = ;\n")
      _, by_rel = scan(dir, config)
      assert by_rel["app/assets/javascripts/lib/empty_call.js"].pinned
      assert by_rel["app/assets/javascripts/lib/broken.jsx"].pinned, "unparseable files are never dropped"
    end
  end

  def test_window_assignment_is_an_export_not_a_side_effect
    with_pipeline_app do |dir, config|
      export = write(dir, "app/assets/javascripts/lib/page.jsx",
                     "const Page = () => <i />;\nwindow.Page = Page;\nglobalThis.Alias = Page;\n")
      registry = write(dir, "app/assets/javascripts/lib/registry.js", "window.Registry = { a: 1 };\n")
      effect = write(dir, "app/assets/javascripts/lib/effect.js", "window.Booted = bootApp();\n")
      files = P::Sources.scan(config)
      assert_equal %w[Alias Page], files[export].definitions.sort
      refute files[export].pinned
      assert_equal ["Registry"], files[registry].definitions
      refute files[registry].pinned
      assert_equal ["Booted"], files[effect].definitions
      assert files[effect].pinned, "the right-hand side runs code"
    end
  end

  def test_directive_edges
    with_pipeline_app do |dir, config|
      files, by_rel = scan(dir, config)
      js = "app/assets/javascripts"
      rel = ->(file) { file.requires.map { |p| p.delete_prefix("#{File.realpath(dir)}/#{js}/") } }
      assert_equal %w[lib/dir_b.js lib/flat/f1.js lib/tree/deep/t2.js lib/tree/t1.js],
                   rel.call(by_rel["#{js}/lib/dir_a.js"]).sort
      assert_equal ["ux/components/button.jsx"], rel.call(by_rel["#{js}/lib/dir_c.js"]),
                   "non-relative specs resolve against source roots"
      assert_equal ["lib/format.js"], rel.call(by_rel["#{js}/application.js"]),
                   "relative spec resolved, missing gem asset ignored for a code-less manifest"
      assert(files.values.all? { |f| f.requires.all? { |p| files.key?(p) } })
    end
  end

  def test_missing_directive_target_names_both_files
    with_pipeline_app do |dir, config|
      bad = write(dir, "app/assets/javascripts/lib/bad_require.js", "//= require ./nope\nfunction badRequire() {}\n")
      error = assert_raises(P::DirectiveError) { P::Sources.scan(config) }
      assert_includes error.message, bad
      assert_includes error.message, "./nope"
    end
  end

  def test_umd_in_source_root_is_vendor_by_wrapper_shape
    with_pipeline_app do |dir, config|
      _, by_rel = scan(dir, config)
      umd = by_rel["app/assets/javascripts/lib/umd_in_app.js"]
      assert_equal :vendor, umd.kind
      assert_equal ["UmdApp"], umd.definitions
      assert_equal :app, by_rel["app/assets/javascripts/lib/format.js"].kind
    end
  end

  def test_vendor_roots_are_vendor_and_unknown_exports_are_pinned
    with_pipeline_app do |dir, config|
      _, by_rel = scan(dir, config)
      assert_equal %w[LibA], by_rel["public/vendor/lib_a.js"].definitions
      assert_equal %w[LibB], by_rel["public/vendor/lib_b.js"].definitions
      assert_equal %w[LibA], by_rel["public/vendor/lib_b.js"].usages
      assert_equal %w[LibC], by_rel["public/vendor/lib_c.js"].definitions
      assert_equal :vendor, by_rel["public/vendor/lib_unknown.js"].kind
      assert by_rel["public/vendor/lib_unknown.js"].pinned, "a vendor file with no detectable global is always kept"
      refute by_rel["public/vendor/lib_a.js"].pinned
    end
  end

  def test_react_rails_react_comes_from_the_installed_gem_and_react_ujs_is_never_read
    skip "react-rails gem not installed" unless ReactManifest::Pipeline::Sources.react_rails_dir
    with_pipeline_app do |_dir, config|
      files = P::Sources.scan(config).values.select { |f| f.path.include?("/react-rails-") }
      react = files.find { |f| f.path.end_with?("react.js") }
      refute(files.any? { |f| f.path.end_with?("react_ujs.js") }, "the native runtime replaces react_ujs")
      assert_equal %w[PropTypes React ReactDOM createReactClass], react.definitions.sort
    end
  end

  def test_host_react_replaces_the_gem_react
    skip "react-rails gem not installed" unless ReactManifest::Pipeline::Sources.react_rails_dir
    with_pipeline_app do |dir, config|
      write(dir, "public/vendor/react.js", File.read(fx("public/vendor/lib_a.js")).gsub("LibA", "React"))
      files = P::Sources.scan(config).values
      refute(files.any? { |f| f.path.include?("/react-rails-") && f.path.end_with?("/react.js") },
             "two Reacts would both load")
    end
  end

  def test_without_react_rails_the_gem_ships_react_and_the_apps_own_react_still_wins
    P::Sources.stubs(:react_rails_dir).returns(nil)
    with_pipeline_app do |dir, config|
      bundled = ->(files) { files.select { |f| f.path.include?("/vendor/react-source/") } }
      assert_includes bundled.call(P::Sources.scan(config).values).flat_map(&:definitions), "ReactDOM"

      write(dir, "public/vendor/react.js", File.read(fx("public/vendor/lib_a.js")).gsub("LibA", "React"))
      assert_empty bundled.call(P::Sources.scan(config).values), "two Reacts would both load"
    end
  end

  def test_rescan_reparses_only_changed_files
    with_pipeline_app do |dir, config|
      P::Sources.scan(config)
      ReactManifest::AstExtractor.expects(:process_source).never
      ReactManifest::AstExtractor.expects(:analyze_vendor).never
      P::Sources.scan(config)
      ReactManifest::AstExtractor.unstub(:process_source)
      ReactManifest::AstExtractor.unstub(:analyze_vendor)
      path = write(dir, "app/assets/javascripts/lib/format.js",
                   "function formatDate(d) { return d; }\nfunction formatTime(d) { return d; }\n")
      calls = 0
      ReactManifest::AstExtractor.singleton_class.prepend(Module.new do
        define_method(:process_source) do |*args|
          calls += 1
          super(*args)
        end
      end)
      assert_equal %w[formatDate formatTime], P::Sources.scan(config)[path].definitions
      assert_equal 1, calls
    end
  end
end
