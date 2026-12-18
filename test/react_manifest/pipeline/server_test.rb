require "test_helper"
require "rack/mock"
require "zlib"

class PipelineServerTest < Minitest::Test
  DIGEST = "0123456789abcdef".freeze
  URL = "/rm-assets/page-#{DIGEST}.js".freeze

  def setup
    @downstream = ->(_env) { [200, {}, ["app"]] }
    ReactManifest::Pipeline.stubs(:bundle_source).with("page", DIGEST).returns("var A = 1;")
    ReactManifest::Pipeline.stubs(:bundle_source).with("page", "ffffffffffffffff").returns(nil)
  end

  def get(path, headers = {}, public_dir = nil)
    Rack::MockRequest.new(ReactManifest::Pipeline::Server.new(@downstream, public_dir: public_dir)).get(path, headers)
  end

  def test_serves_the_bundle_with_immutable_headers
    res = get(URL)

    assert_equal 200, res.status
    assert_equal "var A = 1;", res.body
    assert_equal "application/javascript; charset=utf-8", res["content-type"]
    assert_equal "public, max-age=31536000, immutable", res["cache-control"]
    assert_equal %("#{DIGEST}"), res["etag"]
  end

  def test_serves_a_dotted_vendor_bundle_name
    ReactManifest::Pipeline.stubs(:bundle_source).with("xlsx.full.min", DIGEST).returns("var XLSX;")
    res = get("/rm-assets/xlsx.full.min-#{DIGEST}.js")

    assert_equal 200, res.status
    assert_equal "var XLSX;", res.body
    assert_equal "public, max-age=31536000, immutable", res["cache-control"]
  end

  def test_gzips_when_accepted
    res = get(URL, "HTTP_ACCEPT_ENCODING" => "gzip, br")

    assert_equal "gzip", res["content-encoding"]
    assert_equal "var A = 1;", Zlib.gunzip(res.body)
  end

  def test_gzip_refused_with_q_zero_gets_the_plain_body
    res = get(URL, "HTTP_ACCEPT_ENCODING" => "gzip;q=0, identity")

    assert_nil res["content-encoding"]
    assert_equal "var A = 1;", res.body
  end

  def test_if_none_match_is_not_modified
    res = get(URL, "HTTP_IF_NONE_MATCH" => %("#{DIGEST}"))

    assert_equal 304, res.status
    assert_empty res.body
  end

  def test_unknown_digest_is_not_found
    assert_equal 404, get("/rm-assets/page-ffffffffffffffff.js").status
  end

  def test_other_paths_fall_through
    assert_equal "app", get("/users").body
    assert_equal "app", get("/rm-assets/not-a-bundle.js").body
  end

  def test_a_source_map_beside_a_bundle_is_a_quiet_404_not_the_apps_routing_error
    assert_equal 404, get("/rm-assets/dhtmlxgantt.js.map").status
  end

  def test_prefers_precompiled_public_files
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "page-#{DIGEST}.js"), "public copy")
      File.binwrite(File.join(dir, "page-#{DIGEST}.js.gz"), Zlib.gzip("public gz"))

      assert_equal "public copy", get(URL, {}, dir).body
      assert_equal "public gz", Zlib.gunzip(get(URL, { "HTTP_ACCEPT_ENCODING" => "gzip" }, dir).body)
    end
  end
end
