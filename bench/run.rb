# Asset-pipeline benchmark for the current Sprockets + react-rails (Babel 5 via ExecJS) path.
#
#   bundle exec ruby bench/run.rb                       # all runtimes, N=5
#   BENCH_N=7 bundle exec ruby bench/run.rb MiniRacer   # chosen runtimes
#
# The parent re-runs itself once per runtime (EXECJS_RUNTIME is fixed at process start) and prints
# markdown tables. Raw samples land in bench/results/<runtime>.json. Uses test/dummy/Gemfile
# (react-rails 3.3.0, sprockets 4.2.2) and a minimal in-process Rails app: no server, no browser.
require "json"
require "fileutils"
require "zlib"

HERE = __dir__
RUNTIMES = %w[MiniRacer JavaScriptCore Node].freeze
N = Integer(ENV.fetch("BENCH_N", 5))

def stats(a)
  s = a.sort
  { "median" => s[(s.size - 1) / 2], "p90" => s[[(s.size * 0.9).ceil - 1, 0].max], "n" => s.size }
end

def tick = Process.clock_gettime(Process::CLOCK_MONOTONIC)

def timed
  tick.then do |t0|
    yield
    tick - t0
  end
end

# Raw and gzip bytes of every script a page references (the dev-only hot swap client is listed apart).
def page_bytes(mock, path)
  urls = mock.get(path).body.scan(/src="([^"]+)"/).flatten
  rows = urls.map { |u| b = mock.get(u).body; [u, b.bytesize, Zlib.gzip(b).bytesize] }
  app = rows.reject { |r| r[0].start_with?("/__react_manifest/") }
  { "assets" => rows, "raw" => app.sum { |r| r[1] }, "gzip" => app.sum { |r| r[2] } }
end

