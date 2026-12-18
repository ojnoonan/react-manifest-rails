require "test_helper"
require "tmpdir"

class PipelineBundlerTest < Minitest::Test
  File_ = Struct.new(:path, :digest, :kind, :pinned, keyword_init: true)

  # closure(names) = the files each root name lists, plus pinned files.
  class FakeGraph
    attr_reader :files

    def initialize(files, edges)
      @files = files.to_h { |f| [f.path, f] }
      @edges = edges
    end

    def closure(names)
      app = names.flat_map { |n| @edges.fetch(n, [n]) }.uniq
      app = (app | @files.values.select(&:pinned).map(&:path)).select { |p| @files.key?(p) }
      { vendor: ["/r/vendor/react.js"], app: app.sort_by { |p| @files[p].path } }
    end
  end

  def setup
    @files = [
      File_.new(path: "/r/vendor/react.js", digest: "v", kind: :vendor),
      File_.new(path: "/r/a.jsx", digest: "a1", kind: :app),
      File_.new(path: "/r/b.jsx", digest: "b1", kind: :app),
      File_.new(path: "/r/c.jsx", digest: "c1", kind: :app),
      File_.new(path: "/r/x.jsx", digest: "x1", kind: :app),
      File_.new(path: "/r/pin.js", digest: "p1", kind: :app, pinned: true)
    ]
    # page1 = a + c, page2 = b + c, page3 = x
    @edges = { "p1" => %w[/r/a.jsx /r/c.jsx], "p2" => %w[/r/b.jsx /r/c.jsx], "p3" => %w[/r/x.jsx] }
    @pages = { "x#1" => ["p1"], "x#2" => ["p2"], "x#3" => ["p3"] }
  end

  def bundler(files: @files, backend: "sucrase@1", pages: @pages, graph: nil, **opts)
    graph ||= FakeGraph.new(files, @edges)
    ReactManifest::Pipeline::Bundler.new(graph, pages, target: 0, salt: [backend, false], root: "/r", **opts)
  end

  def paths(bundle)
    bundle.files.map(&:path)
  end

  def edited(path, digest)
    @files.map { |f| f.path == path ? f.dup.tap { |d| d.digest = digest } : f }
  end

  def test_chunks_follow_who_uses_them
    vendor, runtime, shared, group, page = bundler.bundles_for(["p1"])

    assert_equal %w[vendor runtime shared group page], [vendor, runtime, shared, group, page].map(&:name)
    assert_equal ["/r/pin.js"], paths(shared) # every page
    assert_equal ["/r/c.jsx"], paths(group) # p1 and p2
    assert_equal ["/r/a.jsx"], paths(page) # p1 only
  end

  def test_shared_chunks_are_identical_on_every_page
    b = bundler
    shared = ->(names) { b.bundles_for(names).select { |x| x.name == "shared" }.map(&:digest) }

    assert_equal shared.call(["p1"]), shared.call(["p2"])
    assert_equal shared.call(["p1"]), shared.call(["p3"])
  end

  def test_an_edit_moves_only_the_chunk_that_holds_the_file
    first = bundler.bundles_for(["p1"])
    after = bundler(files: edited("/r/a.jsx", "a2")).bundles_for(["p1"])

    assert_equal first[0, 4].map(&:digest), after[0, 4].map(&:digest)
    refute_equal first[4].digest, after[4].digest
    refute_equal first.map(&:digest), bundler(backend: "sucrase@2").bundles_for(["p1"]).map(&:digest)
  end

  def test_loaded_bundles_are_subtracted
    b = bundler
    first = b.bundles_for(["p1"])
    delta = b.bundles_for(%w[p1 p3], loaded: first)

    assert_equal(["/r/x.jsx"], delta.flat_map { |d| paths(d) })
    assert_empty b.bundles_for(["p1"], loaded: first)
  end

  def test_where_the_gems_are_installed_does_not_change_a_url
    urls = %w[/usr/local/bundle /home/deploy/.bundle].map do |gems|
      react = "#{gems}/gems/react-rails/react.js"
      @files[0] = File_.new(path: react, digest: "v", kind: :vendor)
      graph = FakeGraph.new(@files, @edges)
      graph.define_singleton_method(:closure) { |names| super(names).merge(vendor: [react]) }
      File.stubs(:size).returns(1)
      bundler(graph: graph).bundles_for(["p1"]).first.digest
    end

    assert_equal urls[0], urls[1]
  end

  def test_no_roots_ships_the_runtime_and_the_pinned_files_but_no_component
    shipped = bundler.bundles_for([])

    assert_includes shipped.map(&:name), "runtime"
    assert_empty shipped.flat_map { |b| paths(b) } & %w[/r/p1.jsx /r/p2.jsx /r/p3.jsx]
  end

  def test_a_request_that_is_no_known_page_ships_a_partly_needed_chunk_as_an_ad_hoc_page_bundle
    pages = { "x#1" => %w[p1 p3], "x#2" => ["p2"] } # a and x always travel together
    b = bundler(pages: pages)

    assert_equal([%w[/r/a.jsx /r/x.jsx]], b.bundles_for(%w[p1 p3]).select { |x| x.name == "page" }.map { |x| paths(x) })
    assert_equal([["/r/a.jsx"]], b.bundles_for(["p1"]).select { |x| x.name == "page" }.map { |x| paths(x) })
    assert_includes b.bundles_for(["p1"]).flat_map { |x| paths(x) }, "/r/c.jsx"
  end

  class NoClosure < FakeGraph
    def closure(*) = raise("closure recomputed")
  end

  def test_inherit_reuses_the_plan_and_page_closures
    old = bundler
    first = old.bundles_for(["p1"]).map(&:digest)
    fresh = bundler(graph: NoClosure.new(edited("/r/a.jsx", "a2"), @edges))
    fresh.inherit(old)
    after = fresh.bundles_for(["p1"]).map(&:digest)

    assert_equal first[0, 4], after[0, 4]
    refute_equal first[4], after[4], "the edited page file is still re-digested"
  end

  def test_inherit_is_refused_across_targets
    old = bundler
    old.plan
    other = bundler(target: 1024)
    other.inherit(old)

    assert_equal old.plan.map(&:paths), other.plan.map(&:paths) # one file per chunk either way here
    refute_same old.plan, other.plan
  end

  def test_vendor_chunks_end_with_the_runtime_and_never_ship_react_ujs
    files = @files + [File_.new(path: "/r/vendor/react_ujs.js", digest: "u", kind: :vendor, pinned: true)]
    graph = FakeGraph.new(files, @edges)
    graph.define_singleton_method(:closure) do |names|
      super(names).merge(vendor: %w[/r/vendor/react.js /r/vendor/react_ujs.js])
    end
    vendor, runtime = bundler(graph: graph).bundles_for(["p1"])

    assert_equal ["/r/vendor/react.js"], paths(vendor)
    assert_equal [ReactManifest::Pipeline::Bundler::RUNTIME], paths(runtime)
  end

  def test_the_app_shell_is_a_root_of_every_page
    files = @files + [File_.new(path: "/r/shell.jsx", digest: "s", kind: :app)]
    @edges["Shell"] = %w[/r/shell.jsx]
    b = bundler(graph: FakeGraph.new(files, @edges), extra_roots: ["Shell"])

    assert_includes paths(b.bundles_for(["p3"]).find { |x| x.name == "shared" }), "/r/shell.jsx"
  end

  def test_a_trimmed_vendor_file_replaces_the_original_and_moves_the_digest
    trim = ReactManifest::Pipeline::Bundler::TrimmedFile.new("/r/vendor/react.js", "t", "trimmed();")
    vendor = bundler(trims: { "/r/vendor/react.js" => trim }).bundles_for(["p1"]).first

    assert_same trim, vendor.files.first
    refute_equal bundler.bundles_for(["p1"]).first.digest, vendor.digest
  end

  # A group bigger than the target is cut where a hash of the path says so. Size only decides how often, rounded to a
  # power of two, so growing a file by a byte or editing its content leaves every cut where it was.
  class WideGraph
    attr_reader :files

    def initialize(files) = @files = files.to_h { |f| [f.path, f] }
    def closure(_) = { vendor: [], app: @files.keys.sort }
  end

  def wide(dir, grow: nil)
    files = (1..60).map do |n|
      File.write(File.join(dir, "f#{n}.js"), "x" * (n == grow ? 2001 : 2000))
      File_.new(path: File.join(dir, "f#{n}.js"), digest: "d#{n}#{'g' if n == grow}", kind: :app)
    end
    ReactManifest::Pipeline::Bundler.new(WideGraph.new(files), { "a#1" => ["x"] }, target: 8192, salt: ["s", false],
                                                                                   root: dir)
  end

  def test_a_wide_group_is_cut_into_stable_chunks
    Dir.mktmpdir do |dir|
      plan = wide(dir).plan

      assert_operator plan.size, :>, 3
      assert_equal(60, plan.sum { |c| c.paths.size })
      assert plan.all? { |c| c.paths.size <= 8 }, "capped at twice the target"
      assert_equal plan.map(&:paths), wide(dir, grow: 7).plan.map(&:paths)
    end
  end
end
