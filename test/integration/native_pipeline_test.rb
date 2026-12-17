require "test_helper"
require "json"
require "open3"

# Boots test/dummy on the native pipeline in a child process (Rails cannot share this process with
# FakeRails), serves every page in-process through Rack::MockRequest, fetches every bundle URL and
# parses the JS. No server, no browser.
class NativePipelineIntegrationTest < Minitest::Test
  DUMMY_APP = File.expand_path("../dummy/app", __dir__)
  PROBE = File.expand_path("native_dummy_probe.rb", __dir__)

  def app_state
    # Files only: an empty ux_manifests/ may appear when manifest.js links it.
    Dir.glob(File.join(DUMMY_APP, "**/*")).select { |f| File.file?(f) }.map { |f| [f, File.mtime(f).to_f] }
  end

  def run_probe(gemfile: "Gemfile")
    gemfile += ".ruby_3.0" if RUBY_VERSION < "3.1"
    before = app_state
    out, err, status = Bundler.with_unbundled_env do
      Open3.capture3({ "BUNDLE_GEMFILE" => File.expand_path("../dummy/#{gemfile}", __dir__) }, "bundle", "exec",
                     RbConfig.ruby, PROBE)
    end
    assert status.success?, "probe failed:\n#{err.lines.grep_v(/warning/).first(15).join}"
    [JSON.parse(out[/^REPORT(.*)$/, 1]), before]
  end

  def test_every_page_serves_parsable_native_bundles_and_writes_nothing_under_app
    report, before = run_probe

    assert_equal "native", report["pipeline"]
    assert_equal [true, "ReactManifest::ViewHelpers"], report.values_at("react_rails_loaded", "react_component_owner")
    report["pages"].each do |page, info|
      assert_equal 200, info["status"], page
      refute_empty info["urls"], "#{page} has no /rm-assets tags"
      refute info["ujs_tag"], "#{page} still includes the Sprockets react_ujs tag"
      assert_equal 0, info["sprockets_tags"], "#{page} includes Sprockets bundles"
    end
    refute_empty report["assets"]
    report["assets"].each do |url, info|
      assert_equal 200, info["status"], url
      assert_equal "public, max-age=31536000, immutable", info["cache_control"], url
      assert_nil info["parse_error"], url
    end
    assert_equal before, app_state, "native mode wrote under app/"
  end

  def test_the_runtime_replaces_react_ujs_and_every_page_carries_the_shell_script
    report, = run_probe

    report["pages"].each do |page, info|
      assert_includes info["shell_tag"], 'data-component="DemoShell"', page
    end
    vendor = report["assets"].select { |url, _| url.start_with?("/rm-assets/vendor-") }
    refute_empty vendor
    vendor.each { |url, info| refute info["has_ujs"], "#{url} still ships react_ujs" }
    runtime = report["assets"].select { |url, _| url.start_with?("/rm-assets/runtime-") }
    refute_empty runtime
    runtime.each { |url, info| assert info["has_runtime"], "#{url} lacks the mount runtime" }
  end

  def test_every_page_ships_the_heal_map_and_one_tracked_digest
    report, = run_probe

    report["pages"].each do |page, info|
      assert_equal 1, info["urls"].grep(%r{/rm-assets/heal-\h{16}\.js}).size, "#{page} lacks the heal map"
    end
    tracked = report["pages"].values.map { |info| info["track_tag"] }.uniq
    assert_equal 1, tracked.size, "every page tracks the same value"
    refute_nil report["pages"].values.first["track_tag"]
  end

  # The cheapest honest proof that the gem needs no react-rails: the same dummy, booted from a Gemfile
  # (and lock) that does not list react-rails, still serves every page and parsable bundles.
  def test_the_dummy_boots_and_serves_without_the_react_rails_gem
    report, = run_probe(gemfile: "Gemfile.no_react_rails")

    refute report["react_rails_loaded"], "React::Rails is loaded"
    report["pages"].each { |page, info| assert_equal 200, info["status"], page }
    report["assets"].each { |url, info| assert_nil info["parse_error"], url }
  end

  ORDER_SCRIPT = <<~'RUBY'.freeze
    ENV["RAILS_ENV"] = "development"
    ENV["REACT_MANIFEST_PIPELINE"] = "native"
    require File.expand_path("config/environment", ARGV.first)
    order = []
    Rails.application.load_tasks
    assets = Rake::Task["assets:precompile"]
    assets.enhance { order << :assets } # an asset pipeline the Gemfile lists after this gem
    Rake::Task["react_manifest:generate"].enhance { order << :generate }
    Kernel.send(:define_method, :system) { |*_args, **_opts| order << :native } # the fresh rake process
    assets.invoke
    puts "ORDER#{order.join(',')}"
  RUBY

  def test_the_native_precompile_runs_after_the_asset_pipeline_has_built_its_manifest
    dummy = File.expand_path("../dummy", __dir__)
    gemfile = File.join(dummy, RUBY_VERSION < "3.1" ? "Gemfile.ruby_3.0" : "Gemfile")
    out, err, status = Bundler.with_unbundled_env do
      Open3.capture3({ "BUNDLE_GEMFILE" => gemfile }, "bundle", "exec", RbConfig.ruby, "-e", ORDER_SCRIPT, dummy)
    end

    assert status.success?, err.lines.grep_v(/warning/).first(10).join
    assert_equal "generate,assets,native", out[/^ORDER(.*)$/, 1]
  end

  def test_the_hot_swap_endpoints_sit_behind_host_authorization_and_ahead_of_the_executor
    script = <<~'RUBY'
      ENV["RAILS_ENV"] = "development"
      ENV["REACT_MANIFEST_PIPELINE"] = "native"
      require File.expand_path("config/environment", ARGV.first)
      puts "STACK#{Rails.application.middleware.map(&:inspect).join(',')}"
    RUBY
    dummy = File.expand_path("../dummy", __dir__)
    gemfile = File.join(dummy, RUBY_VERSION < "3.1" ? "Gemfile.ruby_3.0" : "Gemfile")
    out, err, status = Bundler.with_unbundled_env do
      Open3.capture3({ "BUNDLE_GEMFILE" => gemfile }, "bundle", "exec", RbConfig.ruby, "-e", script, dummy)
    end
    stack = out[/^STACK(.*)$/, 1].to_s.split(",")

    assert status.success?, err.lines.grep_v(/warning/).first(10).join
    hot = stack.index("ReactManifest::HotSwap::Middleware")

    assert_operator hot, :>, stack.index("ActionDispatch::HostAuthorization")
    assert_operator hot, :<, stack.index("ActionDispatch::Executor")
  end
end
