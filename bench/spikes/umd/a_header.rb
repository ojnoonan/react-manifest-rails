# A: UMD header analysis. Emits out/vendor_manifests/<file>.json and checks every file against hand inspection.
require_relative "common"

# Hand-inspected truth (read the first/last ~1 KB of each file and its wrapper by eye).
TRUTH = {
  "axios"              => { globals: %w[axios],             externals: [], wrapper: "umd-param",  bundler: "flat-scope" },
  "babel-standalone"   => { globals: %w[Babel],             externals: [], wrapper: "umd-param",  bundler: "flat-scope" },
  "dayjs"              => { globals: %w[dayjs],             externals: [], wrapper: "umd-param",  bundler: "flat-scope" },
  "interact"           => { globals: %w[interact],          externals: [], wrapper: "umd-param",  bundler: "flat-scope" },
  "lodash"             => { globals: %w[_],                 externals: [], wrapper: "umd-inline", bundler: "flat-scope" },
  "material-ui"        => { globals: %w[MaterialUI],        externals: [%w[react React], %w[react-dom ReactDOM]], wrapper: "umd-param", bundler: "flat-scope" },
  "minisearch"         => { globals: %w[MiniSearch],        externals: [], wrapper: "umd-param",  bundler: "flat-scope" },
  "react-dom"          => { globals: %w[ReactDOM],          externals: [%w[react React]], wrapper: "umd-param", bundler: "flat-scope" },
  "react-draggable"    => { globals: %w[ReactDraggable],    externals: [%w[react React], %w[react-dom ReactDOM]], wrapper: "umd-param", bundler: "webpack-module-table" },
  "react"              => { globals: %w[React],             externals: [], wrapper: "umd-param",  bundler: "flat-scope" },
  "regenerator-runtime" => { globals: %w[regeneratorRuntime], externals: [], wrapper: "none",     bundler: "flat-scope" },
  "turbolinks"         => { globals: %w[Turbolinks],        externals: [], wrapper: "umd-inline", bundler: "flat-scope" }
}.freeze

# Out-of-sample set: react-rails 3.3.0 assets, added after the corpus heuristics were fixed.
RR = File.join(Umd::REACT_RAILS, "lib/assets")
EXTRA = {
  "react_ujs" => { path: "javascripts/react_ujs.js", globals: %w[ReactRailsUJS], externals: [%w[react React], %w[react-dom ReactDOM], %w[react-dom/server ReactDOMServer]], wrapper: "umd-param", bundler: "webpack-module-table" },
  "react-rails/production/react.js" => { path: "react-source/production/react.js", globals: %w[React ReactDOM PropTypes createReactClass], externals: [], wrapper: "none", bundler: "webpack-module-table" },
}.freeze

ctx = Umd.spike_ctx
FileUtils.mkdir_p(File.join(Umd::OUT, "vendor_manifests"))
ok = 0
total = 0
rows = []
Umd::CORPUS.each do |name|
  src = Umd.vendor(name)
  t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  man = JSON.parse(ctx.eval("JSON.stringify(Spike.analyzeHeader(#{src.to_json}, #{name.to_json}))"))
  ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t) * 1000).round
  File.write(File.join(Umd::OUT, "vendor_manifests", "#{name}.json"), JSON.pretty_generate(man))
  tr = TRUTH.fetch(name).merge(globals: TRUTH.fetch(name)[:globals].sort)
  got = { globals: man["globals"].sort_by(&:to_s), externals: man["externals"].map { |e| [e["module"], e["global"]] }, wrapper: man["wrapper"], bundler: man["bundler"] }
  checks = tr.map { |k, v| [k, got[k] == v] }
  checks.each { |_, pass| total += 1; ok += 1 if pass }
  bad = checks.reject { |_, p| p }.map { |k, _| "#{k}: got #{got[k].inspect}, want #{tr[k].inspect}" }
  rows << format("%-20s %6s %4dms  %s", name, Umd.kb(src.bytesize), ms, bad.empty? ? "OK  #{got[:globals].inspect} ext=#{got[:externals].inspect} #{got[:bundler]}" : "MISMATCH #{bad.join('; ')}")
end
puts rows
puts "corpus field accuracy: #{ok}/#{total}"
ok2 = 0
total2 = 0
EXTRA.each do |name, tr|
  src = File.read(File.join(RR, tr[:path]), encoding: "UTF-8")
  man = JSON.parse(ctx.eval("JSON.stringify(Spike.analyzeHeader(#{src.to_json}, #{name.to_json}))"))
  File.write(File.join(Umd::OUT, "vendor_manifests", "#{name.tr('/', '_')}.json"), JSON.pretty_generate(man))
  got = { globals: man["globals"].sort_by(&:to_s), externals: man["externals"].map { |e| [e["module"], e["global"]] }, wrapper: man["wrapper"], bundler: man["bundler"] }
  tr = tr.merge(globals: tr[:globals].sort)
  checks = tr.reject { |k, _| k == :path }.map { |k, v| [k, got[k] == v] }
  checks.each { |_, pass| total2 += 1; ok2 += 1 if pass }
  bad = checks.reject { |_, p| p }.map { |k, _| "#{k}: got #{got[k].inspect}, want #{tr[k].inspect}" }
  puts format("%-32s %6s  %s", name, Umd.kb(src.bytesize), bad.empty? ? "OK #{got.inspect}" : "MISMATCH #{bad.join('; ')}")
end
puts "out-of-sample field accuracy: #{ok2}/#{total2}"
puts "pure annotations per file: " + Dir[File.join(Umd::OUT, "vendor_manifests", "*.json")].sort.map { |f| m = JSON.parse(File.read(f)); "#{File.basename(f, '.json')}=#{m['evidence']['pure_annotations']}" }.join(" ")
