require "test_helper"
require "json"
require "zlib"

# The facade over a throwaway app tree, with Graph and Roots doubled so only Store, Bundler,
# Transform and the file system are real.
class PipelineFacadeTest < ReactManifestTest # rubocop:disable Metrics/ClassLength
  P = ReactManifest::Pipeline
  SF = Struct.new(:path, :digest, :kind, :pinned, :definitions, keyword_init: true)

  # Every app file is its own root name; B and C both use A.
  class FakeGraph
    attr_reader :files

    # *.js files are vendor; XLSX is the one lazy vendor global.
    def initialize(dir)
      @files = Dir.glob(File.join(dir, "*.{jsx,js}")).to_h do |f|
        [f, SF.new(path: f, digest: Digest::SHA256.file(f).hexdigest, kind: f.end_with?(".js") ? :vendor : :app,
                   definitions: [File.basename(f).sub(/\..*/, "")])]
      end
    end

    def defined_in(name) = @files.keys.find { |p| File.basename(p).sub(/\..*/, "") == name }

    def lazy_names = ReactManifest.configuration.lazy_vendor.map(&:to_s)
    def keep = []
    def inferred_keep = []
    def lazy_files = lazy_names.empty? ? [] : files.keys.grep(/xlsx\.min\.js\z/)
    def lazy_path(name) = (lazy_files.first if name == "XLSX")

    def closure(names)
      wanted = names.flat_map { |n| n == "A" ? ["A"] : ["A", n] }.uniq
      { vendor: [], app: wanted.filter_map { |n| @files.keys.find { |p| File.basename(p, ".jsx") == n } } }
    end
  end

  def setup
    super
    @tmpdir = File.realpath(@tmpdir)
    Rails.root = @tmpdir
    @src = File.join(@tmpdir, "app/assets/javascripts")
    FileUtils.mkdir_p(@src)
    write("A", "function A() { return <div/>; }")
    write("B", "function B() { return <A/>; }")
    write("C", "function C() { return <A/>; }")
    ReactManifest.configuration.pipeline = :native
    ReactManifest.configuration.source_roots = ["app/assets/javascripts"]
    P.reset!
    P::Graph.stubs(:build).returns(nil) # replaced by #reload
    P::Roots.stubs(:static).returns("b#i" => %w[B], "c#i" => %w[C])
    P::Roots.stubs(:recorded).returns({})
    reload
  end

  def teardown
    P.reset!
    super
  end

  def write(name, code)
    File.write(File.join(@src, "#{name}.jsx"), code)
  end

  def reload
    graph = FakeGraph.new(@src)
    P::Graph.stubs(:build).returns(graph)
    P.invalidate!
  end

  # Sees every fused analysis-and-transform call while a test sets FusedCalls.sink.
  module FusedCalls
    class << self
      attr_accessor :sink
    end

    def process_source(content, path)
      FusedCalls.sink&.push(File.basename(path))
      super
    end
  end
  ReactManifest::AstExtractor.singleton_class.prepend(FusedCalls)

  # Every place a file is transformed: Transform.transform, and the analysis parse that lowers the file as well.
  def counting_transform
    calls = []
    original = ReactManifest::Transform.method(:transform)
    ReactManifest::Transform.define_singleton_method(:transform) do |*args, **kw|
      calls << File.basename(kw[:path])
      original.call(*args, **kw)
    end
    FusedCalls.sink = calls
    yield calls
  ensure
    FusedCalls.sink = nil
    ReactManifest::Transform.define_singleton_method(:transform, original)
  end

  def build_all
    bundles = %w[B C].flat_map { |n| P.bundles_for([n]) }.uniq(&:file_name)
    bundles.map { |b| [b.file_name, P.bundle_source(b.name, b.digest)] }
  end

  def test_native_flag_follows_config
    assert P.native?
    ReactManifest.configuration.pipeline = :sprockets

    refute P.native?
  end

  def test_shared_and_page_split_over_known_pages
    shared, page = P.bundles_for(["B"]).reject { |b| b.name == "runtime" }

    assert_equal %w[shared page], [shared.name, page.name]
    assert_equal(["A.jsx"], shared.files.map { |f| File.basename(f.path) })
    assert_equal(["B.jsx"], page.files.map { |f| File.basename(f.path) })
  end

  def test_bundle_source_concatenates_transformed_files
    source = P.bundle_source(*P.bundles_for(["B"]).find { |b| b.name == "page" }.then { |b| [b.name, b.digest] })

    assert_includes source, "React.createElement"
    refute_includes source, "<div/>"
  end

  def test_unknown_bundle_is_nil
    assert_nil P.bundle_source("page", "f" * 16)
  end

  def test_warm_restart_transforms_nothing
    build_all
    P.reset!
    reload

    counting_transform do |calls|
      assert_equal 4, build_all.size # runtime, shared, B, C
      assert_empty calls
    end
  end

  def test_one_edit_transforms_only_that_file_and_rebuilds_its_bundle
    before = build_all.to_h
    write("B", "function B() { return <A x=\"1\"/>; }")
    reload

    counting_transform do |calls|
      after = build_all.to_h

      assert_equal ["B.jsx"], calls
      assert_equal 1, (after.keys - before.keys).size
      assert_equal 3, (after.keys & before.keys).size
    end
  end

  def test_a_built_bundle_stays_servable_after_an_edit_but_an_unbuilt_stale_one_is_not_found
    built = P.bundles_for(["B"]).last
    P.bundle_source(built.name, built.digest)
    unbuilt = P.bundles_for(["C"]).last
    write("B", "function B() { return null; }")
    write("C", "function C() { return null; }")
    reload

    assert_includes P.bundle_source(built.name, built.digest), "React.createElement(A"
    assert_nil P.bundle_source(unbuilt.name, unbuilt.digest)
  end

  def test_compile_failure_names_the_file
    write("B", "function B( {")
    reload
    error = assert_raises(ReactManifest::Transform::Error) { P.bundle_source("page", P.bundles_for(["B"]).last.digest) }

    assert_includes error.message, "B.jsx"
  end

  def test_js_erb_is_rendered_before_the_transform
    erb = File.join(@src, "env.js.erb")
    File.write(erb, "var ENV_NAME = <%= 'prod'.to_json %>;")

    assert_equal "var ENV_NAME = \"prod\";", P.compile_file(erb).strip
  end

  def write_xlsx(code)
    File.write(File.join(@src, "xlsx.min.js"), code)
    reload
  end

  def with_lazy_xlsx(code = "window.XLSX = 1;")
    ReactManifest.configuration.lazy_vendor = %w[XLSX]
    write_xlsx(code)
  end

  def test_lazy_vendor_is_its_own_whole_file_bundle_that_server_can_build
    with_lazy_xlsx("window.XLSX = <1>; // not jsx")
    bundle = P.lazy_vendor("XLSX")

    assert_match(%r{\A/rm-assets/xlsx\.min-\h{16}\.js\z}, bundle.url)
    assert_equal "window.XLSX = <1>; // not jsx", P.bundle_source(bundle.name, bundle.digest)
    refute(P.bundles_for(["B"]).any? { |b| b.files.any? { |f| f.path.end_with?("xlsx.min.js") } })
  end

  def test_lazy_vendor_refuses_unlisted_and_unexported_names
    with_lazy_xlsx

    assert_match(/is not lazy/, assert_raises(ArgumentError) { P.lazy_vendor("Babel") }.message)
    ReactManifest.configuration.lazy_vendor = %w[XLSX Babel]
    assert_match(/no vendor file exports Babel/, assert_raises(ArgumentError) { P.lazy_vendor("Babel") }.message)
  end

  def test_js_erb_can_call_react_vendor_path_and_a_vendor_edit_changes_the_url_and_bundle_digests
    with_lazy_xlsx
    erb = File.join(@src, "xlsx_url.js.erb")
    File.write(erb, "var XLSX_URL = \"<%= react_vendor_path('XLSX') %>\"; var a = <%= asset_path('x.png') rescue 0 %>;")
    before_url = P.lazy_vendor("XLSX").url
    before_digests = P.bundles_for(["B"]).map(&:digest)

    assert_includes P.compile_file(erb), %(var XLSX_URL = "#{before_url}")

    write_xlsx("window.XLSX = 2;")

    refute_equal before_url, P.lazy_vendor("XLSX").url
    assert_includes P.compile_file(erb), %(var XLSX_URL = "#{P.lazy_vendor('XLSX').url}")
    assert_empty before_digests & P.bundles_for(["B"]).map(&:digest), "an erb bundle must not be served stale"
  end

  def test_precompile_writes_the_lazy_vendor_and_lists_it
    with_lazy_xlsx
    out = File.join(@tmpdir, "public/assets/rm")
    file = P.lazy_vendor("XLSX").file_name
    manifest = P::Precompile.call(out)

    assert_includes manifest[:bundles].keys, file
    assert_equal "window.XLSX=1;", File.read(File.join(out, file)) # production bundles are minified
    assert_equal "window.XLSX=1;", Zlib.gunzip(File.binread(File.join(out, "#{file}.gz")))
    assert_includes JSON.parse(File.read(File.join(out, "manifest.json")))["bundles"].keys, file
  end

  def test_precompile_writes_public_files_and_a_manifest_and_nothing_under_app
    app_before = Dir.glob(File.join(@tmpdir, "app/**/*"))
    out = File.join(@tmpdir, "public/assets/rm")
    manifest = P::Precompile.call(out)

    assert_equal %w[* b#i c#i], manifest[:pages].keys
    manifest[:bundles].each_key do |file|
      assert_equal File.read(File.join(out, file)), Zlib.gunzip(File.binread(File.join(out, "#{file}.gz")))
    end
    assert_equal manifest.to_json.size, JSON.parse(File.read(File.join(out, "manifest.json"))).to_json.size
    assert_equal app_before, Dir.glob(File.join(@tmpdir, "app/**/*"))
    refute File.exist?(File.join(@tmpdir, "app/assets/javascripts/ux_manifests"))
  end

  def test_precompile_that_fails_leaves_no_empty_or_temporary_file
    out = File.join(@tmpdir, "public/assets/rm")
    P.stubs(:bundle_source).returns("var A;").then.returns(nil)

    assert_raises(StandardError) { P::Precompile.call(out) }
    left = Dir.children(out)

    assert_empty left.grep(/\.tmp\z/)
    left.grep(/\.js\z/).each { |f| refute_empty File.read(File.join(out, f)), "#{f} is empty" }
  end

  def test_late_recording_in_development_writes_only_new_names_once
    Rails.stubs(:env).returns(FakeRails::FakeEnv.new("development"))
    P::Roots.expects(:record!).with(anything, "d#i", %w[A B]).once
    reload
    P.record_roots("d#i", %w[A B])
    P.record_roots("d#i", %w[A])
  end

  def test_recording_is_a_no_op_outside_development
    P::Roots.expects(:record!).never
    P.record_roots("d#i", %w[A])
  end

  def test_static_roots_widen_with_partials_and_layouts_and_pseudo_pages_are_not_pages
    P::Roots.stubs(:static).returns("*" => %w[Nav], "b#*" => %w[Part], "b#i" => %w[B], "orphan#*" => %w[Z])
    reload

    assert_equal %w[Nav Part B], P.static_roots("b#i")
    assert_equal %w[Nav], P.static_roots("c#i")
    assert_equal %w[Nav Part], P.static_roots("b#other")
  end

  def test_with_snapshot_checks_the_tree_once_per_pin
    P.expects(:tree_fingerprint).once.returns([[1, 2], nil])
    P.with_snapshot({}) do
      P.static_roots("b#i")
      P.bundles_for(%w[B])
      P.bundles_for(%w[C])
    end

    assert_nil Thread.current[:react_manifest_pin], "the pin does not outlive the block"
  end

  def test_without_a_pin_every_call_checks_the_tree
    P.expects(:tree_fingerprint).twice.returns([[1, 2], nil])
    P.static_roots("b#i")
    P.bundles_for(%w[B])
  end

  def test_a_changed_file_keeps_the_chunk_plan_when_the_graph_shape_is_unchanged
    plan = P.send(:snapshot).bundler.plan
    prev = P.send(:snapshot)
    FakeGraph.any_instance.stubs(:same_shape?).returns(true)
    snap = P.send(:build_snapshot, [[3, 4], nil], prev)

    assert_same plan, snap.bundler.plan
    FakeGraph.any_instance.stubs(:same_shape?).returns(false)

    refute_same plan, P.send(:build_snapshot, [[5, 6], nil], prev).bundler.plan
  end
end
