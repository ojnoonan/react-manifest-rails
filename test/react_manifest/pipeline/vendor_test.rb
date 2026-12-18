require "test_helper"
require_relative "../../fixtures/pipeline/_harness"
require "react_manifest/pipeline/sources"

class PipelineVendorTest < Minitest::Test
  include PipelineHarness

  Vendor = ReactManifest::Pipeline::Vendor

  # Every file of the host app's public/vendor, hand-checked in docs/spikes/umd.md: [exports, externals, shape].
  HOST_VENDOR = {
    "axios.js" => [%w[axios], {}, :rollup],
    "babel-standalone.js" => [%w[Babel], {}, :rollup],
    "dayjs.js" => [%w[dayjs], {}, :rollup],
    "interact.js" => [%w[interact], {}, :rollup],
    "lodash.js" => [%w[_], {}, :rollup],
    "material-ui.js" => [%w[MaterialUI], { "react" => "React", "react-dom" => "ReactDOM" }, :rollup],
    "minisearch.js" => [%w[MiniSearch], {}, :rollup],
    "react-dom.js" => [%w[ReactDOM], { "react" => "React" }, :rollup],
    "react-draggable.js" => [%w[ReactDraggable], { "react" => "React", "react-dom" => "ReactDOM" }, :webpack],
    "react.js" => [%w[React], {}, :rollup],
    "regenerator-runtime.js" => [%w[regeneratorRuntime], {}, :iife],
    "turbolinks.js" => [%w[Turbolinks], {}, :rollup]
  }.freeze

  def test_fixture_umd_exports_and_externals
    a = Vendor.analyze(fx("public/vendor/lib_a.js"))
    assert_equal %w[LibA], a.exports
    assert_equal({}, a.externals)
    assert_equal :rollup, a.shape
    b = Vendor.analyze(fx("public/vendor/lib_b.js"))
    assert_equal %w[LibB], b.exports
    assert_equal({ "liba" => "LibA" }, b.externals)
    c = Vendor.analyze(fx("public/vendor/lib_c.js"))
    assert_equal %w[LibC], c.exports
    assert_equal :iife, c.shape
  end

  def test_no_detectable_global_is_unknown_and_unparseable_does_not_raise
    assert_equal :unknown, Vendor.analyze(fx("public/vendor/lib_unknown.js")).shape
    broken = Vendor.analyze(fx("mini/broken.js"))
    assert_empty broken.exports
    assert_equal :unknown, broken.shape
  end

  def test_manifest_is_cached_by_digest
    first = Vendor.analyze(fx("public/vendor/lib_a.js"))
    ReactManifest::AstExtractor.expects(:analyze_vendor).never
    again = Vendor.analyze(fx("public/vendor/lib_a.js"))
    assert_equal first.digest, again.digest
    assert_equal first.exports, again.exports
  end

  def test_every_host_vendor_file
    skip "host app not present" unless host_dir?("public/vendor")
    dir = File.join(HOST, "public/vendor")
    files = Dir[File.join(dir, "*.js")]
    assert_equal HOST_VENDOR.keys.sort, files.map { |f| File.basename(f) }.sort,
                 "a new vendor file needs an expected row"
    files.each do |file|
      exports, externals, shape = HOST_VENDOR.fetch(File.basename(file))
      m = Vendor.analyze(file)
      assert_equal exports, m.exports, "#{file} exports"
      assert_equal externals, m.externals, "#{file} externals"
      assert_equal shape, m.shape, "#{file} shape"
    end
  end

  def test_react_rails_ujs_and_react
    dir = ReactManifest::Pipeline::Sources.react_rails_dir
    skip "react-rails gem not installed" unless dir
    ujs = Vendor.analyze(File.join(dir, "lib/assets/javascripts/react_ujs.js"))
    assert_equal %w[ReactRailsUJS], ujs.exports
    assert_equal({ "react" => "React", "react-dom" => "ReactDOM", "react-dom/server" => "ReactDOMServer" },
                 ujs.externals)
    %w[production development].each do |flavour|
      react = Vendor.analyze(File.join(dir, "lib/assets/react-source", flavour, "react.js"))
      assert_equal %w[PropTypes React ReactDOM createReactClass], react.exports.sort, flavour
      assert_equal :webpack, react.shape, flavour
    end
  end
end
