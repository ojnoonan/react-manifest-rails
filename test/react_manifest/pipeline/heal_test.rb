# rubocop:disable Layout/LineLength -- JS snippets as strings
require "test_helper"
require "tmpdir"
require_relative "../../fixtures/pipeline/_harness"
require "react_manifest/pipeline"

# The server half of self-healing (runtime/heal.js has its own test): the name map, the chunks that hold one file
# with what it needs, and the id lists every chunk ends with.
class PipelineHealTest < Minitest::Test
  include PipelineHarness

  P = ReactManifest::Pipeline

  def setup
    @dir = Dir.mktmpdir("react_manifest_heal")
    Rails.root = @dir
    ReactManifest.reset!
    @src = File.join(@dir, "app/assets/javascripts")
    write(@dir, "app/assets/javascripts/a.jsx", "function UsersIndex() { return <Shared/>; }")
    write(@dir, "app/assets/javascripts/shared.jsx", "function Shared() { return helperText(); }")
    write(@dir, "app/assets/javascripts/helper.js", "function helperText() { return 'x'; }")
    write(@dir, "app/assets/javascripts/orphan.jsx", "function Orphan() { return <Shared/>; }\nfunction useOrphan() {}\nconst MAX_ROWS = 3;")
    write(@dir, "app/assets/javascripts/lonely.jsx", "function Lonely() { return null; }")
    config = ReactManifest.configuration
    config.pipeline = :native
    config.source_roots = ["app/assets/javascripts"]
    P.reset!
    P::Roots.stubs(:static).returns("users#index" => %w[UsersIndex], "other#index" => %w[Lonely])
    P::Roots.stubs(:recorded).returns({})
  end

  def teardown
    P.reset!
    FileUtils.rm_rf(@dir)
  end

  def id_of(name)
    P.send(:snapshot).bundler.heal_map.find { |_, names| names.include?(name) }&.first
  end

  def test_the_map_holds_every_global_of_every_app_file_even_ones_no_page_reaches
    map = P.send(:snapshot).bundler.heal_map

    assert_equal [%w[Lonely], %w[MAX_ROWS Orphan useOrphan], %w[Shared], %w[UsersIndex], %w[helperText]], map.values.sort
  end

  def test_a_heal_chunk_is_the_one_file_with_one_marker_and_no_closure
    bundle = P.heal_bundles.find { |b| b.name == "heal-#{id_of('Orphan')}" }
    source = P.bundle_source(bundle.name, bundle.digest)

    assert_equal [id_of("Orphan")], source.scan(%r{^//#rm:(\w+)$}).flatten
    refute_includes source, "function Shared", "what it reads is healed by its own reads, not shipped with it"
    refute_includes source, "__rmR", "a heal chunk is run by the runtime, which records the ids itself"
  end

  def test_a_chunk_of_another_graph_or_an_unknown_file_is_not_built
    id = id_of("Orphan")

    assert_nil P.bundle_source("heal-#{id}", "0" * 16)
    assert_nil P.bundle_source("heal-0000000000", P.graph_digest)
  end

  def test_heal_chunks_are_built_on_request_and_never_fill_the_registry
    before = P.instance_variable_get(:@registry).size
    P.heal_bundles
    P.heal_bundles.each { |b| P.bundle_source(b.name, b.digest) }

    assert_equal before + 1, P.instance_variable_get(:@registry).size, "only the map is registered"
  end

  def test_every_file_in_a_chunk_notes_that_it_ran_before_it_runs
    bundle = P.bundles_for(%w[UsersIndex]).find { |b| b.files.any? { |f| f.path.end_with?("a.jsx") } }
    source = P.bundle_source(bundle.name, bundle.digest)

    assert_operator source.index(%((window.__rmR=window.__rmR||[]).push("#{id_of('UsersIndex')}");)), :<, source.index("function UsersIndex")
  end

  def test_a_directive_never_makes_the_files_around_it_strict
    write(@dir, "app/assets/javascripts/strict.js", "// header\n'use strict';\nfunction Strict() {}")
    write(@dir, "app/assets/javascripts/zloose.js", "function Loose() { leaked = 1; return leaked; }")
    P.invalidate!
    sources = P.bundles_for(%w[Strict Loose]).filter_map { |b| P.bundle_source(b.name, b.digest) if b.name != "runtime" }
    source = sources.join("\n;\n")

    assert_equal 1, source.scan(%r{^\(window\.__rmR=window\.__rmR\|\|\[\]\)\.push\("#{id_of('Strict')}"\);\n(?:\s*//[^\n]*\n)?'use strict'}).size, "noted first, directive after"
    refute_match(/\A\s*['"]use strict['"]/, source, "no chunk starts with a directive")
  end

  def test_the_files_a_bundle_list_carries_are_what_the_heal_tag_names
    bundles = P.bundles_for(%w[UsersIndex])

    assert_includes P.file_ids(bundles), id_of("UsersIndex")
    assert_equal P.file_ids(bundles).uniq, P.file_ids(bundles)
  end

  def test_the_graph_digest_changes_with_any_file_and_the_map_url_carries_it
    before = P.graph_digest
    map = P.bundle_source("heal", P.heal_bundle.digest)

    assert_includes map, "/rm-assets/heal-%-#{before}.js"
    assert_match(/\Awindow\.__rmH=\{/, map)
    File.write(File.join(@src, "helper.js"), "function helperText() { return 'y'; }")
    P.invalidate!

    refute_equal before, P.graph_digest
  end

  def test_precompile_emits_the_map_and_a_chunk_per_file
    out = File.join(@dir, "public/assets/rm")
    manifest = P::Precompile.call(out)
    names = manifest[:bundles].keys

    assert_equal 1, names.grep(/\Aheal-\h{16}\.js\z/).size
    assert_equal 5, names.grep(/\Aheal-\h{10}-\h{16}\.js\z/).size
    assert_equal P.bundle_source("heal-#{id_of('Shared')}", P.graph_digest), File.read(File.join(out, "heal-#{id_of('Shared')}-#{P.graph_digest}.js"))
  end
end
# rubocop:enable Layout/LineLength
