# rubocop:disable Layout/LineLength -- JS snippets as strings
require "test_helper"
require "tmpdir"
require_relative "../../fixtures/pipeline/_harness"
require "react_manifest/pipeline"

# What a second process, a staging box or a changed environment must still get right: URLs that stay buildable, digests
# that move with the bytes, and a snapshot that follows the views. Real Graph and Bundler over a throwaway app tree.
class PipelineServingTest < Minitest::Test
  include PipelineHarness

  P = ReactManifest::Pipeline
  LIB = "(function (global, factory) { typeof exports === 'object' && typeof module !== 'undefined' ? factory(exports) : " \
        "typeof define === 'function' && define.amd ? define(['exports'], factory) : " \
        "(global = global || self, factory(global.LibA = {})); }(this, function (exports) { 'use strict'; exports.v = 1; }));\n".freeze

  def setup
    @dir = File.realpath(Dir.mktmpdir("react_manifest_serving"))
    Rails.root = @dir
    ReactManifest.reset!
    write(@dir, "app/assets/javascripts/a.jsx", "function A() { return <div>{LibA.v}</div>; }")
    write(@dir, "app/assets/javascripts/b.jsx", "function B() { return <div/>; }")
    write(@dir, "vendor/assets/javascripts/liba.js", LIB)
    config = ReactManifest.configuration
    config.pipeline = :native
    config.source_roots = %w[app/assets/javascripts vendor/assets/javascripts]
    P.reset!
    P::Roots.stubs(:static).returns("users#index" => %w[A], "posts#index" => %w[B])
    P::Roots.stubs(:recorded).returns({})
  end

  def teardown
    P.reset!
    FileUtils.rm_rf(@dir)
  end

  def development!
    Rails.stubs(:env).returns(FakeRails::FakeEnv.new("development"))
    P.reset!
  end

  def test_a_process_that_rendered_no_page_builds_every_bundle_of_a_page_by_its_url
    urls = P.bundles_for(%w[A]) + [P.heal_bundle]
    P.instance_variable_set(:@registry, {})

    urls.each { |b| refute_nil P.bundle_source(b.name, b.digest), "#{b.file_name} is 404 on a second worker" }
    assert_nil P.bundle_source("page", "0" * 16)
  end

  def test_a_bundle_no_known_page_has_is_stored_when_its_tag_is_made_so_another_process_serves_it
    write(@dir, "app/assets/javascripts/c.jsx", "function C() { return <div/>; }") # no known page names it
    P.reset!
    adhoc = P.bundles_for(%w[C]).select { |b| b.name == "page" }
    P.reset! # the next worker: no registry, no snapshot, only the cache dir

    refute_empty adhoc
    adhoc.each { |b| refute_nil P.bundle_source(b.name, b.digest), "#{b.file_name} is 404 on a second worker" }
  end

  def test_a_known_page_stores_no_bundle_when_its_tag_is_made
    P.bundles_for(%w[A])
    P.bundles_for(%w[B])

    refute File.exist?(File.join(@dir, "tmp/cache/react_manifest/bundle"))
  end

  def test_a_source_with_invalid_utf8_is_still_served_by_its_url
    File.binwrite(File.join(@dir, "app/assets/javascripts/a.jsx"), "function A() { return \"caf\xE9\"; } // \xFF\n")
    P.reset!
    bundle = P.bundles_for(%w[A]).find { |b| b.files.any? { |f| f.path.end_with?("a.jsx") } }
    P.instance_variable_set(:@registry, {})

    refute_nil P.bundle_source(bundle.name, bundle.digest)
  end

  def test_development_serves_one_file_per_script_on_its_own_lines
    write(@dir, "app/assets/javascripts/lines.jsx", "const Lines = () => (\n  <p>\n    {boom()}\n  </p>\n);")
    development!

    bundles = P.bundles_for(%w[A Lines])
    bundle = bundles.find { |b| b.files.first.path.end_with?("lines.jsx") }
    code = P.bundle_source(bundle.name, bundle.digest)

    assert(bundles.all? { |b| b.files.one? })
    assert_includes code.lines[2], "boom()"
    assert_includes code, "//# sourceURL=app/assets/javascripts/lines.jsx"
  end

  def test_development_serves_a_broken_file_as_its_error_and_production_raises
    write(@dir, "app/assets/javascripts/bad.jsx", "const Bad = () => (\n  <p>{</p>\n);")
    source = lambda do
      bundle = P.bundles_for(%w[Bad]).find { |b| b.files.any? { |f| f.path.end_with?("bad.jsx") } }
      P.bundle_source(bundle.name, bundle.digest)
    end
    development!

    assert_match(%r{"path":"app/assets/javascripts/bad\.jsx","line":2,}, source.call)
    Rails.stubs(:env).returns(FakeRails::FakeEnv.new("production"))
    P.reset!
    assert_raises(ReactManifest::Transform::Error) { source.call }
  end

  def test_re_registering_a_bundle_moves_it_to_the_back_of_the_eviction_order
    names = P.bundles_for(%w[A]).map(&:file_name)
    P.bundles_for(%w[B])
    P.bundles_for(%w[A])

    assert_equal names, P.instance_variable_get(:@registry).keys.last(names.size)
  end

  def test_a_js_erb_bundle_gets_a_new_url_when_what_it_renders_changes
    write(@dir, "app/assets/javascripts/cfg.js.erb", "window.API = <%= ENV['RM_TEST_API'].inspect %>;")
    url = lambda do |value|
      ENV["RM_TEST_API"] = value
      P.reset!
      bundle = P.bundles_for(%w[A]).find { |b| b.files.any? { |f| f.path.end_with?("cfg.js.erb") } }
      [bundle.file_name, P.bundle_source(bundle.name, bundle.digest)]
    end

    one = url.call("one")
    two = url.call("two")

    refute_equal one.first, two.first
    assert_includes two.last, '"two"'
  ensure
    ENV.delete("RM_TEST_API")
  end

  def test_a_new_lazy_vendor_call_in_a_view_takes_the_vendor_file_out_of_the_eager_chunks
    development!
    before = P.bundles_for(%w[A]).flat_map { |b| b.files.map { |f| File.basename(f.path) } }

    assert_includes before, "liba.js"
    write(@dir, "app/views/layouts/application.html.erb", "<%= react_vendor_tag 'LibA' %>")
    after = P.bundles_for(%w[A]).flat_map { |b| b.files.map { |f| File.basename(f.path) } }

    refute_includes after, "liba.js", "the lazy file loads on demand, not with the page"
  end

  def test_a_page_the_dev_server_records_gets_the_layout_and_partial_roots_a_rebuild_would_give_it
    development!
    P::Roots.stubs(:static).returns("*" => %w[A], "users#index" => %w[B])
    P::Roots.stubs(:record!)
    P.send(:snapshot)
    P.record_roots("users#show", %w[B])
    recorded = P.pages["users#show"]
    P::Roots.stubs(:recorded).returns("users#show" => %w[B])
    P.invalidate!

    assert_equal %w[A B], recorded
    assert_equal P.pages["users#show"], recorded
  end

  def test_a_page_of_pure_jsx_still_gets_react_the_runtime_renders_with
    write(@dir, "vendor/assets/javascripts/react.js", "window.React = {}; window.ReactDOM = {};")
    write(@dir, "app/assets/javascripts/c.jsx", "function C() { return <div/>; }")
    P.reset!

    files = P.bundles_for(%w[C]).flat_map { |b| b.files.map { |f| File.basename(f.path) } }

    assert_includes files, "react.js"
  end

  def test_graph_digest_moves_when_a_view_moves_a_root_between_pages
    before = P.graph_digest
    P::Roots.stubs(:static).returns("users#index" => %w[A B], "posts#index" => %w[B])
    P.reset!

    refute_equal before, P.graph_digest
  end

  def test_a_deploy_without_its_sources_says_so_in_the_log
    %w[app vendor].each { |dir| FileUtils.rm_rf(File.join(@dir, dir)) }
    Rails.stubs(:env).returns(FakeRails::FakeEnv.new("production"))
    P.reset!
    Rails.logger.expects(:warn).with(regexp_matches(/no source directory/)).at_least_once

    P.bundles_for(%w[A])
  end

  def test_staging_serves_like_production_and_test_and_development_do_not
    %w[production staging].each do |env|
      Rails.stubs(:env).returns(FakeRails::FakeEnv.new(env))

      assert_predicate P, :frozen_tree?, env
    end
    %w[development test].each do |env|
      Rails.stubs(:env).returns(FakeRails::FakeEnv.new(env))

      refute_predicate P, :frozen_tree?, env
    end
  end
end
# rubocop:enable Layout/LineLength
