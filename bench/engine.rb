# Engine-speed bench for the native pipeline (server side only). Same tree, edit helper and definitions as
# bench/run.rb's native child, plus a true process restart.
#   BUNDLE_GEMFILE=test/dummy/Gemfile bundle exec ruby bench/engine.rb          # N=5 in-process arms, prints JSON
#   ENGINE_MODE=proc BUNDLE_GEMFILE=... bundle exec ruby bench/engine.rb        # cold once, then N fresh processes
ENV["RAILS_ENV"] = "development"
ENV["BUNDLE_GEMFILE"] ||= File.expand_path("../test/dummy/Gemfile", __dir__)
require "bundler/setup"
require "tmpdir"
require "logger"
require "json"
require "rack/mock"
require "rails"
require "action_controller/railtie"
require "action_view/railtie"
require "react-rails"
require "react-manifest-rails"
require_relative "generate_tree"

N = Integer(ENV.fetch("BENCH_N", 5))
MODE = ENV.fetch("ENGINE_MODE", "mem")

def tick = Process.clock_gettime(Process::CLOCK_MONOTONIC)
def timed = tick.then { |t0| yield; tick - t0 }

def stats(a)
  s = a.sort
  { "median" => s[(s.size - 1) / 2], "min" => s.first, "max" => s.last }
end

def boot(root)
  ctrls = BenchTree::CONTROLLERS
  unless File.directory?(File.join(root, "app/views/users"))
    BenchTree.generate(root)
    ux = File.join(root, "app/assets/javascripts/ux")
    ctrls.each do |c|
      names = Dir[File.join(ux, "app/#{c}/*.jsx")].sort.map { |f| File.read(f)[/^const (\w+) =/, 1] }
      FileUtils.mkdir_p(File.join(root, "app/views", c))
      File.write(File.join(root, "app/views", c, "index.html.erb"),
                 names.map { |n| "<%= react_component(\"#{n}\") %>\n" }.join)
    end
    FileUtils.mkdir_p(File.join(root, "app/views/layouts"))
    File.write(File.join(root, "app/views/layouts/application.html.erb"),
               "<html><head><%= react_bundle_tag %></head><body><%= yield %></body></html>\n")
  end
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
  BenchApp.routes.draw do
    ctrls.each { |c| get "/#{c}", to: "#{c}#index" }
    get "/plain", to: "users#plain"
  end
  eval("class ApplicationController < ActionController::Base; end") # rubocop:disable Security/Eval
  ctrls.each do |c|
    eval("class #{c.capitalize}Controller < ApplicationController; def index; end; def plain = render(plain: 'ok'); end") # rubocop:disable Security/Eval
  end
  ctrls
end

# ENGINE_PIN=1 (default) pins the snapshot for the page like a request does (Server and the view helpers hold one
# tree check per request); ENGINE_PIN=0 is bench/run.rb's definition, one tree check per Pipeline call.
PIN = ENV.fetch("ENGINE_PIN", "1") == "1"

def build_page(pipeline, c)
  pin = PIN ? {} : nil
  pipeline.with_snapshot(pin) do
    pipeline.bundles_for(pipeline.static_roots("#{c}#index")).each do |b|
      pipeline.bundle_source(b.name, b.digest) || raise("no bytes for #{b.file_name}")
    end
  end
end

