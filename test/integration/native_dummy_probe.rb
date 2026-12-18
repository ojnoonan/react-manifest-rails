# Child process for native_pipeline_test.rb: boots test/dummy on the native pipeline in-process (no server),
# GETs every page through Rack::MockRequest, fetches every /rm-assets URL and prints a JSON report.
ENV["RAILS_ENV"] = "development"
ENV["REACT_MANIFEST_PIPELINE"] = "native"
ENV["BUNDLE_GEMFILE"] ||= File.expand_path("../dummy/Gemfile", __dir__)
require "json"
require "rack/mock"
require "mini_racer"
require File.expand_path("../dummy/config/environment", __dir__)

def tick = Process.clock_gettime(Process::CLOCK_MONOTONIC)

mock = Rack::MockRequest.new(Rails.application)
parser = MiniRacer::Context.new
get = ->(path, headers = {}) { mock.get(path, { "HTTP_HOST" => "localhost" }.merge(headers)) }

pages = %w[/ /users /products /orders /reports /notifications /settings /admin/users /login]
report = { "pages" => {}, "assets" => {}, "pipeline" => ReactManifest.configuration.pipeline.to_s,
           "react_component_owner" => ActionView::Base.instance_method(:react_component).owner.to_s,
           "react_rails_loaded" => defined?(React::Rails) ? true : false }
t0 = tick
pages.each do |page|
  res = get.call(page)
  urls = res.body.scan(%r{src="(/rm-assets/[^"]+)"}).flatten
  report["pages"][page] = { "status" => res.status, "urls" => urls, "ujs_tag" => res.body.include?("react_ujs"),
                            "sprockets_tags" => res.body.scan(%r{src="/assets/[^"]+"}).size,
                            "react_class" => res.body.scan(/data-react-class="([^"]+)"/).flatten,
                            "track_tag" => res.body[/<meta[^>]*react-manifest-digest[^>]*>/],
                            "shell_tag" => res.body[/<script[^>]*id="react-manifest-shell"[^>]*>/] }
  urls.each do |url|
    asset = get.call(url, "HTTP_ACCEPT_ENCODING" => "gzip")
    parse_error = nil
    body = ""
    begin
      body = asset.headers["content-encoding"] == "gzip" ? Zlib.gunzip(asset.body) : asset.body
      body = body.dup.force_encoding("UTF-8")
      parser.call("Function", body)
    rescue StandardError => e
      parse_error = e.message[0, 300]
    end
    report["assets"][url] = { "status" => asset.status, "cache_control" => asset.headers["cache-control"],
                              "bytes" => asset.body.bytesize, "parse_error" => parse_error,
                              "has_ujs" => body.include?("TURBOLINKS_PERMANENT_ATTR"),
                              "has_runtime" => body.include?("react-manifest-root") }
  end
end
report["cold_all_pages_s"] = (tick - t0).round(3)
puts "REPORT#{JSON.generate(report)}"