# ---------------------------------------------------------------- child: one runtime
def child
  ENV["RAILS_ENV"] = "development"
  ENV["BUNDLE_GEMFILE"] ||= File.expand_path("../test/dummy/Gemfile", HERE)
  require "bundler/setup"
  require "execjs"
  begin
    runtime = ExecJS.runtime.name
    unless runtime.downcase.include?(ENV["EXECJS_RUNTIME"].downcase.sub(
                                       "minir", "mini_r"
                                     ))
      raise "asked for #{ENV.fetch('EXECJS_RUNTIME',
                                   nil)}, got #{runtime}"
    end
  rescue StandardError => e
    puts JSON.generate("unavailable" => "#{e.class}: #{e.message}"[0, 300])
    return
  end

  require "tmpdir"
  require "logger"
  require "rack/mock"
  require "rails"
  require "action_controller/railtie"
  require "action_view/railtie"
  require "sprockets/railtie"
  require "react-rails"
  require "react-manifest-rails"
  require_relative "generate_tree"

  root = Dir.mktmpdir("rmr-bench")
  BenchTree.generate(root)
  FileUtils.mkdir_p(File.join(root, "app/assets/config"))
  File.write(File.join(root, "app/assets/config/manifest.js"), "//= link_tree ../javascripts/ux_manifests .js\n")
  ReactManifest.configure { |c| c.manage_gitignore = false }
  ReactManifest::Watcher.define_singleton_method(:running?) { true } # no file watcher thread

  Object.const_set(:BenchApp, Class.new(Rails::Application))
  BenchApp.configure do
    config.root = root
    config.eager_load = false
    config.enable_reloading = true # dev: Sprockets re-checks the filesystem (cache_classes would freeze it)
    config.secret_key_base = "bench"
    config.hosts.clear
    config.logger = Logger.new(nil)
    config.assets.debug = false
    config.assets.quiet = true
    config.assets.compile = true
    config.react.server_renderer_directories = [] # SSR reloader is irrelevant here and trips on fresh mtimes
    if ENV["BENCH_ARM"] == "control" # Sprockets stays; only Babel 5 is swapped for the gem's Sucrase backend
      Object.const_set(:SucraseJsx, Class.new do
        def initialize(_options = nil); end
        def transform(code) = ReactManifest::Transform.transform(code, path: "bench.jsx").code
      end)
      config.react.jsx_transformer_class = SucraseJsx
    end
  end
  BenchApp.initialize!
  BenchApp.routes.draw { get "/:ctrl", to: "bench#page" }
  Object.const_set(:BenchController, Class.new(ActionController::Base) do
    def page = render(inline: '<%= javascript_include_tag "ux_shared", "ux_#{params[:ctrl]}" %>')
  end)

  js_root = File.join(root, "app/assets/javascripts")
  config  = ReactManifest.configuration
  sprockets = BenchApp.assets
  fresh_cache = -> { sprockets.cache = Sprockets::Cache::FileStore.new(Dir.mktmpdir("rmr-cache", root)) }
  generate = lambda do
    ReactManifest::Scanner.clear_cache!
    ReactManifest.invalidate_component_maps!
    ReactManifest::Generator.new(config).run!
  end
  bundles = -> { Dir[File.join(config.abs_manifest_dir, "ux_*.js")].map { |f| File.basename(f) }.sort }
  logical = ->(file) { file.delete_prefix("#{js_root}/").sub(/\.jsx\z/, ".js") }
  edit_n = 0
  edit = lambda do |file|
    edit_n += 1
    File.write(file, File.read(file).sub(/action 0[^']*'/, "action 0 v#{edit_n}'"))
    # Sprockets keys file digests on mtime.to_i; give each edit its own second, as separate human saves would.
    File.utime(Time.now + edit_n, Time.now + edit_n, file)
  end
  ux = File.join(js_root, "ux")
  ctrl_file   = Dir[File.join(ux, "app/users/*.jsx")].min
  shared_file = Dir[File.join(ux, "components/buttons/*.jsx")].min
  asset = ->(name, **o) { sprockets.find_asset(name, **o) || raise("not found: #{name}") }
  mock  = Rack::MockRequest.new(BenchApp)

  out = { "runtime" => runtime, "n" => N, "files" => Dir[File.join(ux, "**/*.jsx")].size,
          "ctrl_file" => logical.call(ctrl_file), "shared_file" => logical.call(shared_file) }

  # Process-level one-off: first transpile pays for loading Babel 5 into the runtime.
  fresh_cache.call
  generate.call
  out["bundles"] = bundles.call.size
  out["first_transpile_s"] = timed { asset.call(logical.call(shared_file), pipeline: :self).to_s }

  samples = Hash.new { |h, k| h[k] = [] }
  per_bundle = Hash.new { |h, k| h[k] = [] }
  N.times do
    FileUtils.rm_rf(config.abs_manifest_dir)
    FileUtils.rm_f(ReactManifest::ComponentIndex.path(config))
    fresh_cache.call
    samples["cold_generator"] << timed { generate.call }
    total = 0.0
    bundles.call.each do |b|
      s = timed { asset.call(b).to_s }
      per_bundle[b] << s
      total += s
    end
    samples["cold_compile_all_bundles"] << total
    samples["cold_total_generator_plus_compile"] << (samples["cold_generator"].last + total)
  end

  # Cache is now warm for every bundle (last cold run).
  N.times do
    bundles.call.each { |b| asset.call(b).to_s }
    edit.call(ctrl_file)
    samples["gen_after_edit"] << timed { generate.call }
    edit.call(ctrl_file)
    samples["edit_ctrl_file_alone"] << timed { asset.call(logical.call(ctrl_file), pipeline: :self).to_s }
    edit.call(ctrl_file)
    samples["edit_ctrl_bundle_ux_users"] << timed { asset.call("ux_users.js").to_s }
    edit.call(shared_file)
    samples["edit_shared_file_alone"] << timed { asset.call(logical.call(shared_file), pipeline: :self).to_s }
    edit.call(shared_file)
    samples["edit_shared_bundle_ux_shared"] << timed { asset.call("ux_shared.js").to_s }
  end

  get_page = lambda do
    body = nil
    page = timed { body = mock.get("/users").tap { |r| raise "page #{r.status}" unless r.ok? }.body }
    urls = body.scan(/src="([^"]+)"/).flatten
    raise "expected 2 asset urls, got #{urls.inspect}" unless urls.size == 2

    assets = timed { urls.each { |u| mock.get(u).tap { |r| raise "#{u} #{r.status}" unless r.ok? } } }
    [page, assets]
  end
  get_page.call # untimed: boots view/routing path
  N.times do
    page, assets = get_page.call
    samples["page_warm_html"] << page
    samples["page_warm_assets"] << assets
    samples["page_warm_total"] << (page + assets)
    edit.call(ctrl_file)
    page, assets = get_page.call
    samples["page_edit_html"] << page
    samples["page_edit_assets"] << assets
    samples["page_edit_total"] << (page + assets)
  end

  out["bytes"] = page_bytes(mock, "/users")
  out["stats"] = samples.transform_values { |v| stats(v) }
  out["per_bundle_cold"] = per_bundle.transform_values { |v| stats(v) }
  out["samples"] = samples
  FileUtils.mkdir_p(File.join(HERE, "results"))
  suffix = ENV["BENCH_ARM"] ? "-#{ENV['BENCH_ARM']}" : ""
  File.write(File.join(HERE, "results", "#{ENV["EXECJS_RUNTIME"]}#{suffix}.json"), JSON.pretty_generate(out))
  puts JSON.generate(out.reject { |k, _| k == "samples" })
