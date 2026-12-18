# rubocop:disable Layout/LineLength -- golden react-rails markup is one long literal
require "test_helper"
require "bigdecimal"
require "active_support"
require "active_support/core_ext"
require "action_view"

class ViewHelpersNativeTest < ReactManifestTest
  Bundle = ReactManifest::Pipeline::Bundle
  SF = Struct.new(:path)

  def setup
    super
    ReactManifest.configuration.pipeline = :native
    @vendor = Bundle.new(name: "vendor", files: [SF.new("/r/react.js")], digest: "1" * 16)
    @runtime = Bundle.new(name: "runtime", files: [SF.new("/r/mount.js")], digest: "6" * 16)
    @shared = Bundle.new(name: "shared", files: [SF.new("/r/Btn.jsx")], digest: "2" * 16)
    @page   = Bundle.new(name: "page", files: [SF.new("/r/UsersIndex.jsx")], digest: "3" * 16)
    @heal = Bundle.new(name: "heal", files: [], digest: "5" * 16)
    ReactManifest::Pipeline.stubs(:static_roots).returns([])
    ReactManifest::Pipeline.stubs(:record_roots)
    ReactManifest::Pipeline.stubs(:heal_bundle).returns(@heal)
    ReactManifest::Pipeline.stubs(:file_ids).returns(%w[aa bb])
    ReactManifest::Pipeline.stubs(:graph_digest).returns("d" * 16)
  end

  # Only what a view gives the helper: content_tag, javascript_include_tag, safe_join. No react-rails.
  class FakeRailsView
    include ActionView::Helpers::TagHelper

    attr_reader :controller_path, :action_name, :request
    attr_accessor :output_buffer

    def initialize(ctrl = "users", action = "index")
      @controller_path = ctrl
      @action_name = action
      @request = Struct.new(:env).new({})
      @output_buffer = ActionView::OutputBuffer.new
    end

    # What react-rails would answer; only sprockets mode reaches it through super.
    def react_component(name, *)
      "<div data-react-component='#{name}'></div>"
    end

    def javascript_path(url, **) = url

    def javascript_include_tag(*names, **opts)
      marks = (opts[:data] || {}).map { |k, v| " data-#{k.to_s.tr('_', '-')}=\"#{v}\"" }.join
      marks += " nonce=\"#{opts[:nonce]}\"" if opts[:nonce]
      names.map { |name| "<script src='#{name}'#{marks}></script>" }.join
    end

    def safe_join(parts, sep = "")
      parts.join(sep)
    end
  end

  class FakeView < FakeRailsView
    include ReactManifest::ViewHelpers
  end

  def host
    @host ||= FakeView.new
  end

  def test_react_vendor_path_and_tag_use_the_lazy_bundle
    lazy = Bundle.new(name: "xlsx", files: [SF.new("/r/xlsx.js")], digest: "4" * 16)
    ReactManifest::Pipeline.stubs(:lazy_vendor).with("XLSX").returns(lazy)

    assert_equal "/rm-assets/xlsx-#{'4' * 16}.js", host.react_vendor_path("XLSX")
    assert_equal "<script src='/rm-assets/xlsx-#{'4' * 16}.js'></script>", host.react_vendor_tag("XLSX")
  end

  def test_react_vendor_path_carries_the_root_prefix_and_host_of_the_script_tag
    lazy = Bundle.new(name: "xlsx", files: [SF.new("/r/xlsx.js")], digest: "4" * 16)
    ReactManifest::Pipeline.stubs(:lazy_vendor).with("XLSX").returns(lazy)
    host.expects(:javascript_path).with("/rm-assets/xlsx-#{'4' * 16}.js", extname: false).returns("https://cdn.test/sub/rm-assets/xlsx-#{'4' * 16}.js")

    assert_equal "https://cdn.test/sub/rm-assets/xlsx-#{'4' * 16}.js", host.react_vendor_path("XLSX")
  end

  def test_react_vendor_helpers_refuse_a_name_not_in_lazy_vendor
    ReactManifest.configuration.lazy_vendor = %w[XLSX]
    ReactManifest::Pipeline.stubs(:snapshot).returns(Struct.new(:graph).new(Struct.new(:lazy_names).new(%w[XLSX])))

    assert_raises(ArgumentError) { host.react_vendor_path("Babel") }
    assert_raises(ArgumentError) { host.react_vendor_tag("Babel") }
  end

  def test_react_vendor_helpers_need_the_native_pipeline
    ReactManifest.configuration.pipeline = :sprockets

    assert_match(/native/, assert_raises(RuntimeError) { host.react_vendor_path("XLSX") }.message)
    assert_raises(RuntimeError) { host.react_vendor_tag("XLSX") }
  end

  def test_react_component_emits_only_markup_before_the_layout_tag
    host.expects(:javascript_include_tag).never
    ReactManifest::Pipeline.expects(:bundles_for).never

    assert_equal PLAIN, host.react_component("UsersIndex")
  end

  PLAIN = '<div data-react-class="UsersIndex" data-react-props="{}" data-react-cache-id="UsersIndex-0"></div>'.freeze

  # Goldens: the output of react-rails 3.3.0's React::Rails::ComponentMount (the helper sprockets mode
  # delegates to) for the same arguments, captured from test/dummy's bundle.
  def test_markup_matches_react_rails
    props = { user_name: "a<b>&\"'", n: [1, { x_y: 2 }] }

    assert_equal '<div data-react-class="Foo" data-react-props="{&quot;user_name&quot;:&quot;a\u003cb\u003e\u0026\&quot;&#39;&quot;,' \
                 '&quot;n&quot;:[1,{&quot;x_y&quot;:2}]}" data-react-cache-id="Foo-0"></div>', host.react_component("Foo", props)
    assert_equal '<span data-k="v" data-react-class="Foo" data-react-props="{&quot;a&quot;:1}" data-react-cache-id="Foo-0" ' \
                 'id="react-app" class="x y"></span>',
                 host.react_component("Foo", { a: 1 }, { id: "react-app", class: "x y", tag: :span, data: { k: "v" } })
    assert_equal '<section data-react-class="Foo" data-react-props="{}" data-react-cache-id="Foo-0"></section>',
                 host.react_component("Foo", {}, :section)
    assert_equal '<div data-react-class="Foo" data-react-props="{&quot;a&quot;:1}" data-react-cache-id="Foo-0"></div>',
                 host.react_component("Foo", '{"a":1}')
  end

  def test_camelize_props_per_call_and_by_config
    golden = '<div data-react-class="Foo" data-react-props="{&quot;firstName&quot;:{&quot;deepKey&quot;:1}}" ' \
             'data-react-cache-id="Foo-0"></div>'

    assert_equal golden, host.react_component("Foo", { first_name: { deep_key: 1 } }, { camelize_props: true })
    ReactManifest.configuration.camelize_props = true

    assert_equal golden, host.react_component("Foo", { first_name: { deep_key: 1 } })
  end

  def test_a_block_becomes_the_content
    html = host.react_component("Foo") { "inner" }

    assert_equal '<div data-react-class="Foo" data-react-props="{}" data-react-cache-id="Foo-0">inner</div>', html
  end

  def test_prerender_is_refused
    error = assert_raises(ArgumentError) { host.react_component("Foo", {}, prerender: true) }

    assert_match(/prerender is not supported/, error.message)
  end

  def test_a_layout_body_component_is_persistent
    ReactManifest::Pipeline.stubs(:bundles_for).returns([])
    host.react_bundle_tag

    assert_equal '<div data-react-persist="true" data-react-class="Foo" data-react-props="{}" ' \
                 'data-react-cache-id="Foo-0"></div>', host.react_component("Foo")
  end

  def test_the_config_script_carries_shell_name_and_props_escaped
    ReactManifest.configuration.app_shell = "Shell"
    ReactManifest.configuration.app_shell_props = ->(view) { { page: view.controller_path, html: "</script>" } }
    ReactManifest::Pipeline.stubs(:bundles_for).returns([])

    tag = host.react_bundle_tag

    assert_match(
      %r{\A<script type="application/json" id="react-manifest-shell" data-component="Shell">}, tag
    )
    assert_includes tag, "\\u003c/script\\u003e"
    assert_equal 1, tag.scan("</script>").size - tag.scan("<script src").size, "the config script closes once"
  end

  def test_no_shell_means_no_component_attribute
    ReactManifest::Pipeline.stubs(:bundles_for).returns([])

    refute_includes host.react_bundle_tag, "data-component"
  end

  def test_turbolinks_false_is_passed_to_the_runtime
    ReactManifest.configuration.turbolinks = false
    ReactManifest::Pipeline.stubs(:bundles_for).returns([])

    assert_includes host.react_bundle_tag, 'data-turbolinks="false"'
  end

  def test_in_development_the_hot_swap_client_comes_before_the_first_chunk
    Rails.stubs(:env).returns(FakeRails::FakeEnv.new("development"))
    ReactManifest::Pipeline.stubs(:bundles_for).returns([@vendor, @runtime, @page])

    tag = host.react_bundle_tag

    assert_operator tag.index("__react_manifest/client.js"), :<, tag.index(@vendor.url)
  end

  def test_layout_tag_ships_bundles_for_rendered_and_static_roots
    ReactManifest::Pipeline.stubs(:static_roots).with("users#index").returns(%w[Footer])
    ReactManifest::Pipeline.expects(:record_roots).with("users#index", %w[UsersIndex Footer])
    ReactManifest::Pipeline.expects(:bundles_for).with(%w[UsersIndex Footer]).returns([@vendor, @runtime, @shared, @page])
    host.react_component("UsersIndex")

    tags = host.react_bundle_tag

    assert_equal 6, tags.scan("<script").size # config + vendor, runtime, shared, page + heal
    assert_equal 5, tags.scan("<script src").size
    assert_operator tags.index("runtime-"), :<, tags.index("heal-"), "heal runs after the runtime ..."
    assert_operator tags.index("heal-"), :<, tags.index("shared-"), "... and before any app chunk"
    assert_includes tags, "/rm-assets/vendor-#{'1' * 16}.js"
    assert_includes tags, "/rm-assets/heal-#{'5' * 16}.js"
    refute_includes tags.scan("<script src[^\n]*").join, "turbolinks", "no chunk is tracked: a page lists its own"
  end

  def test_the_heal_tag_lists_the_files_the_pages_own_chunks_carry
    ReactManifest::Pipeline.expects(:file_ids).with([@vendor, @runtime, @page]).returns(%w[aa bb])
    ReactManifest::Pipeline.stubs(:bundles_for).returns([@vendor, @runtime, @page])

    heal = host.react_bundle_tag.lines.grep(/heal-/).join

    assert_includes heal, 'data-rm-files="aa,bb"'
  end

  # Tracking one element whose value is the same on every page, whichever chunks the page lists.
  def test_one_meta_carries_the_graph_digest_for_turbolinks_and_turbo_to_track
    ReactManifest::Pipeline.stubs(:bundles_for).returns([@vendor, @page])

    tags = host.react_bundle_tag

    assert_equal 1, tags.scan("<meta").size
    assert_includes tags, %(name="react-manifest-digest" content="#{'d' * 16}" data-turbolinks-track="reload" data-turbo-track="reload")
  end

  def test_every_gem_script_tag_carries_the_apps_csp_nonce
    host.define_singleton_method(:content_security_policy_nonce) { "n0nce" }
    ReactManifest::Pipeline.stubs(:bundles_for).returns([@vendor, @runtime, @page])

    assert_equal 4, host.react_bundle_tag.scan(/<script src=[^>]* nonce="n0nce">/).size
  end

  def test_no_nonce_attribute_without_a_nonce_generator
    ReactManifest::Pipeline.stubs(:bundles_for).returns([@vendor])

    refute_includes host.react_bundle_tag, "nonce"
  end

  def test_a_component_in_the_layout_body_brings_only_the_missing_bundles
    extra = Bundle.new(name: "page", files: [SF.new("/r/Nav.jsx")], digest: "4" * 16)
    ReactManifest::Pipeline.stubs(:bundles_for).with([]).returns([@page])
    host.react_bundle_tag
    ReactManifest::Pipeline.stubs(:bundles_for).with(%w[Nav], loaded: [@page]).returns([extra])

    html = host.react_component("Nav")

    assert_includes html, "/rm-assets/page-#{'4' * 16}.js"
    assert_includes html, 'data-react-class="Nav"'
    assert_includes html, "data-react-persist"
  end

  def test_no_controller_means_no_tags
    ReactManifest::Pipeline.expects(:bundles_for).never

    assert_equal "", FakeView.new(nil).react_bundle_tag
  end

  def test_mail_gets_no_scripts
    mailer = Class.new
    Object.const_set(:ActionMailer, Module.new.tap { |m| m.const_set(:Base, mailer) })
    ReactManifest::Pipeline.expects(:bundles_for).never
    view = FakeView.new("user_mailer")
    view.define_singleton_method(:controller) { mailer.new }

    assert_equal "", view.react_bundle_tag
  ensure
    Object.send(:remove_const, :ActionMailer)
  end

  def test_sprockets_mode_never_consults_the_native_pipeline
    ReactManifest.configuration.pipeline = :sprockets
    ReactManifest::Pipeline.expects(:bundles_for).never
    ReactManifest::Pipeline.expects(:static_roots).never

    assert_equal "<div data-react-component='UsersIndex'></div>", host.react_component("UsersIndex")
  end
end
# rubocop:enable Layout/LineLength
