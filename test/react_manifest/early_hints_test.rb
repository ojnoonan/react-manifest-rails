require "test_helper"

class EarlyHintsTest < ReactManifestTest
  Bundle = ReactManifest::Pipeline::Bundle
  SF = Struct.new(:path)
  Request = Struct.new(:get, :html, :xhr, :headers, :sent, :supported) do
    def get_header(name) = (supported if name == "rack.early_hints")
    def get? = get
    def env = {}
    def xhr? = xhr
    def format = Struct.new(:html?).new(html)
    def send_early_hints(links) = sent << links
  end
  Controller = Struct.new(:request, :controller_path, :action_name, :view_context)
  Plain = Class.new { def javascript_path(url, **) = url }
  Prefixed = Class.new { def javascript_path(url, extname: true) = "https://cdn.test/sub#{url}#{'.js' if extname}" }

  def setup
    super
    ReactManifest.configuration.pipeline = :native
    @bundles = [Bundle.new(name: "vendor", files: [SF.new("/r/react.js")], digest: "1" * 16),
                Bundle.new(name: "page", files: [SF.new("/r/Users.jsx")], digest: "2" * 16)]
    ReactManifest::Pipeline.stubs(:static_roots).with("users#index").returns(%w[UsersIndex])
    ReactManifest::Pipeline.stubs(:bundles_for).with(%w[UsersIndex]).returns(@bundles)
  end

  def hint(get: true, html: true, xhr: false, headers: {}, supported: true)
    request = Request.new(get, html, xhr, headers, [], supported)
    ReactManifest::EarlyHints.call(Controller.new(request, "users", "index", @view || Plain.new))
    request.sent
  end

  def test_a_page_load_gets_its_chunks_as_preload_links
    assert_equal [{ "link" => "</rm-assets/vendor-#{'1' * 16}.js>; rel=preload; as=script," \
                              "</rm-assets/page-#{'2' * 16}.js>; rel=preload; as=script" }], hint
  end

  def test_a_link_is_the_url_the_script_tag_gets_under_a_root_prefix_or_asset_host
    @view = Prefixed.new
    assert_equal [{ "link" => "<https://cdn.test/sub/rm-assets/vendor-#{'1' * 16}.js>; rel=preload; as=script," \
                              "<https://cdn.test/sub/rm-assets/page-#{'2' * 16}.js>; rel=preload; as=script" }],
                 hint
  end

  def test_anything_that_is_not_a_page_load_gets_nothing
    assert_empty hint(get: false)
    assert_empty hint(html: false)
    assert_empty hint(xhr: true)
    assert_empty hint(headers: { "Turbolinks-Referrer" => "/" })
  end

  def test_a_server_without_early_hints_costs_no_tree_scan
    ReactManifest::Pipeline.expects(:bundles_for).never

    assert_empty hint(supported: false)
  end

  def test_it_stays_out_of_the_sprockets_pipeline
    ReactManifest.configuration.pipeline = :sprockets

    assert_empty hint
  end

  def test_a_failure_never_breaks_the_page
    ReactManifest::Pipeline.stubs(:bundles_for).raises("boom")

    assert_empty hint
  end
end
