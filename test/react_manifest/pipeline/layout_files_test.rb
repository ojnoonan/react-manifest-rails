# rubocop:disable Layout/LineLength -- view snippets as strings
require "test_helper"
require_relative "../../fixtures/pipeline/_harness"
require "react_manifest/pipeline"

# What a layout loads by itself (Sprockets or a plain script tag) stays out of the bundles.
class PipelineLayoutFilesTest < Minitest::Test
  include PipelineHarness

  P = ReactManifest::Pipeline
  LAYOUT = "app/views/layouts/application.html.erb".freeze
  JS = "app/assets/javascripts".freeze

  def with_sprockets
    added = Object.const_set(:Sprockets, Module.new) unless defined?(::Sprockets)
    yield
  ensure
    Object.send(:remove_const, :Sprockets) if added
  end

  def served(config)
    root = File.realpath(Rails.root.to_s)
    P::Sources.collect(config).select { |e| e[:served] }.map { |e| e[:path].delete_prefix("#{root}/") }.sort
  end

  def classic_app(dir)
    write(dir, "#{JS}/application.js", "//= require jquery3\n//= require active_scaffold\n//= require legacy/menu\n//= require legacy/format\n//= require legacy/card\n$(function () {});")
    write(dir, "#{JS}/legacy/menu.js", "$(document).on('click', '.menu', function () {});")
    write(dir, "#{JS}/legacy/format.js", "const LegacyFormat = { money: function (n) { return n; } };")
    write(dir, "#{JS}/legacy/card.jsx", "function LegacyCard() { return <b/>; }")
  end

  def test_sprockets_keeps_what_the_react_layout_includes_and_gem_assets_are_no_error
    with_sprockets do
      with_pipeline_app do |dir, config|
        classic_app(dir)
        write(dir, LAYOUT, %(<%= javascript_include_tag "application", "data-turbolinks-track": "reload" %>\n<%= react_bundle_tag %>))

        assert_equal %W[#{JS}/application.js #{JS}/legacy/card.jsx #{JS}/legacy/format.js #{JS}/legacy/menu.js], served(config)
        graph = P::Graph.build(config)

        assert_nil graph.defined_in("LegacyFormat"), "a second const would be a SyntaxError"
        assert_nil graph.defined_in("LegacyCard"), "Sprockets compiles the JSX it requires"
      end
    end
  end

  def test_an_include_outside_the_react_layouts_keeps_only_the_manifest_and_its_side_effects
    with_sprockets do
      with_pipeline_app do |dir, config|
        classic_app(dir)
        write(dir, LAYOUT, "<%= react_bundle_tag %>")
        write(dir, "app/views/layouts/admin.html.erb", "<%= javascript_include_tag :application %>")

        assert_equal %W[#{JS}/application.js #{JS}/legacy/menu.js], served(config)
      end
    end
  end

  def test_a_plain_script_tag_keeps_the_file_out_and_no_second_react_takes_its_place
    with_pipeline_app do |dir, config|
      config.vendor_roots = %w[public/vendor]
      write(dir, "public/vendor/react.js", "window.React = { createElement: function () {} };")
      write(dir, "public/vendor/react-dom.js", "window.ReactDOM = {};")
      layout = ->(tags) { write(dir, LAYOUT, "#{tags}<%= react_bundle_tag %>") }
      layout.call(%(<script src="/vendor/react.js"></script><script defer src="/vendor/react-dom.js?v=1"></script>))

      assert_equal %w[public/vendor/react-dom.js public/vendor/react.js], served(config)
      assert_nil P::Graph.build(config).defined_in("React"), "neither the app's copy nor the bundled one"

      layout.call(%(<!-- <script src="/vendor/react.js"></script> --><%# <script src="/vendor/react-dom.js"></script> %>))

      assert_empty served(config), "commented out: the pipeline ships them"
      assert_match %r{public/vendor/react\.js\z}, P::Graph.build(config).defined_in("React")
    end
  end

  def test_requiring_the_react_gem_in_application_js_leaves_one_react_on_the_page
    skip "react-rails not in this bundle" unless Gem.loaded_specs.key?("react-rails")
    with_sprockets do
      with_pipeline_app do |dir, config|
        config.vendor_roots = %w[public/vendor]
        write(dir, "public/vendor/react.js", "window.React = { createElement: function () {} };")
        write(dir, "#{JS}/application.js", "//= require react\n//= require react_ujs")
        write(dir, LAYOUT, %(<%= javascript_include_tag "application" %><%= react_bundle_tag %>))

        assert_nil P::Graph.build(config).defined_in("React"), "neither the gem's nor public/vendor's, which Sprockets never reads"

        write(dir, "#{JS}/application.js", "//= require react_ujs")

        assert_match %r{public/vendor/react\.js\z}, P::Graph.build(config).defined_in("React")
      end
    end
  end

  Pin = Struct.new(:path)
  Tree = Struct.new(:dir)

  def test_es_modules_and_importmap_pins_stay_with_importmap
    with_pipeline_app do |dir, config|
      write(dir, "app/javascript/application.js", %(import "@hotwired/turbo-rails"\nimport "controllers"))
      write(dir, "app/javascript/menu.js", "const x = {\n  imported,\n};")
      write(dir, "app/javascript/controllers/side.js", "window.side = 1;")
      write(dir, "app/javascript/widgets/Clock.jsx", "const Clock = () => <b/>;")
      write(dir, "vendor/javascript/stimulus.js", %(class r{}export{r as Controller};))
      modules = %w[app/javascript/application.js vendor/javascript/stimulus.js]

      assert_equal modules, served(config)

      map = Struct.new(:packages, :directories).new({ "menu" => Pin.new("menu.js") }, { "c" => Tree.new("app/javascript/controllers") })
      Object.const_set(:Importmap, Module.new)
      Rails.stubs(:application).returns(stub(importmap: map))

      assert_equal (modules + %w[app/javascript/controllers/side.js app/javascript/menu.js]).sort, served(config)
      assert P::Graph.build(config).defined_in("Clock"), "JSX is never importmap's"
    ensure
      Object.send(:remove_const, :Importmap) if defined?(::Importmap)
    end
  end

  def test_an_es_module_is_still_one_after_a_restart
    with_pipeline_app do |dir, config|
      write(dir, "app/javascript/application.js", %(import "controllers"))
      first = served(config)
      later = Time.now + 60 # the ledger skips files this fresh
      Time.stubs(:now).returns(later)
      P::Ledger.changed!(P::Sources::CACHE.keys, P::Ledger::BULK)
      Time.unstub(:now)
      P::Sources::CACHE.clear
      P::Ledger.reset!
      P::Sources.expects(:analyse).never

      assert_equal [["app/javascript/application.js"]] * 2, [first, served(config)]
    end
  end

  def test_without_sprockets_an_include_tag_claims_nothing
    skip "Sprockets is loaded" if defined?(::Sprockets)
    with_pipeline_app do |dir, config|
      write(dir, "#{JS}/application.js", "window.boot = 1;")
      write(dir, LAYOUT, %(<%= javascript_include_tag "application" %><%= react_bundle_tag %>))

      assert_empty served(config)
    end
  end
end
# rubocop:enable Layout/LineLength