ensure
  FileUtils.rm_rf(root) if root
end

# ---------------------------------------------------------------- parent: machine info + tables
def parent(wanted)
  sh = ->(c) { `#{c} 2>&1`.strip }
  gem_v = lambda { |n|
    sh.call("BUNDLE_GEMFILE=#{HERE}/../test/dummy/Gemfile bundle exec ruby -e 'puts Gem.loaded_specs[%(#{n})]&.version || Gem::Specification.find_by_name(%(#{n})).version' ")
  }
  puts "## Machine"
  puts "- #{sh.call('sysctl -n machdep.cpu.brand_string')} (#{sh.call('sysctl -n hw.model')}), #{sh.call('sysctl -n hw.ncpu')} cores, macOS #{sh.call('sw_vers -productVersion')}"
  puts "- Ruby #{RUBY_VERSION}, node #{sh.call('node -v')}, mini_racer #{gem_v.call('mini_racer')}, execjs #{gem_v.call('execjs')}, " \
       "react-rails #{gem_v.call('react-rails')}, sprockets #{gem_v.call('sprockets')}, babel-source #{gem_v.call('babel-source')}"
  puts "- N=#{N} per measurement; median / p90 (nearest rank)"
  puts

  results = wanted.to_h do |rt|
    line = IO.popen({ "EXECJS_RUNTIME" => rt, "BENCH_CHILD" => "1" }, ["ruby", __FILE__, rt], err: %i[child out],
                    &:read)
    [rt, JSON.parse(line.lines.reverse.find do |l|
      l.start_with?("{")
    end || JSON.generate("unavailable" => line[-300..].to_s))]
  end

  rows = { "cold_generator" => "Cold: generator (manifests + component_index)",
           "cold_compile_all_bundles" => "Cold: compile all bundles",
           "cold_total_generator_plus_compile" => "Cold: total",
           "gen_after_edit" => "Warm, 1 edit: generator",
           "edit_ctrl_file_alone" => "Warm, 1 edit: controller file alone (pipeline: :self)",
           "edit_ctrl_bundle_ux_users" => "Warm, 1 edit: ux_users bundle",
           "edit_shared_file_alone" => "Warm, 1 edit: shared file alone",
           "edit_shared_bundle_ux_shared" => "Warm, 1 edit: ux_shared bundle",
           "page_warm_html" => "Page, warm: HTML request", "page_warm_assets" => "Page, warm: 2 asset requests",
           "page_warm_total" => "Page, warm: total",
           "page_edit_html" => "Page, 1 edit: HTML request", "page_edit_assets" => "Page, 1 edit: 2 asset requests",
           "page_edit_total" => "Page, 1 edit: total" }
  ok = results.reject { |_, r| r["unavailable"] }
  results.each { |rt, r| puts "- #{rt}: unavailable (#{r['unavailable']})" if r["unavailable"] }
  puts "- runtimes actually used: #{ok.values.map { |r| r['runtime'] }.join(', ')}"
  puts "- tree: #{ok.values.first['files']} files, #{ok.values.first['bundles']} bundles" if ok.any?
  puts
  puts "| Measurement (s) | #{ok.keys.join(' | ')} |"
  puts "|---|#{'---|' * ok.size}"
  puts "| First transpile in process (Babel load) | #{ok.values.map do |r|
    format('%.3f', r['first_transpile_s'])
  end.join(' | ')} |"
  rows.each do |k, label|
    puts "| #{label} | #{ok.values.map do |r|
      s = r['stats'][k]
      format('%.3f / %.3f', s['median'], s['p90'])
    end.join(' | ')} |"
  end
  puts
  puts "| Cold per-bundle median (s) | #{ok.keys.join(' | ')} |"
  puts "|---|#{'---|' * ok.size}"
  puts "| ux_shared (150 files) | #{ok.values.map do |r|
    format('%.3f', r['per_bundle_cold']['ux_shared.js']['median'])
  end.join(' | ')} |"
  return unless ok.any?

  puts "| controller bundles min / median / max (#{ok.values.first['bundles'] - 1}) | " \
       "#{ok.values.map do |r|
         m = r['per_bundle_cold'].reject do |k, _|
           k == 'ux_shared.js'
         end.values.map { |s| s['median'] }.sort
         format('%.3f / %.3f / %.3f', m.first, m[m.size / 2], m.last)
       end.join(' | ')} |"
