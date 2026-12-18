require "test_helper"

class HotSwapNativeTest < ReactManifestTest
  P = ReactManifest::Pipeline

  def setup
    super
    @tmpdir = File.realpath(@tmpdir)
    Rails.root = @tmpdir
    ReactManifest::HotSwap.reset!
    @config = ReactManifest.configuration
    @config.pipeline = :native
    @files = {}
    P.stubs(:graph).returns(Struct.new(:files).new(@files))
    P.stubs(:current_files).returns(@files)
    P.stubs(:file_id).returns("id1")
  end

  def source(rel, code, kind: :app)
    path = File.join(@tmpdir, rel)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, code)
    a = P::Sources.app_analysis(path, code)
    @files[path] = P::SourceFile.new(path: path, kind: kind, definitions: a[:definitions], usages: a[:usages],
                                     pinned: a[:pinned])
    path
  end

  def publish(file)
    ReactManifest::HotSwap.publish_native_changes([file], [], [], @config)
  end

  def events
    ReactManifest::HotSwap.since(0, timeout: 0).last
  end

  def test_modified_file_publishes_the_store_entry_without_sprockets
    Rails.stubs(:application).raises("Sprockets must not be consulted")
    file = source("app/assets/javascripts/a.jsx", "const A = () => <div />;")
    P.expects(:compile_file).with(file).returns("var A = 1;")

    publish(file)

    assert_equal [{ kind: "js", path: "app/assets/javascripts/a.jsx", id: "id1", source: "var A = 1;", seq: 1 }], events
  end

  def test_a_vendor_file_change_reloads_so_a_lazy_vendor_is_no_different
    file = source("vendor/javascript/xlsx.js", "window.XLSX = {};", kind: :vendor)

    publish(file)

    assert_equal "reload", events.first[:kind]
  end

  def test_raw_js_with_top_level_const_swaps_instead_of_reloading
    file = source("app/assets/javascripts/lib.js", "const Limit = 5;\n")

    publish(file)

    assert_equal(["js"], events.map { |e| e[:kind] })
    assert_includes events.first[:source], "var Limit"
  end

  def test_edit_that_changes_usages_reloads
    file = source("app/assets/javascripts/a.jsx", "const A = () => <div />;")
    File.write(file, "const A = () => <Other />;")

    publish(file)

    assert_equal "reload", events.first[:kind]
  end

  def test_vendor_files_reload
    file = source("vendor/javascript/lib.js", "var L = 1;", kind: :vendor)

    publish(file)

    assert_equal "reload", events.first[:kind]
  end

  def test_compile_failure_becomes_an_error_event
    file = source("app/assets/javascripts/bad.jsx", "function B( {")

    publish(file)

    assert_equal "error", events.first[:kind]
    assert_equal ["app/assets/javascripts/bad.jsx", 1, "Unexpected token"],
                 events.first.values_at(:path, :line, :message)
  end

  def test_fixing_a_syntax_error_swaps_against_the_last_good_analysis
    file = source("app/assets/javascripts/a.jsx", "const A = () => <div />;")
    File.write(file, "const A = ( => <div />;")
    publish(file)
    @files[file] = P::SourceFile.new(path: file, kind: :app, definitions: [], usages: [], pinned: true)
    File.write(file, "const A = () => <div>fixed</div>;")
    publish(file)

    assert_equal(%w[error js], events.map { |e| e[:kind] })
  end

  def test_watcher_publishes_modify_and_never_regenerates
    file = source("app/assets/javascripts/a.jsx", "var A = 1;")
    ReactManifest::Watcher.reset_regen_state!
    ReactManifest::Generator.expects(:new).never
    P.expects(:invalidate!).at_least_once

    ReactManifest::Watcher.send(:handle_file_changes, [file], [], [], @config)

    assert_equal(["js"], events.map { |e| e[:kind] })
  end

  def test_watcher_reloads_at_once_for_added_or_removed_files
    ReactManifest::Watcher.reset_regen_state!
    ReactManifest::Generator.expects(:new).never
    P.stubs(:invalidate!)

    ReactManifest::Watcher.send(:handle_file_changes, [], ["/x/new.jsx"], [], @config)

    assert_equal(["reload"], events.map { |e| e[:kind] })
  end
end