def run
  root = ENV["ENGINE_ROOT"] || Dir.mktmpdir("rmr-engine")
  ctrls = boot(root)
  pipeline = ReactManifest::Pipeline
  rm = ReactManifest
  calls = [0]
  rm::Transform.singleton_class.prepend(Module.new do
    define_method(:transform) { |*a, **k, &b| calls[0] += 1; super(*a, **k, &b) }
  end)
  store_dir = File.join(root, "tmp/cache/react_manifest")
  restart = lambda do
    pipeline.reset!
    pipeline::Sources::CACHE.clear
    pipeline::Vendor::CACHE.clear
  end
  out = { "n" => N, "mode" => MODE, "pin" => PIN }
  if MODE == "proc"
    # one fresh process = one measurement; the parent drives cold (ENGINE_PHASE=cold) then warm (=warm)
    phase = ENV.fetch("ENGINE_PHASE")
    return if phase == "gen" # boot() has generated the tree
    calls[0] = 0
    a = timed { pipeline.graph }
    first = timed { build_page(pipeline, "users") }
    b = timed { ctrls.each { |c| build_page(pipeline, c) } }
    puts JSON.generate("phase" => phase, "analysis" => a, "first_page" => first, "all_pages" => b, "total" => a + first + b,
                       "transforms" => calls[0])
    return
  end

  samples = Hash.new { |h, k| h[k] = [] }
  N.times do
    FileUtils.rm_rf(store_dir)
    restart.call
    calls[0] = 0
    samples["cold_analysis"] << timed { pipeline.graph }
    samples["cold_first_page"] << timed { build_page(pipeline, "users") }
    samples["cold_build"] << timed { ctrls.each { |c| build_page(pipeline, c) } } + samples["cold_first_page"].last
    samples["cold_total"] << (samples["cold_analysis"].last + samples["cold_build"].last)
    samples["cold_to_first_page"] << (samples["cold_analysis"].last + samples["cold_first_page"].last)
    out["cold_transforms"] = calls[0]
  end
  N.times do
    restart.call
    calls[0] = 0
    samples["warm_analysis"] << timed { pipeline.graph }
    samples["warm_first_page"] << timed { build_page(pipeline, "users") }
    samples["warm_build"] << timed { ctrls.each { |c| build_page(pipeline, c) } } + samples["warm_first_page"].last
    samples["warm_total"] << (samples["warm_analysis"].last + samples["warm_build"].last)
    samples["warm_to_first_page"] << (samples["warm_analysis"].last + samples["warm_first_page"].last)
    out["warm_transforms"] = calls[0]
  end

  mock = Rack::MockRequest.new(BenchApp)
  get_page = lambda do
    body = nil
    html = timed { body = mock.get("/users").tap { |r| raise "page #{r.status}" unless r.ok? }.body }
    urls = body.scan(/src="([^"]+)"/).flatten
    assets = timed { urls.each { |u| mock.get(u).tap { |r| raise "#{u} #{r.status}" unless r.ok? } } }
    [html, assets]
  end
  edit_n = 0
  edit = lambda do |file|
    edit_n += 1
    File.write(file, File.read(file).sub(/action 0[^']*'/, "action 0 v#{edit_n}'"))
    File.utime(Time.now + edit_n, Time.now + edit_n, file)
  end
  ux = File.join(root, "app/assets/javascripts/ux")
  ctrl_file = File.realpath(Dir[File.join(ux, "app/users/*.jsx")].min)
  shared_file = File.realpath(Dir[File.join(ux, "components/buttons/*.jsx")].min)
  get_page.call
  N.times { samples["page_warm"] << get_page.call.sum }
  mock.get("/plain")
  (N * 4).times { samples["rails_floor_plain_get"] << timed { mock.get("/plain") } } # same stack, no gem work
  { "ctrl" => ctrl_file, "shared" => shared_file }.each do |kind, file|
    (N + 3).times do |i|
      edit.call(file)
      t = get_page.call.sum
      samples["page_after_#{kind}_edit"] << t if i >= 3
      get_page.call
    end
  end
  out["stats"] = samples.transform_values { |v| stats(v) }
  puts JSON.generate(out)
ensure
  FileUtils.rm_rf(root) if root && !ENV["ENGINE_ROOT"]
end

if $PROGRAM_NAME != __FILE__
  # required by a profiler script
elsif MODE == "proc" && !ENV["ENGINE_PHASE"]
  root = Dir.mktmpdir("rmr-engine-proc")
  begin
    IO.popen({ "ENGINE_ROOT" => root, "ENGINE_PHASE" => "gen" }, ["ruby", __FILE__], err: %i[child out], &:read)
    res = %w[cold warm warm warm warm warm].map do |ph|
      sleep 2.2 if ph == "cold" # the tree was just generated: a stat this fresh is "racy" and never persisted (Ledger::RACY)
      line = IO.popen({ "ENGINE_ROOT" => root, "ENGINE_PHASE" => ph }, ["ruby", __FILE__], err: %i[child out], &:read)
      JSON.parse(line.lines.reverse.find { |l| l.start_with?("{") } || raise("child failed: #{line[-500..]}"))
    end
    cold = res.first
    warm = res.drop(1)
    warm_med = %w[analysis first_page all_pages total].to_h { |k| [k, stats(warm.map { |r| r[k] })["median"]] }
    puts JSON.generate("process_cold" => cold, "process_warm_median" => warm_med, "warm_transforms" => warm.map { |r| r["transforms"] })
  ensure
    FileUtils.rm_rf(root)
  end
else
  run
end
