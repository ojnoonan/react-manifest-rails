require "test_helper"
require_relative "../../fixtures/pipeline/_harness"
require_relative "../../fixtures/transform/_harness"

# The speed layer: Tree listing cache, Ledger (analysis on disk), Store pack, Graph#patch and the fused transform.
class PipelineEngineTest < Minitest::Test
  include PipelineHarness

  P = ReactManifest::Pipeline

  def with_trusted_stats
    old = P::Ledger::RACY
    P::Ledger.send(:remove_const, :RACY)
    P::Ledger.const_set(:RACY, -1) # freshly written test files would count as racy
    yield
  ensure
    P::Ledger.send(:remove_const, :RACY)
    P::Ledger.const_set(:RACY, old)
  end

  # --- Tree ----------------------------------------------------------------------------------------------

  def test_tree_lists_what_glob_lists_and_sees_new_files_in_a_cached_directory
    Dir.mktmpdir("rm_tree") do |dir|
      FileUtils.mkdir_p(File.join(dir, "a/b"))
      FileUtils.mkdir_p(File.join(dir, ".hidden"))
      %w[x.js a/y.jsx a/b/z.js .hidden/h.js .dot.js].each { |f| File.write(File.join(dir, f), "1") }
      FileUtils.ln_s(File.join(dir, "a"), File.join(dir, "linked_dir"))
      old = Time.now - 60
      [dir, File.join(dir, "a"), File.join(dir, "a/b")].each { |d| File.utime(old, old, d) } # old enough to be cached
      want = Dir.glob(File.join(dir, "**", "*")).reject { |f| File.directory?(f) && !File.symlink?(f) }.sort

      assert_equal want, P::Tree.files(dir).sort
      File.write(File.join(dir, "a/b/new.js"), "1") # moves a/b's mtime

      assert_includes P::Tree.files(dir), File.join(dir, "a/b/new.js")
      FileUtils.rm(File.join(dir, "x.js"))

      refute_includes P::Tree.files(dir), File.join(dir, "x.js")
    end
  end

  def test_tree_sees_an_entry_added_with_the_directory_mtime_put_back
    Dir.mktmpdir("rm_tree") do |dir|
      old = Time.now - 60
      File.write(File.join(dir, "a.jsx"), "1")
      File.utime(old, old, dir)

      assert_equal [File.join(dir, "a.jsx")], P::Tree.files(dir)
      File.write(File.join(dir, "b.jsx"), "1")
      File.utime(old, old, dir) # what tar, rsync -t and cp -p do

      assert_includes P::Tree.files(dir), File.join(dir, "b.jsx")
    end
  end

  # --- Store pack ----------------------------------------------------------------------------------------

  def test_pack_survives_restart_and_a_torn_tail_is_never_served_then_truncated_away
    Dir.mktmpdir("rm_pack") do |dir|
      P::Store.new(dir).fetch_file("a") { "alpha" }
      pack = File.join(dir, "file.pack")
      good = File.size(pack)
      File.open(pack, "ab") { |f| f.write("RMP1\x00\x00\x00\x09garbage-torn-record") } # crashed writer
      reader = P::Store.new(dir)

      assert_equal "alpha", reader.fetch_file("a") { flunk "re-transformed" }
      assert_equal "beta", reader.fetch_file("b") { "beta" } # truncates the torn tail, appends whole
      assert_operator File.size(pack), :>, good
      assert_equal(%w[alpha beta], %w[a b].map { |k| P::Store.new(dir).fetch_file(k) { flunk } })
    end
  end

  def test_pack_rejects_a_flipped_byte_and_two_writers_interleave_whole_records
    Dir.mktmpdir("rm_pack") do |dir|
      one = P::Store.new(dir)
      two = P::Store.new(dir)
      one.fetch_file("a") { "alpha" }
      two.fetch_file("b") { "beta" }
      one.fetch_file("c") { "gamma" }

      assert_equal "beta", P::Store.new(dir).fetch_file("b") { flunk }
      assert_equal "gamma", two.fetch_file("c") { flunk "writer two must pick up writer one's record" }
      pack = File.join(dir, "file.pack")
      bytes = File.binread(pack)
      bytes.setbyte(bytes.bytesize - 1, bytes.getbyte(bytes.bytesize - 1) ^ 1) # last record's value
      File.binwrite(pack, bytes)

      assert_equal "alpha", P::Store.new(dir).fetch_file("a") { flunk }
      assert_equal "recomputed", P::Store.new(dir).fetch_file("c") { "recomputed" }
    end
  end

  def test_batch_appends_once
    Dir.mktmpdir("rm_pack") do |dir|
      store = P::Store.new(dir)
      store.batch do
        store.fetch_file("a") { "alpha" }
        store.fetch_file("b") { "beta" }

        refute_path_exists File.join(dir, "file.pack")
      end

      assert_equal "beta", P::Store.new(dir).fetch_file("b") { flunk }
    end
  end

  # --- Ledger --------------------------------------------------------------------------------------------

  def test_restart_with_a_ledger_parses_and_reads_nothing
    with_trusted_stats do
      with_pipeline_app do |dir, config|
        path = write(dir, "app/assets/javascripts/lib/led.jsx", "const LedFn = () => <b/>;\n")
        first = P::Sources.scan(config)[path]
        P::Ledger.flush
        P::Sources::CACHE.clear
        P::Vendor::CACHE.clear
        P::Ledger.reset!
        P::Ledger.load! # the one file a restart reads
        ReactManifest::AstExtractor.expects(:process_source).never
        ReactManifest::AstExtractor.expects(:analyze_vendor).never
        File.expects(:binread).never
        again = P::Sources.scan(config)[path]
        File.unstub(:binread)

        assert_equal first.digest, again.digest
        assert_equal first.definitions, again.definitions
      end
    end
  end

  def test_ledger_ignores_a_torn_or_foreign_file_and_a_changed_file_is_reanalysed
    with_trusted_stats do
      with_pipeline_app do |dir, config|
        path = write(dir, "app/assets/javascripts/lib/led.js", "function ledFn() {}\n")
        P::Sources.scan(config)
        P::Ledger.flush
        File.write(P::Ledger.path, '{"format":2,"engine":"x","app":[')
        P::Sources::CACHE.clear
        P::Ledger.reset!

        assert_equal ["ledFn"], P::Sources.scan(config)[path].definitions
        File.write(path, "function otherFn() {}\n")
        File.utime(Time.now + 5, Time.now + 5, path)

        assert_equal ["otherFn"], P::Sources.scan(config)[path].definitions
      end
    end
  end

  # --- Graph#patch ---------------------------------------------------------------------------------------

  def test_patch_equals_a_fresh_build_for_content_edits_and_refuses_structural_ones
    with_pipeline_app do |dir, config|
      a = write(dir, "app/assets/javascripts/lib/a.jsx", "const A = () => <b/>;\n")
      write(dir, "app/assets/javascripts/lib/b.jsx", "const B = () => <A/>;\n")
      graph = P::Graph.build(config)
      File.write(a, "const A = () => <i className=\"x\"/>;\n")
      File.utime(Time.now + 5, Time.now + 5, a)
      entries = P::Sources.collect(config)
      patched = graph.patch(entries)

      refute_nil patched
      assert_equal P::Graph.build(config, entries).files.transform_values(&:digest),
                   patched.files.transform_values(&:digest)
      names = ->(g) { g.closure(%w[B]).transform_values { |v| v.map { |p| File.basename(p) } } }

      assert_equal names.call(graph), names.call(patched)
      File.write(a, "const A = () => <C/>;\n") # a new usage moves an edge
      File.utime(Time.now + 9, Time.now + 9, a)

      assert_nil graph.patch(P::Sources.collect(config))
      write(dir, "app/assets/javascripts/lib/c.jsx", "const C = 1;\n")

      assert_nil graph.patch(P::Sources.collect(config))
    end
  end

  # --- transform ------------------------------------------------------------------------------------------

  def test_transform_keeps_every_source_line_for_every_fixture
    TransformHarness.fixture_paths.each do |path|
      source = File.binread(path).force_encoding("UTF-8")
      code = begin
        ReactManifest::Transform.transform(source, path: path).code
      rescue ReactManifest::Transform::Error
        next
      end

      assert_equal source.count("\n"), code.count("\n"), "#{File.basename(path)}: line count must not move"
    end
  end

  def test_vendor_file_without_jsx_or_lexical_bindings_is_served_as_is
    code = "(function(){ window.Lib = {}; })();\n"
    out = ReactManifest::AstExtractor.analyze_vendor(code)

    assert out["identity"]
    refute ReactManifest::AstExtractor.analyze_vendor("const x = 1;\n")["identity"]
  end

  def test_sucrase_version_constant_matches_the_bundle
    bundled = MiniRacer::Context.new.tap { |c| c.eval(File.read(ReactManifest::AstExtractor::VENDOR_SCRIPT)) }

    assert_equal ReactManifest::Transform::Sucrase::VERSION, bundled.eval("__astExtractor.sucraseVersion")
  end
end
