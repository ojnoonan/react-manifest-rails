require "test_helper"
require_relative "../../fixtures/pipeline/_harness"
require "react_manifest/pipeline/linker"

class PipelineLinkerTest < Minitest::Test
  include PipelineHarness

  P = ReactManifest::Pipeline

  def with_linker_app
    Dir.mktmpdir("react_manifest_linker") do |dir|
      FileUtils.cp_r(Dir[File.join(FIXTURES, "linker", "*")], dir)
      with_rails_root(dir) { |config| yield P::Graph.build(config), File.realpath(dir) }
    end
  end

  def test_unresolved_lists_names_nothing_in_the_closure_exports_with_the_files_that_use_them
    with_linker_app do |graph, dir|
      result = P::Linker.check(graph, ["Page"])
      assert_equal({ "missingThing" => ["#{dir}/app/assets/javascripts/page.js"] }, result[:unresolved])
    end
  end

  def test_platform_globals_vendor_exports_window_exports_and_weak_names_resolve
    with_linker_app do |graph, _|
      unresolved = P::Linker.check(graph, ["Page"])[:unresolved]
      %w[console Lib Exposed Optional Dyn helper].each { |name| refute unresolved.key?(name), name }
    end
  end

  def test_a_lazy_vendor_name_is_not_unresolved
    with_linker_app do |_, dir|
      config = ReactManifest.configuration
      config.lazy_vendor = %w[Lib]
      graph = P::Graph.build(config)

      refute_includes graph.closure(["Page"])[:vendor].map { |p| File.basename(p) }, "lib.js"
      refute P::Linker.check(graph, ["Page"])[:unresolved].key?("Lib")
      unresolved = P::Linker.check(graph, ["Page"])[:unresolved]
      assert_equal ["#{dir}/app/assets/javascripts/page.js"], unresolved["missingThing"]
    end
  end

  def test_hazards_carry_file_line_and_kind
    with_linker_app do |graph, dir|
      hazards = P::Linker.check(graph, ["Page"])[:hazards]
      path = "#{dir}/app/assets/javascripts/dynamic.js"
      assert_equal [{ file: path, line: 1, kind: "window[expr]" }, { file: path, line: 2, kind: "eval" }], hazards
    end
  end

  def test_files_outside_the_closure_do_not_count
    with_linker_app do |graph, _|
      assert_empty P::Linker.check(graph, ["Optional"])[:unresolved], "page.js is not in the closure"
    end
  end

  def test_an_undefined_root_is_unresolved
    with_linker_app do |graph, _|
      assert_equal({ "Nope" => ["(root)"] }, P::Linker.check(graph, ["Nope"])[:unresolved])
    end
  end

  def test_platform_globals_cover_builtins_and_the_dom
    globals = P::Linker.platform_globals
    %w[Promise JSON Object undefined window document fetch setTimeout localStorage URLSearchParams].each do |name|
      assert_includes globals, name
    end
    refute_includes globals, "jQuery"
  end

  def test_host_app_pages_link_and_report_their_hazards
    skip "host app not present" unless host_dir?("app/assets/javascripts")
    require "react_manifest/pipeline/roots"
    with_rails_root(HOST) do |config|
      graph = P::Graph.build(config)
      results = P::Roots.static(config).transform_values { |names| P::Linker.check(graph, names) }
      refute_empty results
      return unless ENV["PIPELINE_TIMINGS"]

      puts "host unresolved: #{results.values.flat_map { |r| r[:unresolved].keys }.uniq.sort.inspect}"
      hazards = results.values.flat_map { |r| r[:hazards] }.uniq
      puts "host hazards: #{hazards.map { |h| h.values_at(:kind, :line) }.inspect}"
    end
  end
end