end

# ---------------------------------------------------------------- native pipeline arms
# `ruby bench/run.rb Native` re-runs the MiniRacer baseline and the control arm in the same session, then the native
# arm, and prints one comparison table. Native pages are real views:
# app/views/<ctrl>/index.html.erb calls react_component for every component of that controller, the layout calls
# react_bundle_tag, and bundles are fetched from /rm-assets exactly as a browser would.
NATIVE_LABELS = [
  %w[cold_analysis Cold: analysis (graph, roots)], %w[cold_build Cold: transform + build all 21 pages' bundles],
  %w[cold_total Cold: total], %w[warm_restart_analysis Warm restart: analysis],
  %w[warm_restart_build Warm restart: build all pages (0 transforms)], %w[warm_restart_total Warm restart: total],
  %w[ctrl_file Warm, 1 controller-file edit: file alone (Pipeline.compile_file)],
  %w[ctrl_bundles Warm, 1 controller-file edit: page's bundles],
  %w[ctrl_page Warm, 1 controller-file edit: page refresh (HTML + scripts)],
  %w[shared_file Warm, 1 shared-file edit: file alone],
  %w[shared_bundles Warm, 1 shared-file edit: page's bundles],
  %w[shared_page Warm, 1 shared-file edit: page refresh (HTML + scripts)],
  %w[page_warm Page, warm, no edit: HTML + scripts]
].freeze

def native_child
  ENV["RAILS_ENV"] = "development"
  ENV["BUNDLE_GEMFILE"] ||= File.expand_path("../test/dummy/Gemfile", HERE)
  require "bundler/setup"
  require "tmpdir"
  require "logger"
  require "rack/mock"
  require "rails"
  require "action_controller/railtie"
  require "action_view/railtie"
  require "react-rails"
  require "react-manifest-rails"
  require_relative "generate_tree"

  backend = "sucrase"

  root = Dir.mktmpdir("rmr-bench")
  BenchTree.generate(root)
  ux = File.join(root, "app/assets/javascripts/ux")
  ctrls = BenchTree::CONTROLLERS
  ctrls.each do |c|
    names = Dir[File.join(ux, "app/#{c}/*.jsx")].sort.map { |f| File.read(f)[/^const (\w+) =/, 1] }
    FileUtils.mkdir_p(File.join(root, "app/views", c))
    File.write(File.join(root, "app/views", c, "index.html.erb"),
               names.map { |n| "<%= react_component(\"#{n}\") %>\n" }.join)
  end
  FileUtils.mkdir_p(File.join(root, "app/views/layouts"))
  File.write(File.join(root, "app/views/layouts/application.html.erb"),
             "<html><head><%= react_bundle_tag %></head><body><%= yield %></body></html>\n")

  ReactManifest.configure do |c|
    c.manage_gitignore = false
    c.pipeline = :native
  end
  ReactManifest::Watcher.define_singleton_method(:running?) { true }
  Object.const_set(:BenchApp, Class.new(Rails::Application))
  BenchApp.configure do
    config.root = root
    config.eager_load = false
    config.enable_reloading = true
    config.secret_key_base = "bench"
    config.hosts.clear
    config.logger = Logger.new(nil)
  end
  BenchApp.initialize!
  BenchApp.routes.draw { ctrls.each { |c| get "/#{c}", to: "#{c}#index" } }
  # Named classes (not Class.new + const_set): layout lookup reads the name when the class is defined.
  eval("class ApplicationController < ActionController::Base; end") # rubocop:disable Security/Eval
  ctrls.each { |c| eval("class #{c.capitalize}Controller < ApplicationController; def index; end; end") } # rubocop:disable Security/Eval

  rm = ReactManifest
  pipeline = rm::Pipeline
  calls = [0]
  rm::Transform.singleton_class.prepend(Module.new do
    define_method(:transform) { |*a, **k, &b| calls[0] += 1; super(*a, **k, &b) }
  end)
  mock = Rack::MockRequest.new(BenchApp)
  edit_n = 0
  edit = lambda do |file|
    edit_n += 1
    File.write(file, File.read(file).sub(/action 0[^']*'/, "action 0 v#{edit_n}'"))
    File.utime(Time.now + edit_n, Time.now + edit_n, file)
  end
  ctrl_file   = File.realpath(Dir[File.join(ux, "app/users/*.jsx")].min)
  shared_file = File.realpath(Dir[File.join(ux, "components/buttons/*.jsx")].min)
  store_dir = File.join(root, "tmp/cache/react_manifest")
  restart = lambda do # nothing in memory: analysis caches, Store memory layer, transform backend
    pipeline.reset!
    pipeline::Sources::CACHE.clear
    pipeline::Vendor::CACHE.clear
  end
  build_page = lambda do |c|
    pipeline.bundles_for(pipeline.static_roots("#{c}#index")).each do |b|
      pipeline.bundle_source(b.name, b.digest) || raise("no bytes for #{b.file_name}")
    end
  end
  get_page = lambda do
    body = nil
    html = timed { body = mock.get("/users").tap { |r| raise "page #{r.status}" unless r.ok? }.body }
    urls = body.scan(/src="([^"]+)"/).flatten
    assets = timed { urls.each { |u| mock.get(u).tap { |r| raise "#{u} #{r.status}" unless r.ok? } } }
    [html, assets, urls.size]
  end

  out = { "backend" => backend, "n" => N }
  src = File.read(shared_file)
  out["first_transform_s"] = timed { rm::Transform.transform(src, path: shared_file) }
  samples = Hash.new { |h, k| h[k] = [] }

  N.times do
    FileUtils.rm_rf(store_dir)
    restart.call
    calls[0] = 0
    samples["cold_analysis"] << timed { pipeline.graph }
    samples["cold_build"] << timed { ctrls.each { |c| build_page.call(c) } }
    samples["cold_total"] << (samples["cold_analysis"].last + samples["cold_build"].last)
    out["cold_transforms"] = calls[0]
  end
  N.times do
    restart.call
    calls[0] = 0
    samples["warm_restart_analysis"] << timed { pipeline.graph }
    samples["warm_restart_build"] << timed { ctrls.each { |c| build_page.call(c) } }
    samples["warm_restart_total"] << (samples["warm_restart_analysis"].last + samples["warm_restart_build"].last)
    out["warm_restart_transforms"] = calls[0]
  end

  get_page.call # untimed: view/route boot, records roots
  out["page_scripts"] = get_page.call.last
  N.times { samples["page_warm"] << get_page.call.first(2).sum }
  { "ctrl" => ctrl_file, "shared" => shared_file }.each do |kind, file|
    N.times do
      edit.call(file)
      samples["#{kind}_file"] << timed { pipeline.compile_file(file) }
      edit.call(file)
      samples["#{kind}_bundles"] << timed { build_page.call("users") }
      edit.call(file)
      samples["#{kind}_page"] << get_page.call.first(2).sum
      get_page.call # settle: the next edit starts warm
    end
  end

  # ---- profile: inclusive ms per function over real "controller edit, page refresh" runs
  prof = Hash.new { |h, k| h[k] = [0.0, 0] }
  wrap = lambda do |target, label, *names|
    names.each do |m|
      priv = target.private_method_defined?(m)
      target.prepend(Module.new do
        define_method(m) do |*a, **k, &b|
          t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          super(*a, **k, &b)
        ensure
          row = prof["#{label}.#{m}"]
          row[0] += (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000
          row[1] += 1
        end
        private m if priv
      end)
    end
  end
  wrap.call(pipeline.singleton_class, "Pipeline", :snapshot, :tree_fingerprint, :build_snapshot, :new_bundler,
            :bundles_for, :static_roots, :record_roots, :bundle_source, :concatenate, :compile_file)
  wrap.call(pipeline::Sources.singleton_class, "Sources", :scan, :collect, :entry, :add_react_rails)
  wrap.call(pipeline::Sources::Directives.singleton_class, "Directives", :resolve_all)
  wrap.call(pipeline::Graph.singleton_class, "Graph", :build)
  wrap.call(pipeline::Graph, "Graph", :closure)
  wrap.call(pipeline::Roots.singleton_class, "Roots", :static, :recorded)
  wrap.call(pipeline::Bundler, "Bundler", :shared_paths, :bundles_for)
  wrap.call(pipeline::Store, "Store", :fetch_file, :fetch_bundle, :read_bundle)
  wrap.call(rm::Transform.singleton_class, "Transform", :transform)
  profile = { "html" => Hash.new { |h, k| h[k] = [] }, "assets" => Hash.new { |h, k| h[k] = [] } }
  N.times do
    edit.call(ctrl_file)
    prof.clear
    mock.get("/users")
    prof.each { |k, (ms, n)| profile["html"][k] << [ms, n] }
    prof.clear
    body = mock.get("/users").body # warm re-read, no edit: identifies steady-state cost of an HTML request
    steady = prof.transform_values(&:first)
    profile["steady_html"] = steady
    # the edited page's scripts were not fetched above; fetch now and profile them
    edit.call(ctrl_file)
    html = mock.get("/users").body
    prof.clear
    html.scan(/src="([^"]+)"/).flatten.each { |u| mock.get(u) }
    prof.each { |k, (ms, n)| profile["assets"][k] << [ms, n] }
    _ = body
  end
  out["profile"] = profile.slice("html", "assets").transform_values do |h|
    h.transform_values { |v| { "ms" => stats(v.map(&:first))["median"], "calls" => v.last.last } }
  end
  out["profile_steady_html_ms"] = profile["steady_html"]

  bytes = page_bytes(mock, "/users")
  bundles = pipeline.bundles_for(pipeline.static_roots("users#index"))
  bytes["bundles"] = bundles.to_h { |b| [b.name, b.files.map { |f| f.path.delete_prefix("#{File.realpath(root)}/") }] }
  bytes["shared_has_ctrl_file"] = bundles.find { |b| b.name == "shared" }&.files&.any? { |f| f.path == ctrl_file }
  bytes["shared_edit_lands_in"] = bundles.find { |b| b.files.any? { |f| f.path == shared_file } }&.name
  out["bytes"] = bytes
  out["stats"] = samples.transform_values { |v| stats(v) }
  out["samples"] = samples
  FileUtils.mkdir_p(File.join(HERE, "results"))
  File.write(File.join(HERE, "results", "native-#{backend}.json"), JSON.pretty_generate(out))
  puts JSON.generate(out.reject { |k, _| k == "samples" })
ensure
  FileUtils.rm_rf(root) if root
end

def parent_native
  run = lambda do |env, *args|
    out = IO.popen(env, ["ruby", __FILE__, *args], err: %i[child out], &:read)
    JSON.parse(out.lines.reverse.find { |l| l.start_with?("{") } || JSON.generate("unavailable" => out[-300..].to_s))
  end
  base = { "BENCH_CHILD" => "1", "EXECJS_RUNTIME" => "MiniRacer" }
  arms = { "baseline" => run.call(base, "MiniRacer"), "control" => run.call(base.merge("BENCH_ARM" => "control"), "MiniRacer"),
           "sucrase" => run.call({ "BENCH_CHILD" => "native", "EXECJS_RUNTIME" => "MiniRacer" }) }
  arms.each { |k, r| puts "- #{k}: unavailable (#{r['unavailable']})" if r["unavailable"] }
  ok = arms.reject { |_, r| r["unavailable"] }
  cell = lambda do |r, key|
    s = r && r["stats"] && r["stats"][key]
    s ? format("%.3f / %.3f", s["median"], s["p90"]) : "n/a"
  end
  rows = [["First transform in process (s)", ->(r) { r["first_transpile_s"] || r["first_transform_s"] ? format("%.3f", r["first_transpile_s"] || r["first_transform_s"]) : "n/a" }],
          ["Cold: analysis / generator", ->(r) { cell.call(r, "cold_generator") != "n/a" ? cell.call(r, "cold_generator") : cell.call(r, "cold_analysis") }],
          ["Cold: compile / transform + build all bundles", ->(r) { cell.call(r, "cold_compile_all_bundles") != "n/a" ? cell.call(r, "cold_compile_all_bundles") : cell.call(r, "cold_build") }],
          ["Cold: total", ->(r) { cell.call(r, "cold_total_generator_plus_compile") != "n/a" ? cell.call(r, "cold_total_generator_plus_compile") : cell.call(r, "cold_total") }],
          ["Warm restart: total (native: transforms must be 0)", ->(r) { cell.call(r, "warm_restart_total") }],
          ["Warm, 1 ctrl edit: file alone", ->(r) { cell.call(r, "edit_ctrl_file_alone") != "n/a" ? cell.call(r, "edit_ctrl_file_alone") : cell.call(r, "ctrl_file") }],
          ["Warm, 1 ctrl edit: page's bundles", ->(r) { cell.call(r, "edit_ctrl_bundle_ux_users") != "n/a" ? cell.call(r, "edit_ctrl_bundle_ux_users") : cell.call(r, "ctrl_bundles") }],
          ["Page, 1 ctrl edit: HTML + scripts", ->(r) { cell.call(r, "page_edit_total") != "n/a" ? cell.call(r, "page_edit_total") : cell.call(r, "ctrl_page") }],
          ["Warm, 1 shared edit: file alone", ->(r) { cell.call(r, "edit_shared_file_alone") != "n/a" ? cell.call(r, "edit_shared_file_alone") : cell.call(r, "shared_file") }],
          ["Warm, 1 shared edit: page's bundles (baseline: ux_shared only)", ->(r) { cell.call(r, "edit_shared_bundle_ux_shared") != "n/a" ? cell.call(r, "edit_shared_bundle_ux_shared") : cell.call(r, "shared_bundles") }],
          ["Page, 1 shared edit: HTML + scripts", ->(r) { cell.call(r, "shared_page") }],
          ["Page, warm, no edit: HTML + scripts", ->(r) { cell.call(r, "page_warm_total") != "n/a" ? cell.call(r, "page_warm_total") : cell.call(r, "page_warm") }],
          ["Bytes per page, scripts: raw / gzip", ->(r) { r["bytes"] ? format("%d / %d", r["bytes"]["raw"], r["bytes"]["gzip"]) : "n/a" }]]
  puts "| Measurement (s, median / p90, N=#{N}) | #{ok.keys.join(' | ')} |"
  puts "|---|#{'---|' * ok.size}"
  rows.each { |label, f| puts "| #{label} | #{ok.values.map { |r| f.call(r) }.join(' | ')} |" }
  puts
  puts "transforms: cold #{ok.dig('sucrase', 'cold_transforms')}, warm restart #{ok.dig('sucrase', 'warm_restart_transforms')} (sucrase)"
  puts "script tags per native page: #{ok.dig('sucrase', 'page_scripts')}"
  %w[baseline sucrase].each { |k| puts "#{k} bytes: #{JSON.generate(ok.dig(k, 'bytes')&.slice('assets', 'bundles', 'shared_edit_lands_in'))}" }
  puts "profile (sucrase, ms inclusive, median): #{JSON.pretty_generate(ok.dig('sucrase', 'profile'))}"
  puts "steady HTML (no edit) ms: #{JSON.generate(ok.dig('sucrase', 'profile_steady_html_ms'))}"
end

case ENV["BENCH_CHILD"]
when "native" then native_child
when nil then ARGV == ["Native"] ? parent_native : parent(ARGV.empty? ? RUNTIMES : ARGV)
else child
end
